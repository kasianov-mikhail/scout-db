//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation
import LegacyTesting
import ScoutDBTesting
import Testing

@testable import LegacyDB
@testable import ScoutDB

@Suite("Group shard reads across writer versions")
struct GroupShardCompatibilityTests {
    let previous = LegacyTesting.InMemoryDatabase()
    let current = ScoutDBTesting.InMemoryDatabase()

    private var reader: ScoutDB.EntityStore {
        ScoutDB.EntityStore(database: current, registry: ScoutDB.SchemaRegistry(database: current))
    }

    private var writer: LegacyDB.EntityStore {
        LegacyDB.EntityStore(database: previous, registry: LegacyDB.SchemaRegistry(database: previous))
    }

    @Test("An older writer keeps the group extension while raising the weekly width")
    func mixedGrowth() async throws {
        let week = Date(timeIntervalSince1970: 1_704_067_200)
        let key = String(Int64(week.timeIntervalSince1970 * 1000))
        let aggregate = "by_model_at_date"
        let head = LegacyDB.VectorIndex(entity: "session", aggregate: aggregate)
        let old = writer

        try await old.schema("session")
            .field("model", .string, .ungrouped)
            .field("date", .timestamp, .ungrouped)
            .count(by: "model", at: "date", shards: 2)
            .create()

        let seed = LegacyDB.EntityWrite(values: ["model": .string("hot"), "date": .date(week)], uuid: "seed")
        try await old.write([seed], entity: "session")
        current.records = previous.records
        #expect(try await reader.query("session").totals(metric: .sum, group: "model").map(\.value) == [1])

        let index = ScoutDB.VectorIndex(entity: "session", aggregate: aggregate)
        let page = ScoutDB.IndexPage(weeks: [], groups: [], shards: [key + "|hot": 8])
        try await current.write(wanted: [index: page])
        let first = ScoutDB.EntityWrite(values: ["model": .string("hot"), "date": .date(week)], uuid: "w")
        try await reader.write([first], entity: "session")

        previous.records = current.records
        let weekly = LegacyDB.IndexPage(weeks: [], groups: [], shards: [key: 4])
        try await previous.write(wanted: [head: weekly])
        let peer = writer
        let entries = ["hot", "rare"].map { model in
            LegacyDB.EntityWrite(values: ["model": .string(model), "date": .date(week)], uuid: model == "hot" ? "c" : "g")
        }

        try await peer.write(entries, entity: "session")
        try await peer.write(entries, entity: "session")

        current.records = previous.records
        let query = reader.query("session")
        let totals = try await query.totals(metric: .sum, group: "model")
        #expect(totals.map(\.group) == ["hot", "rare"])
        #expect(totals.map(\.value) == [3, 1])

        let selected = query.filter("model", .equals, .string("hot"))
        let points = try await selected.series(metric: .sum, group: "model", range: week..<week.addingTimeInterval(3600))
        #expect(points.map(\.value) == [3])

        // Both new UUIDs map to shard 7 even after the older writer raises the weekly floor to 4.
        let entry = ScoutDB.EntityWrite(values: ["model": .string("hot"), "date": .date(week)], uuid: "o")
        try await reader.write([entry], entity: "session")
        try await reader.write([first, entry], entity: "session")
        let slot = ScoutDB.VectorSlot(entity: "session", aggregate: aggregate, group: "hot", shard: 7, part: 0, week: week)
        let vector = try #require(try await current.fetchRecord(id: slot.recordID))
        #expect(vector[ScoutDB.VectorSlot.cellKeys[0]] as? Double == 2)

        previous.records = current.records
        let legacyTotals = try await writer.query("session").totals(metric: .sum, group: "model")
        #if GROUP_SHARD_READER
            #expect(legacyTotals.map(\.value) == [4, 1])
        #else
            #expect(legacyTotals.map(\.value) == [2, 1])
        #endif
        #expect(try await query.totals(metric: .sum, group: "model").map(\.value) == [4, 1])
    }
}
