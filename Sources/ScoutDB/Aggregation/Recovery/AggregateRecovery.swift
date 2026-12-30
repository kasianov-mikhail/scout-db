//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

struct AggregateRecovery {
    let database: any CloudDatabase
    let receipt: VectorReceipt

    func publish(_ sources: [CKRecord]) async throws -> [CKRecord] {
        // A shared receipt must never become visible before all its contributors.
        // Otherwise a split retry can mark an incomplete sum as applied.
        guard sources.count == 1, let source = sources.first else {
            let saved = try await database.saveRevisions(sources)
            try await database.modifyRecords(saving: [receipt.record], deleting: [])
            return saved
        }

        let results: [(CKRecord.ID, Result<CKRecord, any Error>)]
        let publication = try [source.duplicate(), receipt.record]
        do {
            results = try await database.saveIfUnchanged(publication)
        } catch {
            try await reconcilePublication(source)
            throw error
        }

        guard results.map(\.0) == sources.map(\.recordID) + [receipt.id] else {
            throw CKError(.partialFailure)
        }

        if case .failure(let error) = results[0].1 {
            if case .success = results[1].1 {
                try await remove([receipt.id])
            }
            throw error
        }

        _ = try results[1].1.get()
        return [try results[0].1.get()]
    }

    // A lost response can hide a receipt without its source. Retry the original
    // change tag before removing anything. A late save then loses the same race.
    private func reconcilePublication(_ source: CKRecord) async throws {
        let ids = [source.recordID, receipt.id]
        let live = try await database.fetchRecords(ids: ids)
        guard live.contains(where: { $0.recordID == receipt.id }) else {
            return
        }

        let current = live.first { $0.recordID == source.recordID }
        guard try current?.pendingWrite?.token != receipt.token else {
            return
        }

        do {
            try await database.saveRevisions([source])
        } catch {
            guard let conflict = RecordConflictError(error: error) else {
                throw error
            }
            if try conflict.serverRecord.pendingWrite?.token != receipt.token {
                try await remove([receipt.id])
            }
        }
    }

    // A retry can contain only part of the original batch. Resolve receipts
    // against their own source revisions, independently of the retry batch.
    func acknowledge(_ vectors: [CKRecord], indexes: [VectorIndex: IndexPage], slots: VectorCache) async throws {
        let groups = Dictionary(grouping: vectors, by: \.receiptID)
        let ids = await slots.unresolved(Set(groups.keys.compactMap { $0 }))
        let wanted = indexes.keys.map(\.recordID) + ids
        let records = try await database.fetchRecords(ids: wanted, batchSize: maxBatchSize)

        try await database.write(wanted: indexes, prefetched: records)
        try await acknowledge(groups, records: records.filter { ids.contains($0.recordID) })
    }

    private func acknowledge(_ byReceipt: [CKRecord.ID?: [CKRecord]], records: [CKRecord]) async throws {
        guard !records.isEmpty else {
            return
        }

        let receipts = try records.map(VectorReceipt.init(record:))

        for attempt in 0..<maxSaveRetry {
            // A concurrent finish or partial acknowledgment can change any source in the batch.
            // Recompute outstanding changes and receipt ownership from fresh revisions on conflict.
            let (changes, active) = try await acknowledgments(byReceipt, receipts: receipts)
            do {
                try await database.saveRevisions(changes)
            } catch {
                guard RecordConflictError(error: error) != nil, attempt + 1 < maxSaveRetry else {
                    throw error
                }
                continue
            }

            let finished = receipts.filter { !active.contains($0.token) }
            for chunk in finished.chunked(size: maxBatchSize) {
                try await remove(chunk.map(\.id))
            }
            return
        }
    }

