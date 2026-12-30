//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation
import LegacyDB
import LegacyTesting
import ScoutDBTesting
import Testing

@testable import ScoutDB

@Suite("Aggregate recovery with ScoutDB 0.6.0")
struct AggregateCompatibilityTests {
    let current = ScoutDBTesting.InMemoryDatabase()
    let previous = LegacyTesting.InMemoryDatabase()
    let payment = ScoutDB.EntityWrite(values: ["product": .string("a")], uuid: "one")

    var writer: ScoutDB.EntityStore {
        ScoutDB.EntityStore(database: current, registry: ScoutDB.SchemaRegistry(database: current))
    }

    var legacy: LegacyDB.EntityStore {
        LegacyDB.EntityStore(database: previous, registry: LegacyDB.SchemaRegistry(database: previous))
    }

    @Test("An upsert after upgrading moves the original contribution")
    func upgrade() async throws {
        try await legacy.schema("payment").field("product", .string, .ungrouped).count(by: "product").create()
        try await legacy.write([LegacyDB.EntityWrite(values: ["product": .string("b")], uuid: "one")], entity: "payment")
        current.records = previous.records
        #expect(try await writer.fetch(uuid: "one")?.values["product"] == .string("b"))

        try await writer.write([payment], entity: "payment")
        previous.records = current.records
        #expect(try await legacy.fetch(uuid: "one")?.values["product"] == .string("a"))
        let totals = try await legacy.query("payment").totals(metric: .sum, group: "product")
        #expect(totals.filter { $0.value != 0 }.map(\.group) == ["a"])
        #expect(totals.map(\.value).reduce(0, +) == 1)
    }

    private func interrupt(_ entry: ScoutDB.EntityWrite, failure: String) async throws {
        let database = InterruptedWrites(backing: current, failure: failure)
        let store = ScoutDB.EntityStore(database: database, registry: ScoutDB.SchemaRegistry(database: database))
        await #expect(throws: CKError.self) {
            try await store.write([entry], entity: "payment")
        }
        try #require(database.interrupted)
        previous.records = current.records
    }

    @Test("Another UUID can update the same vector before recovery", arguments: ["before", "lost"], [false, true])
    func sharedVector(failure: String, warm: Bool) async throws {
        let original = legacy
        try await original.schema("payment").field("product", .string, .ungrouped).count(by: "product").create()
        try await original.write([LegacyDB.EntityWrite(values: ["product": .string("a")], uuid: "seed")], entity: "payment")
        current.records = previous.records
        try await interrupt(payment, failure: failure)
        #expect(try await legacy.fetch(uuid: "one")?.values["product"] == .string("a"))

        let client = warm ? original : legacy
        let other = LegacyDB.EntityWrite(values: ["product": .string("a")], uuid: "two")
        previous.resetRequests()
        try await client.write([other], entity: "payment")
        if warm && failure == "lost" {
            #expect(previous.requests[.conditionalSave] == 2)
        }

        let interim = try await legacy.query("payment").totals(metric: .sum, group: "product")
        #expect(interim.map(\.value) == [failure == "lost" ? 3 : 2])

        current.records = previous.records
        try await writer.write([payment], entity: "payment")
        try await writer.write([payment], entity: "payment")
        let totals = try await writer.query("payment").totals(metric: .sum, group: "product")
        #expect(totals.map(\.value) == [3])
        previous.records = current.records
        #expect(try await legacy.query("payment").totals(metric: .sum, group: "product").map(\.value) == [3])
    }

    @Test("A 0.6.0 overwrite of the interrupted UUID can discard the pending update")
    func downgrade() async throws {
        try await writer.schema("payment").field("product", .string, .ungrouped).count(by: "product").create()
        try await interrupt(payment, failure: "before")
        let replacement = LegacyDB.EntityWrite(values: ["product": .string("a")], uuid: "one")
        try await legacy.write([replacement], entity: "payment")

        current.records = previous.records
        try await writer.write([payment], entity: "payment")
        #expect(try await writer.fetch(uuid: "one")?.values["product"] == .string("a"))
        let totals = try await writer.query("payment").totals(metric: .sum, group: "product")
        #expect(totals.map(\.value).reduce(0, +) == 0)
    }

    @Test("Only the sixteenth payload slot blocks a 0.6.0 reader during recovery", arguments: [15, 16], [false, true])
    func payload(count: Int, populated: Bool) async throws {
        var builder = writer.schema("payment").field("product", .string, .ungrouped)
        for index in 0..<count {
            builder = builder.field("text\(index)", .string, .payload)
        }
        try await builder.count(by: "product").create()

        let last = "text\(count - 1)"
        var values = payment.values
        if populated {
            values[last] = .string("kept")
        }
        let entry = ScoutDB.EntityWrite(values: values, uuid: "one")
        try await interrupt(entry, failure: "before")

        let expected: LegacyDB.RecordValue? = populated ? .string("kept") : nil
        if count == 16 {
            await #expect(throws: DecodingError.self) {
                try await legacy.fetch(uuid: "one")
            }
        } else {
            let pending = try #require(try await legacy.fetch(uuid: "one"))
            #expect(pending.values[last] == expected)
        }

        try await writer.write([entry], entity: "payment")
        previous.records = current.records
        let restored = try #require(try await legacy.fetch(uuid: "one"))
        #expect(restored.values[last] == expected)
    }
}
