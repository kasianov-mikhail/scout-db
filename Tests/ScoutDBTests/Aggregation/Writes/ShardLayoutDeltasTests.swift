//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import Foundation
import Testing

@testable import ScoutDB

@Suite("Aggregate deltas")
struct ShardLayoutDeltasTests {
    private let noon = Date(timeIntervalSince1970: 36_000)
    private let nextWeek = Date(timeIntervalSince1970: 36_000 + 7 * 86_400)

    private func payment(_ uuid: String, product: String = "app", amount: Double? = 1, date: Date? = nil)
        -> EntityRecord
    {
        var values: [String: RecordValue] = ["product": .string(product)]
        if let amount {
            values["amount"] = .double(amount)
        }
        if let date {
            values["date"] = .date(date)
        }
        return EntityRecord(entity: "payment", uuid: uuid, schemaVersion: 2, values: values)
    }

    private func fold(_ aggregates: [AggregateDefinition], old: [EntityRecord], new: [EntityRecord]) -> Deltas {
        ShardLayout(aggregates.map { ShardPlan(aggregate: $0, head: nil) }).deltas(old: old, new: new, now: noon)
    }

    private func slot(_ aggregate: String, group: String = "", shard: Int? = nil, week: Date? = nil) -> VectorSlot {
        VectorSlot(
            entity: "payment",
            aggregate: aggregate,
            group: group,
            shard: shard,
            part: 0,
            week: (week ?? noon).weekStart
        )
    }

    @Test("Records sharing a group and an hour fold into one cell, and each aggregate keeps its own")
    func groupsFoldPerAggregate() throws {
        let aggregates = [
            AggregateDefinition(group: "product"),
            AggregateDefinition(metric: .sum, field: "amount", group: "product"),
        ]

        let deltas = fold(
            aggregates,
            old: [],
            new: [payment("p-0", amount: 2), payment("p-1", amount: 3), payment("p-2", product: "pro")]
        )

        #expect(deltas.count == 4)

        let counted = try #require(deltas[slot("by_product", group: "app")])
        #expect(counted.cells == [noon.hourOfWeek: 2])

        let summed = try #require(deltas[slot("sum_amount_by_product", group: "app")])
        #expect(summed.kind == .sum)
        #expect(summed.cells == [noon.hourOfWeek: 5])
    }

    @Test("An aggregate dating its cells reads the hour off the record, not off the write")
    func declaredDateAddressesTheCell() throws {
        let aggregates = [AggregateDefinition(date: "date")]
        let stamped = Date(timeIntervalSince1970: 1_785_937_500)

        let deltas = fold(aggregates, old: [], new: [payment("p-0", date: stamped)])

        let delta = try #require(deltas[slot("at_date", week: stamped)])
        #expect(delta.cells == [stamped.hourOfWeek: 1])
    }

    @Test("A record without the dated field falls back to the hour of the write")
    func missingDateFallsBackToTheWrite() throws {
        let aggregates = [AggregateDefinition(date: "date")]

        let deltas = fold(aggregates, old: [], new: [payment("p-0")])

        let delta = try #require(deltas[slot("at_date")])
        #expect(delta.cells == [noon.hourOfWeek: 1])
    }

    @Test("Records of two weeks fold into a slot each")
    func weeksFoldApart() throws {
        let aggregates = [AggregateDefinition(date: "date")]

        let deltas = fold(
            aggregates,
            old: [],
            new: [payment("p-0", date: noon), payment("p-1", date: nextWeek)]
        )

        #expect(deltas.count == 2)
        #expect(deltas[slot("at_date")]?.cells == [noon.hourOfWeek: 1])
        #expect(deltas[slot("at_date", week: nextWeek)]?.cells == [nextWeek.hourOfWeek: 1])
    }

    @Test("A removal reverses a sum aggregate")
    func removalReversesASum() throws {
        let aggregates = [AggregateDefinition(metric: .sum, field: "amount")]

        let deltas = fold(aggregates, old: [payment("p-0", amount: 5)], new: [])

        let delta = try #require(deltas[slot("sum_amount")])
        #expect(delta.cells == [noon.hourOfWeek: -5])
    }

    @Test("A removal plans nothing for a min aggregate, whose value stands")
    func removalHoldsAMinValue() {
        let aggregates = [AggregateDefinition(metric: .min, field: "amount")]

        #expect(fold(aggregates, old: [payment("p-0", amount: 5)], new: []).isEmpty)
    }

    @Test("A record rewritten unchanged plans nothing for a sum aggregate")
    func unchangedRewritePlansNothing() {
        let aggregates = [AggregateDefinition(metric: .sum, field: "amount")]
        let stored = payment("p-0", amount: 5)

        #expect(fold(aggregates, old: [stored], new: [stored]).isEmpty)
    }

    @Test("A record rewritten unchanged still plans a write for a min aggregate")
    func unchangedRewriteStillPlansAMin() throws {
        let aggregates = [AggregateDefinition(metric: .min, field: "amount")]
        let stored = payment("p-0", amount: 5)

        let deltas = fold(aggregates, old: [stored], new: [stored])

        let delta = try #require(deltas[slot("min_amount")])
        #expect(delta.cells == [noon.hourOfWeek: 5])
    }

    @Test("A record missing the metric field is folded into no cell of it")
    func missingMetricFieldFoldsNowhere() {
        let aggregates = [AggregateDefinition(metric: .sum, field: "amount")]

        #expect(fold(aggregates, old: [], new: [payment("p-0", amount: nil)]).isEmpty)
    }

    @Test("Shards spread one group over slots without losing a record")
    func shardsSpreadTheGroup() {
        let aggregates = [AggregateDefinition(shards: 4)]
        let batch = (0..<20).map { payment("p-\($0)") }

        let deltas = fold(aggregates, old: [], new: batch)

        #expect(deltas.count > 1)
        #expect(deltas.keys.allSatisfy { ($0.shard ?? 0) < 4 })
        #expect(deltas.values.reduce(0) { $0 + $1.cells.values.reduce(0, +) } == 20)
    }

    @Test("A move uses each group's own width and the weekly floor")
    func movingBetweenGroups() {
        let key = String(noon.weekStart.millisecondsSince1970)
        let aggregate = AggregateDefinition(group: "product", date: "date", shards: 2)
        let head = IndexPage(weeks: [], groups: [], shards: [key: 4, key + "|app|pro": 8])
        let layout = ShardLayout([ShardPlan(aggregate: aggregate, head: head)])
        let hot = payment("g", product: "app|pro", date: noon)
        let cold = payment("g", product: "rare", date: noon)

        let changes = layout.deltas(old: [hot], new: [cold], now: nextWeek)
        #expect(changes[slot(aggregate.name, group: "app|pro", shard: 7)]?.cells[noon.hourOfWeek] == -1)
        #expect(changes[slot(aggregate.name, group: "rare", shard: 3)]?.cells[noon.hourOfWeek] == 1)
        #expect(layout.deltas(old: [hot], new: [hot], now: nextWeek).isEmpty)
    }

    @Test("A shard follows the record's uuid, so a rewrite lands on the slot it left")
    func shardFollowsTheUUID() {
        let aggregates = [AggregateDefinition(shards: 4)]

        let deltas = fold(
            aggregates,
            old: [payment("p-7", amount: 2)],
            new: [payment("p-7", amount: 9)]
        )

        #expect(deltas.isEmpty)
    }
}
