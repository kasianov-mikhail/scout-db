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

@Suite("Shard prefetch")
struct ShardPrefetchTests {
    let database = InMemoryDatabase()
    let week = Date().weekStart
    let index = VectorIndex(entity: "payment", aggregate: "by_product")
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func store(disk: Bool = true, batch: Bool = true) async throws -> EntityStore {
        let registry = SchemaRegistry(database: database, directory: disk ? directory : nil)
        if batch {
            try await registry.prefetchSchemas(for: ["payment"])
        } else {
            _ = try await registry.schema(for: "payment")
        }
        return EntityStore(database: database, registry: registry)
    }

    private func prepare() async throws {
        let registry = SchemaRegistry(database: database)
        let writer = EntityStore(database: database, registry: registry)
        try await writer.schema("payment").field("product", .string, .ungrouped).count(by: "product").create()
        _ = try await send(writer, id: "seed")
    }

    private func grow(_ count: Int) async throws {
        let page = IndexPage(weeks: [], groups: [], shards: [String(week.millisecondsSince1970): count])
        try await database.write(wanted: [index: page])
    }

    private func send(_ writer: EntityStore, id: String) async throws -> Int {
        let entry = EntityWrite(values: ["product": .string("pro")], uuid: id)
        database.resetRequests()
        try await writer.write([entry], entity: "payment")
        return database.requests.total
    }

    private func total() async throws -> Double {
        let reader = try await store(disk: false)
        let points = try await reader.query("payment").series(metric: .sum, group: "product", range: week..<week.addingTimeInterval(604_800))
        return points.map(\.value).reduce(0, +)
    }

    @Test("A cached head predicts an unseen shard without reading the first shard again")
    func warmHead() async throws {
        try await prepare()
        try await grow(256)
        let writer = try await store(disk: false)
        #expect(try await send(writer, id: "a") == 7)
        #expect(try await send(writer, id: "b") == 6)
        #expect(try await total() == 3)
    }

    @Test("A fresh store uses a saved width and corrects it after another writer doubles it")
    func restart() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await prepare()
        try await grow(8)
        #expect(try await send(store(), id: "a") == 7)
        #expect(try await send(store(batch: false), id: "b") == 6)

