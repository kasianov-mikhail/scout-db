//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

private let maxIndexRetry = 3

extension CloudDatabase {
    func write(wanted: [VectorIndex: IndexPage], prefetched: [CKRecord]? = nil, hints: ShardHints? = nil) async throws {
        var level = wanted
        var initial = prefetched
        while !level.isEmpty {
            level = try await writeLevel(level, prefetched: initial, hints: hints)
            initial = nil
        }
    }

    private func writeLevel(_ wanted: [VectorIndex: IndexPage], prefetched: [CKRecord]?, hints: ShardHints?) async throws -> [VectorIndex: IndexPage] {
        let fetched: [CKRecord]
        if let prefetched {
            fetched = prefetched
        } else {
            fetched = try await fetchRecords(ids: wanted.keys.map(\.recordID), batchSize: maxBatchSize)
        }
        var stored = Dictionary(uniqueKeysWithValues: fetched.map { ($0.recordID, $0) })

        var confirmed: [VectorIndex: IndexPage] = [:]
        var pending = wanted
        var next: [VectorIndex: IndexPage] = [:]

        for attempt in 0...maxIndexRetry where !pending.isEmpty {
            var changes: [CKRecord] = []
            var indexes: [CKRecord.ID: VectorIndex] = [:]

            for (index, additions) in pending {
                let id = index.recordID
                let page = try stored[id]?.indexPage(id: id) ?? IndexPage(weeks: [], groups: [])

                let update = try page.adding(
                    additions,
                    at: index,
                    creating: stored[id] == nil,
                    contended: attempt == maxIndexRetry
                )

                if let data = update.data {
                    let record = stored[id] ?? CKRecord(index: index)
                    record[IndexPage.key] = data
                    changes.append(record)
                    indexes[id] = index
                }

                if hints != nil, !additions.shards.isEmpty {
                    confirmed[index] = update.page
                }
                next.merge(update.children) { _, latest in latest }
            }

            var retry: [VectorIndex: IndexPage] = [:]
            for chunk in changes.chunked(size: maxBatchSize) {
                for (id, result) in try await saveIfUnchanged(chunk) {
                    guard case .failure(let error) = result else {
                        continue
                    }
                    guard let conflict = RecordConflictError(error: error), let index = indexes[id] else {
                        throw error
                    }

                    stored[id] = conflict.serverRecord
                    retry[index] = pending[index]
                    for child in index.children {
                        next[child] = nil
                    }
                }
            }
            pending = retry
        }

        guard pending.isEmpty else {
            throw VectorIndexError.contended
        }
        if !confirmed.isEmpty {
            hints?.remember(confirmed)
        }
        return next
    }
}

extension CKRecord {
    fileprivate convenience init(index: VectorIndex) {
        self.init(recordType: SchemaDescriptorEntry.recordType, recordID: index.recordID)
        self[Envelope.entity] = VectorIndex.namespace
        self[Envelope.uuid] = index.recordID.recordName
        self[Envelope.version] = Int64(1)
    }
}

enum VectorIndexError: Error {
    case contended
    case oversizedGroup
    case exhausted
}
