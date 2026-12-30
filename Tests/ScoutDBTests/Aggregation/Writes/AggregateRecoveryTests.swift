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

@Suite("Recovering aggregate writes")
struct AggregateRecoveryTests {
    let backing = InMemoryDatabase()
    let date = Date(timeIntervalSince1970: 36000)

    private func store(_ database: any CloudDatabase) -> EntityStore {
        EntityStore(database: database, registry: SchemaRegistry(database: database))
    }

    private func payment(_ id: String, _ product: String) -> EntityWrite {
        EntityWrite(values: ["product": .string(product), "date": .date(date)], uuid: id)
    }

    private func prepare() async throws {
        let writer = store(backing)
        try await writer.schema("payment")
            .field("product", .string, .ungrouped)
            .field("date", .timestamp, .ungrouped)
            .count(by: "product", at: "date")
            .create()

        try await writer.write([payment("one", "a"), payment("two", "b")], entity: "payment")
    }

    private func totals() async throws -> [String: Double] {
        let rows = try await store(backing).query("payment").totals(metric: .sum, group: "product")
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.group, $0.value) }).filter { $0.value != 0 }
    }

    @Test("An interrupted move survives a fresh store and repeated delivery", arguments: ["a", "b", "lost", "before"])
    func interruptedMove(failure: String) async throws {
        try await prepare()
        let database = InterruptedWrites(backing: backing, failure: failure)
        let batch = [payment("one", "b")]

        await #expect(throws: (any Error).self) {
            try await store(database).write(batch, entity: "payment")
        }
        #expect(database.interrupted)
        #expect(try await store(backing).fetch(uuid: "one")?.values["product"] == .string("b"))

        try await store(backing).write(batch, entity: "payment")
        try await store(backing).write(batch, entity: "payment")
        #expect(try await totals() == ["b": 2])
        try verifyCleanup()
    }

    @Test("Recovery finishes the original shard after its group grows", arguments: ["before", "lost"])
    func growthDuringRecovery(failure: String) async throws {
        try await prepare()
        let database = InterruptedWrites(backing: backing, failure: failure)
        let batch = [payment("g", "a")]
        await #expect(throws: CKError.self) {
            try await store(database).write(batch, entity: "payment")
        }
        #expect(database.interrupted)

        let week = date.weekStart
        let index = VectorIndex(entity: "payment", aggregate: "by_product_at_date")
        let page = IndexPage(weeks: [], groups: [], shards: ["\(week.millisecondsSince1970)|a": 8])
        try await backing.write(wanted: [index: page])
        try await store(backing).write(batch, entity: "payment")
        try await store(backing).write(batch, entity: "payment")

        let moved = VectorSlot(entity: "payment", aggregate: index.aggregate, group: "a", shard: 7, part: 0, week: week)
        #expect(try await backing.fetchRecord(id: moved.recordID) == nil)
        #expect(try await totals() == ["a": 2, "b": 1])
        try verifyCleanup()
    }

    @Test("An overlapping write and split retries preserve every contribution", arguments: ["lost", "before", "source"])
    func splitRetry(failure: String) async throws {
        try await prepare()
        let database = InterruptedWrites(backing: backing, failure: failure)
        let batch = [payment("one", "b"), payment("three", "b")]

        await #expect(throws: CKError.self) {
            try await store(database).write(batch, entity: "payment")
        }
        #expect(database.interrupted)

        try await store(backing).write([payment("four", "b")], entity: "payment")
        for entry in batch.reversed() {
            try await store(backing).write([entry], entity: "payment")
        }

        try await store(backing).write(batch, entity: "payment")
        #expect(try await totals() == ["b": 4])
        try verifyCleanup()
    }

    @Test("A newer upsert first completes its interrupted predecessor")
    func successor() async throws {
        try await prepare()
        let database = InterruptedWrites(backing: backing, failure: "before")

        await #expect(throws: CKError.self) {
            try await store(database).write([payment("one", "b")], entity: "payment")
        }

        try await store(backing).write([payment("one", "c")], entity: "payment")
        #expect(try await totals() == ["b": 1, "c": 1])
        try verifyCleanup()
    }

    @Test("Another writer can finish a shared vector before the first gets its reply")
    func concurrentAcknowledgment() async throws {
        try await prepare()
        let database = InterruptedWrites(backing: backing, failure: "race")
        try await store(database).write([payment("three", "b")], entity: "payment")
        #expect(database.interrupted)
        #expect(try await totals() == ["a": 1, "b": 3])
        try verifyCleanup()
    }

    @Test("Acknowledging a shared vector survives a concurrent source revision", arguments: ["finish", "revision"])
    func acknowledgmentConflict(failure: String) async throws {
        try await prepare()
        let lost = InterruptedWrites(backing: backing, failure: "lost")
        let first = payment("three", "b")
        await #expect(throws: CKError.self) {
            try await store(lost).write([first], entity: "payment")
        }
        try #require(lost.interrupted)

        let database = InterruptedWrites(backing: backing, failure: failure)
        let second = payment("four", "b")
        try await store(database).write([second], entity: "payment")
        #expect(database.interrupted)
        #expect(try await totals() == ["a": 1, "b": 3])
        try verifyCleanup()

        try await store(backing).write([first, second], entity: "payment")
        #expect(try await totals() == ["a": 1, "b": 3])
        try verifyCleanup()
    }

    @Test("A full batch survives a lost reply and preserves the legacy sum")
    func fullBatch() async throws {
        try await prepare()
        let database = InterruptedWrites(backing: backing, failure: "lost")
        let batch = (0..<400).map { payment("batch-\($0)", "b") }

        await #expect(throws: CKError.self) {
            try await store(database).write(batch, entity: "payment")
        }
        try await store(backing).write(batch, entity: "payment")
        #expect(try await totals() == ["a": 1, "b": 401])

        let vectors = backing.records.filter { $0.recordType == VectorSlot.recordType }
        let legacy = vectors.flatMap { record in record.allKeys().compactMap { record[$0] as? Double } }
        #expect(legacy.reduce(0, +) == 402)
        try verifyCleanup()
    }

    @Test("A pending write keeps the sixteenth payload readable")
    func payload() async throws {
        var builder = store(backing).schema("payment").field("product", .string, .ungrouped)
        for index in 0..<16 {
            builder = builder.field("text\(index)", .string, .payload)
        }
        try await builder.count(by: "product").create()
        let entry = EntityWrite(values: ["product": "a", "text15": "kept"], uuid: "one")
        let database = InterruptedWrites(backing: backing, failure: "before")

        await #expect(throws: CKError.self) {
            try await store(database).write([entry], entity: "payment")
        }
        #expect(try await store(backing).fetch(uuid: "one")?.values["text15"] == .string("kept"))
        try await store(backing).write([entry], entity: "payment")
        #expect(try await store(backing).fetch(uuid: "one")?.values["text15"] == .string("kept"))
        try verifyCleanup()
    }

    @Test("An interrupted source batch can lose its next vector reply too")
    func interruptedTwice() async throws {
        try await prepare()
        let batch = [payment("one", "b"), payment("three", "b")]
        for failure in ["source", "lost"] {
            let database = InterruptedWrites(backing: backing, failure: failure)
            await #expect(throws: CKError.self) {
                try await store(database).write(batch, entity: "payment")
            }
            #expect(database.interrupted)
        }

        try await store(backing).write(batch, entity: "payment")
        #expect(try await totals() == ["b": 3])
        try verifyCleanup()
    }

    @Test("A different entity cannot take over a pending UUID")
    func unrelatedEntity() async throws {
        try await prepare()
        let database = InterruptedWrites(backing: backing, failure: "before")
        let batch = [payment("one", "b")]

        await #expect(throws: CKError.self) {
            try await store(database).write(batch, entity: "payment")
        }

        let writer = store(backing)
        try await writer.schema("order")
            .field("product", .string, .ungrouped)
            .field("date", .timestamp, .ungrouped)
            .count(by: "product", at: "date")
            .create()

        await #expect(throws: CKError.self) {
            try await writer.write(batch, entity: "order")
        }

        #expect(try await writer.fetch(uuid: "one")?.entity == "payment")
        try await writer.write(batch, entity: "payment")
        #expect(try await totals() == ["b": 2])
        try verifyCleanup()
    }

    @Test("Successful writes share fetches and skip confirmed receipts", arguments: [1, 100, 400])
    func requestBudget(count: Int) async throws {
        try await prepare()
        let writer = store(backing)
        try await writer.registry.prefetchSchemas(for: ["payment"])
        let cold = (0..<count).map { payment("cold-\($0)", "b") }
        let warm = (0..<count).map { payment("warm-\($0)", "b") }

        backing.resetRequests()
        try await writer.write(cold, entity: "payment")
        #expect(backing.requests.total == (count == 1 ? 6 : count == 100 ? 7 : 10))

        backing.resetRequests()
        try await writer.write(warm, entity: "payment")
        #expect(backing.requests.total == (count == 1 ? 5 : count == 100 ? 6 : 9))

        backing.resetRequests()
        try await writer.write(warm, entity: "payment")
        #expect(backing.requests.total == (count == 400 ? 5 : 2))
        #expect(try await totals() == ["a": 1, "b": Double(1 + 2 * count)])
        try verifyCleanup()
    }

    @Test("Either half of a single source and receipt save can fail", arguments: ["onlyReceipt", "onlySource", "published", "lostReceipt"])
    func partialPublication(failure: String) async throws {
        try await prepare()
        let database = InterruptedWrites(backing: backing, failure: failure)
        let batch = [payment("one", "b")]

        await #expect(throws: CKError.self) {
            try await store(database).write(batch, entity: "payment")
        }
        #expect(database.interrupted)
        try await store(backing).write(batch, entity: "payment")
        #expect(try await totals() == ["b": 2])
        try verifyCleanup()
    }

    private func verifyCleanup() throws {
        let records = backing.records
        #expect(!records.contains { $0[Envelope.entity] as? String == "__receipt" })
        let pending = try records.compactMap { try $0.pendingWrite }
        #expect(pending.isEmpty)
    }
}
