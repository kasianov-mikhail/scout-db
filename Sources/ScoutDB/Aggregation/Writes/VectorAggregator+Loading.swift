//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

extension VectorAggregator {
    func reserve(slots touched: Set<VectorSlot>, prefetched: CachedRecords, recovery: AggregateRecovery) async throws -> [CKRecord] {
        let missing = touched.map(\.recordID).filter { !prefetched.cold.contains($0) && prefetched.records[$0] == nil }
        let served = try await slots.records(ids: missing, database: database)
        let cold = touched.filter { served.cold.contains($0.recordID) || prefetched.cold.contains($0.recordID) }

        let vectors = touched.map { slot in
            let id = slot.recordID
            let loaded = served.records[id] ?? prefetched.records[id]
            return loaded ?? CKRecord(recordType: VectorSlot.recordType, recordID: id)
        }
        try await recovery.acknowledge(vectors, indexes: Array(cold).indexPages, slots: slots)
        return vectors
    }

    func resume(_ records: [CKRecord]) async throws {
        var batches: [String: Set<String>] = [:]
        for record in records {
            if let pending = try record.pendingWrite {
                batches[pending.token, default: []].insert(record.recordID.recordName)
            }
        }

        for (token, names) in batches {
            let batch = VectorReceipt(token: token, names: names, fallback: false)
            if let stored = try await database.fetchRecord(id: batch.id) {
                try await resume(VectorReceipt(record: stored))
            } else {
                // A source batch may have failed before publishing its membership.
                // Give each survivor a stable marker, even on a split retry.
                for name in names {
                    let single = VectorReceipt(token: token, names: [name], fallback: true)
                    try await database.modifyRecords(saving: [single.record], deleting: [])
                    try await resume(single)
                }
            }
        }
    }

    private func resume(_ receipt: VectorReceipt) async throws {
        let recovery = AggregateRecovery(database: database, receipt: receipt)
        let sources = try await recovery.remaining()
        var ids: Set<CKRecord.ID> = []
        for record in sources {
            if let pending = try record.pendingWrite {
                ids.formUnion(pending.changes.keys.map { CKRecord.ID(recordName: $0) })
            }
        }

        let live = try await database.fetchRecords(ids: Array(ids), batchSize: maxBatchSize)
        let missing = ids.subtracting(live.map(\.recordID))
        let vectors = live + missing.map { CKRecord(recordType: VectorSlot.recordType, recordID: $0) }
        let outcome = try await save(vectors) { records, _ in
            try await recovery.prepare(records, sources: nil)
        }
        if let stranded = outcome.stranded {
            throw RecordConflictError(serverRecord: stranded)
        }
        try await recovery.finish(sources)
    }
}
