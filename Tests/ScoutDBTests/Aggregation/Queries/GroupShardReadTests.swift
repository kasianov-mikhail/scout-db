//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation
import ScoutDBTesting
import Testing

@testable import ScoutDB

@Suite("Reading group-specific shards")
struct GroupShardReadTests {
    let database = InMemoryDatabase()
    let week = Date(timeIntervalSince1970: 1_700_000_000).weekStart
    let aggregate = "by_model_at_date"
    let store: EntityStore

    init() async throws {
        store = EntityStore(database: database, registry: SchemaRegistry(database: database))
        try await store.schema("session")
            .field("model", .string, .ungrouped)
            .field("date", .timestamp, .ungrouped)
            .count(by: "model", at: "date", shards: 2)
            .create()
    }

    private func vector(_ group: String, week: Date, shard: Int, value: Double) -> CKRecord {
        let slot = VectorSlot(entity: "session", aggregate: aggregate, group: group, shard: shard, part: 0, week: week)
        let record = CKRecord(recordType: VectorSlot.recordType, recordID: slot.recordID)
        record[VectorSlot.cellKeys[0]] = value
        return record
    }

    @Test("The declared, weekly and group widths coexist across weeks and filters")
    func mixedWeeks() async throws {
        let next = week.hour(index: Date.hoursPerWeek)
        let first = week.millisecondsSince1970
        let second = next.millisecondsSince1970
        let head = VectorIndex(entity: "session", aggregate: aggregate)
        let groups = ["hot|pro", "rare"]
        let widths = ["\(first)": 4, "\(first)|hot|pro": 2, "\(second)|hot|pro": 8, "\(second)|rare": 1]

        try await database.write(wanted: [
            head: IndexPage(weeks: [first, second], groups: [], shards: widths),
            VectorIndex(entity: "session", aggregate: aggregate, week: week, part: 0): IndexPage(weeks: [], groups: groups),
            VectorIndex(entity: "session", aggregate: aggregate, week: next, part: 0): IndexPage(weeks: [], groups: groups),
        ])

        let records = [
            vector("hot|pro", week: week, shard: 3, value: 2),
            vector("hot|pro", week: next, shard: 0, value: 3),
            vector("hot|pro", week: next, shard: 7, value: 5),
            vector("rare", week: next, shard: 1, value: 7),
        ]
        try await database.modifyRecords(saving: records, deleting: [])

        let query = store.query("session")
        let totals = try await query.totals(metric: .sum, group: "model")
        #expect(totals.map(\.group) == groups)
        #expect(totals.map(\.value) == [10, 7])

        database.resetRequests()
        let selected = query.filter("model", .in, .strings(["hot|pro", "hot|pro"]))
        let points = try await selected.series(metric: .sum, group: "model", range: next..<next.hour(index: 1))
        #expect(points.map(\.value) == [8])
        #expect(database.requests.total == 2)
        #expect(database.requests[.query] == 0)
    }

    @Test("Only the growing group adds vector IDs to a batch")
    func requestBudget() async throws {
        let key = week.millisecondsSince1970
        let groups = (0..<100).map { "model-\($0)" }
        let head = VectorIndex(entity: "session", aggregate: aggregate)
        let page = VectorIndex(entity: "session", aggregate: aggregate, week: week, part: 0)
        try await database.write(wanted: [
            head: IndexPage(weeks: [key], groups: [], shards: ["\(key)|model-0": 256]),
            page: IndexPage(weeks: [], groups: groups),
        ])
        try await database.modifyRecords(saving: [vector("model-0", week: week, shard: 255, value: 9)], deleting: [])

        database.resetRequests()
        let totals = try await store.query("session").totals(metric: .sum, group: "model")
        #expect(totals.map(\.value) == [9])
        // One head, one index page and two batches for 256 + 99 * 2 vector IDs.
        #expect(database.requests[.fetch] == 4)
        #expect(database.requests[.query] == 0)
    }
}
