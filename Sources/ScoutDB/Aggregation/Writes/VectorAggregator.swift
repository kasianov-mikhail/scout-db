//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

struct VectorAggregator {
    let database: any CloudDatabase
    let aggregates: [AggregateDefinition]
    let slots: VectorCache

    func prefetch(entity: String, records: [EntityRecord], ids: [CKRecord.ID], now: Date) async throws -> CachedRecords {
        let heads = aggregates.map { VectorIndex(entity: entity, aggregate: $0.name).recordID }
        var wanted = heads

        // Include likely destinations only when they fit in the same fetch.
        // Old groups and shards that grew are resolved from the actual layout.
        let reserved = min(ids.count, 100) + heads.count
        if reserved < maxBatchSize {
            let initial = layout(entity: entity, heads: [:])
            let candidates = initial.deltas(old: [], new: records, now: now)
            if reserved + candidates.count <= maxBatchSize {
                wanted += candidates.keys.map(\.recordID)
            }
        }

        let result = try await slots.records(ids: wanted, database: database, sources: ids)
        await slots.keep(records: heads.compactMap { result.records[$0] })
        return result
    }

    func layout(entity: String, heads: [CKRecord.ID: CKRecord]) -> ShardLayout {
        ShardLayout(
            aggregates.map { aggregate in
                let id = VectorIndex(entity: entity, aggregate: aggregate.name).recordID
                return ShardPlan(aggregate: aggregate, head: heads[id]?.indexPage)
            }
        )
    }

    func check(_ outcome: Outcome, slots touched: Set<VectorSlot>, layout: ShardLayout) async throws {
        let lost = touched.reduce(into: [VectorSlot: Int]()) { result, slot in
            result[slot] = outcome.lost[slot.recordID]
        }
        let raised = layout.raised(lost: lost)
        try await database.write(wanted: raised)

        for index in raised.keys {
            await slots.forget(id: index.recordID)
        }

        if let stranded = outcome.stranded {
            throw RecordConflictError(serverRecord: stranded)
        }
    }
}
