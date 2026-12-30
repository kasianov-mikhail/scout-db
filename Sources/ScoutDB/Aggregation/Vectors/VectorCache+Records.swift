//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

struct CachedRecords {
    let records: [CKRecord.ID: CKRecord]
    let cold: Set<CKRecord.ID>
}

extension VectorCache {
    func records(ids: [CKRecord.ID], database: any CloudDatabase, sources: [CKRecord.ID] = []) async throws -> CachedRecords {
        var records: [CKRecord.ID: CKRecord] = [:]
        var cold: Set<CKRecord.ID> = []

        for id in ids {
            if let cached = record(id: id) {
                records[id] = cached
            } else {
                cold.insert(id)
            }
        }

        // Keep the existing limit on full source records, including assets.
        var batches = sources.chunked(size: 100)
        if let first = batches.first, first.count + cold.count <= maxBatchSize {
            batches[0] += cold
        } else {
            batches += Array(cold).chunked(size: maxBatchSize)
        }

        for record in try await batches.orderedBatches(body: database.fetchRecords(ids:)) {
            records[record.recordID] = record
        }
        return CachedRecords(records: records, cold: cold)
    }
}