        try await grow(16)
        #expect(try await send(store(), id: "k") == 7)
        #expect(try await send(store(), id: "l") == 6)
        #expect(try await total() == 5)
    }

    @Test("A restart predicts only confirmed growth, even if the head is full", arguments: [false, true])
    func localGrowth(full: Bool) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await prepare()
        if full {
            let head = try #require(try await database.fetchRecord(id: index.recordID))
            let prior = "0|" + String(repeating: "x", count: 750_000)
            head.indexPage = IndexPage(weeks: [week.millisecondsSince1970], groups: [], shards: [prior: 2])
            try await database.modifyRecords(saving: [head], deleting: [])
        }

        let writer = try await store()
        let aggregator = try await writer.write(entity: "payment").aggregator
        let record = EntityRecord(entity: "payment", uuid: "a", schemaVersion: 1, values: ["product": .string("pro")])
        let layout = aggregator.layout(entity: "payment", heads: [:])
        let slot = try #require(layout.deltas(old: [], new: [record], now: week).keys.first)

        try await aggregator.check(.init(lost: [slot.recordID: 3], stranded: nil), slots: [slot], layout: layout)
        let saved = try await database.fetchRecord(id: index.recordID)
        #expect(saved?.indexPage?.shards["\(week.millisecondsSince1970)|pro"] == (full ? nil : 2))
        #expect(try await send(store(), id: "a") == 6)
        #expect(try await total() == 2)
    }

    @Test("A restarted store predicts each group independently even after partial growth")
    func groupRestart() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await prepare()
        let key = String(week.millisecondsSince1970)
        let page = IndexPage(weeks: [], groups: [], shards: [key: 2, key + "|pro": 8])
        try await database.write(wanted: [index: page])
        #expect(try await send(store(), id: "g") == 7)
        #expect(try await send(store(), id: "o") == 6)

        let hints = try #require(try await store().write(entity: "payment").aggregator.hints)
        let saved = try String(contentsOf: hints.file, encoding: .utf8)
        #expect(!saved.contains("|pro"))
        hints.remember([index: IndexPage(weeks: [], groups: [], shards: [key + "|rare": 16])])
        #expect(try await send(store(), id: "w") == 6)
        let slot = VectorSlot(entity: "payment", aggregate: "by_product", group: "pro", shard: 7, part: 0, week: week)
        #expect(try await database.fetchRecord(id: slot.recordID) != nil)
        #expect(try await total() == 4)
    }

    @Test("Corrupt hints, expired weeks and unavailable storage do not affect writes")
    func invalidHints() async throws {
        try await prepare()
        try await grow(8)
        #expect(try await send(store(), id: "a") == 7)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try await store()
        let hints = try #require(try await writer.write(entity: "payment").aggregator.hints)
        try Data([0]).write(to: hints.file)

        #expect(try await send(writer, id: "b") == 7)
        #expect(hints.load(week: week.millisecondsSince1970) != nil)
        #expect(hints.load(week: week.millisecondsSince1970 + 604_800_000) == nil)
        #expect(try await total() == 3)
    }

    @Test("An excessive width cannot route a write outside the real layout")
    func excessiveWidth() async throws {
        try await prepare()
        try await grow(8)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try await store()
        let hints = try #require(try await writer.write(entity: "payment").aggregator.hints)
        let page = IndexPage(weeks: [], groups: [], shards: [String(week.millisecondsSince1970): 256])
        hints.remember([index: page])

        #expect(try await send(writer, id: "a") == 7)
        #expect(try await send(store(), id: "b") == 6)
        #expect(try await total() == 3)
    }

    @Test("Independent schema publications have separate predictions")
    func schemaScope() async throws {
        try await prepare()
        let first = try await store()
        let hints = try #require(try await first.write(entity: "payment").aggregator.hints)
        let other = InMemoryDatabase()
        let registry = SchemaRegistry(database: other)
        let publisher = EntityStore(database: other, registry: registry)
        try await publisher.schema("payment").field("product", .string, .ungrouped).count(by: "product").create()

        let fresh = EntityStore(database: other, registry: SchemaRegistry(database: other, directory: directory))
        let second = try #require(try await fresh.write(entity: "payment").aggregator.hints)
        #expect(hints.file != second.file)
    }

    @Test("Local growth preserves a larger width already observed by another store")
    func concurrentGrowth() async throws {
        try await prepare()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try await store()
        let hints = try #require(try await writer.write(entity: "payment").aggregator.hints)
        let key = String(week.millisecondsSince1970)

        try await grow(16)
        #expect(try await send(store(), id: "a") == 7)
        hints.remember([index: IndexPage(weeks: [], groups: [], shards: [key: 8])])
        #expect(try await send(store(), id: "k") == 6)
        #expect(try await total() == 3)
    }

    @Test("Publishing one group preserves a wider sibling already on the server")
    func mergedGrowth() async throws {
        try await prepare()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let hints = try #require(try await store().write(entity: "payment").aggregator.hints)
        let key = String(week.millisecondsSince1970)
        let existing = IndexPage(weeks: [], groups: [], shards: [key + "|pro": 16])
        try await database.write(wanted: [index: existing])

        let growth = IndexPage(weeks: [], groups: [], shards: [key + "|pro": 8, key + "|rare": 4])
        try await database.write(wanted: [index: growth], hints: hints)
        #expect(try await send(store(), id: "k") == 6)
        #expect(try await total() == 2)
    }

    @Test("Fetching one missing head does not replace a newer prediction for another head")
    func partialMiss() async throws {
        try await prepare()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await grow(8)
        let writer = try await store()
        #expect(try await send(writer, id: "a") == 7)

        try await grow(16)
        #expect(try await send(store(), id: "k") == 7)
        let initial = try await writer.write(entity: "payment").aggregator
        let extra = AggregateDefinition(group: "category", date: nil)

        let aggregator = VectorAggregator(
            database: database,
            aggregates: initial.aggregates + [extra],
            slots: writer.slots,
            hints: initial.hints
        )

        _ = try await aggregator.prefetch(entity: "payment", records: [], ids: [], now: week)
        #expect(try await send(store(), id: "l") == 6)
    }
}
