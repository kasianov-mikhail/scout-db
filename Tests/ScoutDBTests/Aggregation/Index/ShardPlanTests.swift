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

    @Test("A slot that lost enough races doubles its week, starting from the plan it had")
    func raisedDoublesTheContendedWeek() {
        let slot = slot(aggregate: "by_product", group: "app")
        let layout = ShardLayout([shardPlan(shards: 4)])

        let raised = layout.raised(lost: [slot: 3])

        #expect(raised == [slot.headIndex: IndexPage(weeks: [], groups: [], shards: [key: 8])])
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
    }

    @Test("A group can grow from an unsharded week without changing its neighbours")
    func groupFromBareWeek() {
        let plan = shardPlan(shards: nil, grown: [key + "|hot": 8, key + "|bad": -1, "invalid|other": 16])

        #expect(plan.shards(for: VectorKey(group: "hot", week: week)) == 0..<8)
        #expect(plan.shards(for: VectorKey(group: "bad", week: week)) == 0..<1)
        #expect(plan.shards(for: VectorKey(group: "other", week: week)) == 0..<1)
        #expect(plan.count(week: week) == nil)
    }

    @Test("Contended groups double a bare week only once per batch", arguments: [2, 10, 20, 30])
    func oneIncreasePerBatch(_ count: Int) {
        let layout = ShardLayout([shardPlan(shards: nil)])
        let slots = (0..<count).map { slot(aggregate: "by_product", group: "product-\($0)") }
        let lost = Dictionary(uniqueKeysWithValues: slots.map { ($0, 3) })

        let raised = layout.raised(lost: lost)

        #expect(raised == [slots[0].headIndex: IndexPage(weeks: [], groups: [], shards: [key: 2])])
    }

    @Test("Each week and aggregate grows independently from its current width")
    func independentIncreases() {
        let layout = ShardLayout([shardPlan(shards: 4, grown: [key: 16])])
        let first = slot(aggregate: "by_product", group: "app")
        let second = slot(aggregate: "by_product", group: "book")
        let next = VectorSlot(entity: "payment", aggregate: "by_product", group: "app", shard: 1, part: 0, week: other)
        let region = slot(aggregate: "by_region", group: "eu")

        let raised = layout.raised(lost: [first: 3, second: 6, next: 3, region: 3])

        #expect(raised[first.headIndex]?.shards == [key: 32, String(other.millisecondsSince1970): 8])
        #expect(raised[region.headIndex]?.shards == [key: 2])
    }

    @Test("An invalid or overflowing weekly width cannot be doubled", arguments: [-1, 0, Int.max / 2 + 1])
    func unsafeWeeklyWidth(_ width: Int) {
        let layout = ShardLayout([shardPlan(shards: nil, grown: [key: width])])
        let hot = slot(aggregate: "by_product", group: "app")

        #expect(layout.raised(lost: [hot: 3]).isEmpty)
    }
}
