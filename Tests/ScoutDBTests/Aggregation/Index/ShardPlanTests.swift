//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import Foundation
import Testing

@testable import ScoutDB

@Suite("Shard plan")
struct ShardPlanTests {
    private let week = Date(timeIntervalSince1970: 36_000).weekStart
    private let other = Date(timeIntervalSince1970: 36_000 + 7 * 86_400).weekStart

    private var key: String {
        String(week.millisecondsSince1970)
    }

    private func shardPlan(shards: Int?, grown: [String: Int] = [:]) -> ShardPlan {
        ShardPlan(
            aggregate: AggregateDefinition(group: "product", shards: shards),
            head: IndexPage(weeks: [], groups: [], shards: grown)
        )
    }

    private func slot(aggregate: String, group: String) -> VectorSlot {
        VectorSlot(entity: "payment", aggregate: aggregate, group: group, shard: nil, part: 0, week: week)
    }

    @Test("An undeclared, uncontended week is unsharded and reached by the bare name")
    func bareWeek() {
        #expect(shardPlan(shards: nil).count(week: week) == nil)
    }

    @Test("The schema's count is the floor a week starts from")
    func floorHolds() {
        #expect(shardPlan(shards: 4).count(week: week) == 4)
    }

    @Test("A week that outgrew the floor keeps the larger of the two")
    func growthOutranksTheFloor() {
        #expect(shardPlan(shards: 4, grown: [key: 16]).count(week: week) == 16)
        #expect(shardPlan(shards: 16, grown: [key: 4]).count(week: week) == 16)
    }

    @Test("A week that grew leaves its neighbours where they were")
    func growthIsPerWeek() {
        let plan = shardPlan(shards: nil, grown: [key: 4])

        #expect(plan.count(week: week) == 4)
        #expect(plan.count(week: other) == nil)
    }

    @Test("A count that will not parse as a week is dropped rather than mistaken for one")
    func unparsableWeekIsDropped() {
        #expect(shardPlan(shards: nil, grown: ["not-a-week": 8]).count(week: week) == nil)
    }

    @Test("A contended group doubles independently from the schema floor")
    func raisedDoublesTheContendedGroup() {
        let slot = slot(aggregate: "by_product", group: "app")
        let layout = ShardLayout([shardPlan(shards: 4)])

        let raised = layout.raised(lost: [slot: 3])

        #expect(raised == [slot.headIndex: IndexPage(weeks: [], groups: [], shards: [key + "|app": 8])])
    }

    @Test("Only groups above the weekly floor and below 64 shards grow after two conflicts")
    func adaptiveGrowth() {
        let hot = slot(aggregate: "by_product", group: "app")
        let name = key + "|app"

        func width(schema: Int?, weekly: Int, group: Int, losses: Int) -> Int? {
            let plan = shardPlan(shards: schema, grown: [key: weekly, name: group])
            return ShardLayout([plan]).raised(lost: [hot: losses])[hot.headIndex]?.shards[name]
        }

        #expect(width(schema: 16, weekly: 4, group: 16, losses: 2) == nil)
        #expect(width(schema: 16, weekly: 32, group: 32, losses: 2) == nil)
        #expect(width(schema: 16, weekly: 32, group: 32, losses: 3) == 64)
        #expect(width(schema: 16, weekly: 16, group: 32, losses: 1) == nil)
        #expect(width(schema: 16, weekly: 16, group: 32, losses: 2) == 64)

        #expect(width(schema: 16, weekly: 16, group: 64, losses: 2) == nil)
        #expect(width(schema: 16, weekly: 16, group: 64, losses: 3) == 128)
        #expect(width(schema: 16, weekly: 16, group: 128, losses: 2) == nil)
    }

