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

final class InterruptedWrites: CloudDatabase, @unchecked Sendable {
    let backing: InMemoryDatabase
    let failure: String
    private let lock = NSLock()
    private var didInterrupt = false

    var interrupted: Bool {
        lock.withLock { didInterrupt }
    }

    init(backing: InMemoryDatabase, failure: String) {
        self.backing = backing
        self.failure = failure
    }

    func saveIfUnchanged(_ records: [CKRecord]) async throws -> [(CKRecord.ID, Result<CKRecord, any Error>)] {
        if failure == "finish" || failure == "revision" {
            if !interrupted, let first = records.first, first.recordID.recordName == "three" {
                let live = try #require(try await backing.fetchRecord(id: first.recordID))
                let pending = try #require(try live.pendingWrite)
                if failure == "finish" {
                    live[PendingWrite.field] = pending.payload
                }
                try await backing.saveRevisions([live])
                lock.withLock { didInterrupt = true }
            }
            return try await backing.saveIfUnchanged(records)
        }

        if records.last?[Envelope.entity] as? String == "__receipt", records.count == 2 {
            if failure == "lostReceipt" {
                lock.withLock { didInterrupt = true }
                _ = try await backing.saveIfUnchanged([records[1]])
                throw CKError(.networkFailure)
            }
            if failure == "published" {
                lock.withLock { didInterrupt = true }
                _ = try await backing.saveIfUnchanged(records)
                throw CKError(.networkFailure)
            }

            if failure == "onlyReceipt" || failure == "onlySource" {
                lock.withLock { didInterrupt = true }
                let index = failure == "onlySource" ? 0 : 1
                let saved = try await backing.saveIfUnchanged([records[index]])
                return records.map { record in
                    record === records[index] ? saved[0] : (record.recordID, .failure(CKError(.networkFailure)))
                }
            }
        }

        if failure == "source", let first = records.first, first[Envelope.entity] as? String == "payment" {
            lock.withLock { didInterrupt = true }
            _ = try await backing.saveIfUnchanged([first])
            throw CKError(.networkFailure)
        }
        if failure == "race", records.first?.recordType == VectorSlot.recordType {
            let result = try await backing.saveIfUnchanged(records)
            lock.withLock { didInterrupt = true }
            let writer = EntityStore(database: backing, registry: SchemaRegistry(database: backing))
            let date = Date(timeIntervalSince1970: 36000)
            let other = EntityWrite(values: ["product": "b", "date": .date(date)], uuid: "four")
            try await writer.write([other], entity: "payment")
            return result
        }
        guard records.first?.recordType == VectorSlot.recordType else {
            return try await backing.saveIfUnchanged(records)
        }
        lock.withLock { didInterrupt = true }
        if failure == "before" {
            throw CKError(.networkFailure)
        }
        if failure == "lost" {
            _ = try await backing.saveIfUnchanged(records)
            throw CKError(.networkFailure)
        }

        let slot = VectorSlot(
            entity: "payment",
            aggregate: AggregateDefinition(group: "product", date: "date").name,
            group: failure,
            shard: nil,
            part: 0,
            week: Date(timeIntervalSince1970: 36000).weekStart
        )
        let other = records.filter { $0.recordID != slot.recordID }
        var result = try await backing.saveIfUnchanged(other)
        let live = try #require(try await backing.fetchRecord(id: slot.recordID))
        result.append((slot.recordID, .failure(RecordConflictError(serverRecord: live))))
        return result
    }

    func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async throws {
        if failure == "race", let id = deleting.first, try await backing.fetchRecord(id: id) == nil {
            throw CKError(.unknownItem)
        }
        try await backing.modifyRecords(saving: saving, deleting: deleting)
    }

    func fetchRecord(id: CKRecord.ID) async throws -> CKRecord? {
        try await backing.fetchRecord(id: id)
    }

    func fetchRecords(ids: [CKRecord.ID]) async throws -> [CKRecord] {
        try await backing.fetchRecords(ids: ids)
    }

    func records(matching query: CKQuery, desiredKeys: [String]?, resultsLimit: Int) async throws -> QueryPage {
        try await backing.records(matching: query, desiredKeys: desiredKeys, resultsLimit: resultsLimit)
    }

    func records(continuingMatchFrom cursor: QueryCursor, desiredKeys: [String]?, resultsLimit: Int) async throws -> QueryPage {
        try await backing.records(continuingMatchFrom: cursor, desiredKeys: desiredKeys, resultsLimit: resultsLimit)
    }
}
