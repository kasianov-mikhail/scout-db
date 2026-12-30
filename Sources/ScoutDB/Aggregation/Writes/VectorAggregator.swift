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
    var hints: ShardHints?

    func prefetch(entity: String, records: [EntityRecord], ids: [CKRecord.ID], now: Date) async throws -> CachedRecords {
        let heads = aggregates.map { VectorIndex(entity: entity, aggregate: $0.name).recordID }
        let cached = await slots.pages(heads)
        let week = now.weekStart.millisecondsSince1970
        let saved = cached.count < heads.count ? hints?.load(week: week) : nil
        var wanted = heads

        // Include likely destinations only when they fit in the same fetch.
        // Old groups and shards that grew are resolved from the actual layout.
        let reserved = min(ids.count, 100) + heads.count
        if reserved < maxBatchSize {
            let initial = layout(entity: entity, saved: saved) { cached[$0] }
            let candidates = initial.deltas(old: [], new: records, now: now)
            if reserved + candidates.count <= maxBatchSize {
                wanted += candidates.keys.map(\.recordID)
            }
        }

        let result = try await slots.records(ids: wanted, database: database, sources: ids)
        await slots.keep(records: heads.compactMap { result.records[$0] })

        if let hints, cached.count < heads.count {
            var pages: [CKRecord.ID: IndexPage] = [:]
            for id in heads where result.cold.contains(id) {
                pages[id] = result.records[id]?.indexPage ?? IndexPage(weeks: [], groups: [])
            }
            hints.update(pages: pages, week: week, previous: saved)
        }
        return result
    }

    func layout(entity: String, heads: [CKRecord.ID: CKRecord]) -> ShardLayout {
        layout(entity: entity) { heads[$0]?.indexPage }
    }

    private func layout(entity: String, saved: ShardHints.Snapshot? = nil, page: (CKRecord.ID) -> IndexPage?) -> ShardLayout {
        ShardLayout(
            aggregates.map { aggregate in
                let id = VectorIndex(entity: entity, aggregate: aggregate.name).recordID
                let head = page(id)
                if head == nil, let saved {
                    return saved.plan(aggregate: aggregate, id: id)
                }
                return ShardPlan(aggregate: aggregate, head: head)
            }
        )
    }

    func check(_ outcome: Outcome, slots touched: Set<VectorSlot>, layout: ShardLayout) async throws {
        let lost = touched.reduce(into: [VectorSlot: Int]()) { result, slot in
            result[slot] = outcome.lost[slot.recordID]
        }
        let raised = layout.raised(lost: lost)
        try await database.write(wanted: raised, hints: hints)

        for index in raised.keys {
            await slots.forget(id: index.recordID)
        }

        if let stranded = outcome.stranded {
            throw RecordConflictError(serverRecord: stranded)
        }
    }
}