    @Test("An initially unsharded group can accelerate without growing its neighbours")
    func adaptiveGrowthFromBareWeek() {
        let hot = slot(aggregate: "by_product", group: "app")
        let quiet = slot(aggregate: "by_product", group: "rare")
        let plan = shardPlan(shards: nil, grown: [key + "|app": 2])
        let raised = ShardLayout([plan]).raised(lost: [hot: 2, quiet: 2])

        #expect(raised[hot.headIndex]?.shards == [key + "|app": 4])
    }

    @Test("Several contended shards double their group only once and leave quiet groups alone")
    func parallelGrowth() {
        let plan = shardPlan(shards: 2, grown: [key: 4, key + "|app|pro": 8])
        let first = slot(aggregate: "by_product", group: "app|pro")
        let second = VectorSlot(entity: "payment", aggregate: "by_product", group: "app|pro", shard: 7, part: 0, week: week)
        let empty = slot(aggregate: "by_product", group: "")
        let quiet = slot(aggregate: "by_product", group: "rare")

        let raised = ShardLayout([plan]).raised(lost: [first: 3, second: 5, empty: 3, quiet: 2])
        #expect(raised[first.headIndex]?.shards == [key + "|app|pro": 16, key + "|": 8])
    }

    @Test("An oversized growth request preserves existing widths and leaves room for later weeks")
    func oversizedGrowth() throws {
        let index = VectorIndex(entity: "payment", aggregate: "by_product")
        let page = IndexPage(weeks: [week.millisecondsSince1970], groups: [], shards: [key + "|app": 8])
        let large = key + "|" + String(repeating: "x", count: 750_000)
        let growth = IndexPage(weeks: [], groups: [], shards: [large: 2])
        let skipped = try page.adding(growth, at: index, creating: false, contended: false)
        #expect(skipped.data == nil)
        #expect(skipped.children.isEmpty)

        let next = IndexPage(weeks: [other.millisecondsSince1970], groups: [])
        let update = try page.adding(next, at: index, creating: false, contended: false)
        let saved = try JSONDecoder().decode(IndexPage.self, from: #require(update.data))
        #expect(saved.shards == page.shards)
        #expect(saved.weeks == [week.millisecondsSince1970, other.millisecondsSince1970])
    }

    @Test("A slot under the threshold, or of an unplanned aggregate, raises from one")
    func raisedBelowThresholdAndUnplanned() {
        let quiet = slot(aggregate: "by_product", group: "app")
        let unplanned = slot(aggregate: "by_region", group: "eu")
        let layout = ShardLayout([shardPlan(shards: 4)])

        let raised = layout.raised(lost: [quiet: 2, unplanned: 3])

        #expect(raised == [unplanned.headIndex: IndexPage(weeks: [], groups: [], shards: [key: 2])])
    }

    @Test("Group widths are scoped to one exact key and leave the writer's weekly plan unchanged")
    func groupWidths() {
        let plan = shardPlan(shards: 2, grown: [key: 4, key + "|app": 8, key + "|app|pro": 16, key + "|": 5])

        #expect(plan.shards(for: VectorKey(group: "app", week: week)) == 0..<8)
        #expect(plan.shards(for: VectorKey(group: "app|pro", week: week)) == 0..<16)
        #expect(plan.shards(for: VectorKey(group: "", week: week)) == 0..<5)
        #expect(plan.shards(for: VectorKey(group: "other", week: week)) == 0..<4)
        #expect(plan.shards(for: VectorKey(group: "app", week: other)) == 0..<2)
        #expect(plan.count(week: week) == 4)
    }

    @Test("Invalid widths cannot hide the unsharded record", arguments: [0, -1])
    func nonpositiveWidths(_ width: Int) {
        let group = VectorKey(group: "app", week: week)
        let weekly = shardPlan(shards: nil, grown: [key: width])
        let mixed = shardPlan(shards: nil, grown: [key: width, key + "|app": width])

        #expect(weekly.shards(for: group) == 0..<1)
        #expect(mixed.shards(for: group) == 0..<1)

        let hot = slot(aggregate: "by_product", group: "app")
        #expect(ShardLayout([mixed]).raised(lost: [hot: 2]).isEmpty)
    }

    @Test("A group can grow from an unsharded week without changing its neighbours")
    func groupFromBareWeek() {
        let plan = shardPlan(shards: nil, grown: [key + "|hot": 8, key + "|bad": -1, "invalid|other": 16])

        #expect(plan.shards(for: VectorKey(group: "hot", week: week)) == 0..<8)
        #expect(plan.shards(for: VectorKey(group: "bad", week: week)) == 0..<1)
        #expect(plan.shards(for: VectorKey(group: "other", week: week)) == 0..<1)
        #expect(plan.count(week: week) == nil)
    }

    @Test("Each contended group doubles independently in a bare week", arguments: [2, 10, 20, 30])
    func oneIncreasePerGroup(_ count: Int) {
        let layout = ShardLayout([shardPlan(shards: nil)])
        let slots = (0..<count).map { slot(aggregate: "by_product", group: "product-\($0)") }
        let lost = Dictionary(uniqueKeysWithValues: slots.map { ($0, 3) })
        let expected = Dictionary(uniqueKeysWithValues: slots.map { (key + "|" + $0.group, 2) })

        let raised = layout.raised(lost: lost)

        #expect(raised == [slots[0].headIndex: IndexPage(weeks: [], groups: [], shards: expected)])
    }

    @Test("Contended shards of an ungrouped aggregate double the week only once", arguments: [2, 10, 20, 30])
    func oneIncreasePerWeek(_ count: Int) {
        let plan = ShardPlan(aggregate: AggregateDefinition(shards: 32), head: nil)
        let slots = (0..<count).map {
            VectorSlot(entity: "payment", aggregate: plan.aggregate.name, group: "", shard: $0, part: 0, week: week)
        }
        let lost = Dictionary(uniqueKeysWithValues: slots.map { ($0, 3) })

        let raised = ShardLayout([plan]).raised(lost: lost)

        #expect(raised == [slots[0].headIndex: IndexPage(weeks: [], groups: [], shards: [key: 64])])
    }

    @Test("Groups, weeks and aggregates grow independently from their current widths")
    func independentIncreases() {
        let products = shardPlan(shards: 4, grown: [key: 16, key + "|app": 32])
        let regions = ShardPlan(aggregate: AggregateDefinition(group: "region"), head: nil)
        let layout = ShardLayout([products, regions])
        let first = slot(aggregate: "by_product", group: "app")
        let second = slot(aggregate: "by_product", group: "book")
        let next = VectorSlot(entity: "payment", aggregate: "by_product", group: "app", shard: 1, part: 0, week: other)
        let region = slot(aggregate: "by_region", group: "eu")

        let raised = layout.raised(lost: [first: 2, second: 6, next: 3, region: 3])

        #expect(raised[first.headIndex]?.shards == [key + "|app": 64, key + "|book": 32, "\(other.millisecondsSince1970)|app": 8])
        #expect(raised[region.headIndex]?.shards == [key + "|eu": 2])
    }

    @Test("An invalid or overflowing weekly width cannot be doubled", arguments: [-1, 0, Int.max / 2 + 1])
    func unsafeWeeklyWidth(_ width: Int) {
        let layout = ShardLayout([shardPlan(shards: nil, grown: [key: width])])
        let hot = slot(aggregate: "by_product", group: "app")

        #expect(layout.raised(lost: [hot: 3]).isEmpty)
    }

    @Test("An overflowing group does not block growth in another group")
    func overflowingGroup() {
        let plan = shardPlan(shards: 4, grown: [key + "|app": Int.max / 2 + 1])
        let app = slot(aggregate: "by_product", group: "app")
        let book = slot(aggregate: "by_product", group: "book")

        let raised = ShardLayout([plan]).raised(lost: [app: 3, book: 3])

        #expect(raised[app.headIndex]?.shards == [key + "|book": 8])
    }
}