    private func acknowledgments(_ byReceipt: [CKRecord.ID?: [CKRecord]], receipts: [VectorReceipt]) async throws -> (changes: [CKRecord], active: Set<String>) {
        let sources = try await fetch(Set(receipts.flatMap { $0.names }))
        var changes: [CKRecord] = []
        var active: Set<String> = []

        for record in sources {
            guard var pending = try record.pendingWrite else {
                continue
            }

            let count = pending.changes.count
            let name = record.recordID.recordName
            for previous in receipts where previous.token == pending.token && previous.names.contains(name) {
                for vector in byReceipt[previous.id] ?? [] {
                    pending.changes[vector.recordID.recordName] = nil
                }
            }

            if !pending.changes.isEmpty {
                active.insert(pending.token)
            }

            if pending.changes.count != count {
                try pending.store(in: record)
                changes.append(record)
            }
        }

        return (changes, active)
    }

    private func fetch(_ names: Set<String>) async throws -> [CKRecord] {
        let ids = names.map { CKRecord.ID(recordName: $0) }
        return try await database.fetchRecords(ids: ids, batchSize: 100)
    }

    func remaining() async throws -> [CKRecord] {
        let records = try await fetch(receipt.names)
        return try records.filter { record in
            guard let pending = try record.pendingWrite else {
                return false
            }
            return pending.token == receipt.token
        }
    }

    // Take a fresh source snapshot after observing the vector. Any intervening
    // application of its delta will then lose the vector change-tag check.
    func prepare(_ vectors: [CKRecord], sources: [CKRecord]?) async throws -> [CKRecord] {
        let current: [CKRecord]
        let pendingVectors: [CKRecord]
        if let sources {
            current = sources
            pendingVectors = vectors
        } else {
            var groups = Dictionary(grouping: vectors, by: \.receiptID)
            groups[receipt.id] = nil
            let ids = groups.keys.compactMap { $0 }
            let records = try await database.fetchRecords(ids: ids, batchSize: maxBatchSize)
            try await acknowledge(groups, records: records)

            current = try await remaining()
            pendingVectors = groups.values.flatMap { $0 }
        }

        let indexed = Dictionary(uniqueKeysWithValues: pendingVectors.map { ($0.recordID.recordName, $0) })
        var changed: [String: CKRecord] = [:]
        let marker = receipt.marker

        for source in current {
            guard let pending = try source.pendingWrite else {
                continue
            }

            for (name, change) in pending.changes {
                guard let vector = indexed[name] else {
                    continue
                }

                let reversible = try change.apply(to: vector)
                if changed[name] == nil, reversible {
                    try vector.mark(token: marker)
                }
                changed[name] = vector
            }
        }

        return Array(changed.values)
    }

    func finish(_ sources: [CKRecord]) async throws {
        var current = sources
        for attempt in 0..<maxSaveRetry {
            let cleared = try current.compactMap { record -> CKRecord? in
                guard let pending = try record.pendingWrite, pending.token == receipt.token else {
                    return nil
                }

                let copy = record.duplicate()
                copy[PendingWrite.field] = pending.payload
                return copy
            }

            do {
                try await database.saveRevisions(cleared)
                break
            } catch {
                guard RecordConflictError(error: error) != nil, attempt + 1 < maxSaveRetry else {
                    throw error
                }
                current = try await remaining()
            }
        }

        try await remove([receipt.id])
    }

    private func remove(_ ids: [CKRecord.ID]) async throws {
        do {
            try await database.modifyRecords(saving: [], deleting: ids)
        } catch let error as CKError where error.code == .unknownItem {
            // Another writer can acknowledge the last vector and remove its receipt first.
            if ids.count > 1 {
                for id in ids {
                    try await remove([id])
                }
            }
        }
    }
}

extension CloudDatabase {
    @discardableResult func saveRevisions(_ records: [CKRecord]) async throws -> [CKRecord] {
        var saved: [CKRecord] = []
        for chunk in records.chunked(size: maxBatchSize) {
            let results = try await saveIfUnchanged(chunk)
            guard results.map(\.0) == chunk.map(\.recordID) else {
                throw CKError(.partialFailure)
            }
            saved += try results.map { try $0.1.get() }
        }
        return saved
    }
}
