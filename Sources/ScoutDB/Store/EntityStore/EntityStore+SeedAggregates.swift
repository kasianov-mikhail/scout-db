//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

extension EntityStore {
    /// Writes pre-folded hourly values for one aggregate and UTC week in an isolated seed database.
    ///
    /// Each input replaces a whole group/shard vector. Repeating the same batch is safe.
    /// Callers must finish seeding before allowing normal writes to the same vectors.
    ///
    @_spi(AggregateSeeding)
    public func seedAggregate(entity: String, aggregate name: String, week: Date, shardCount: Int, vectors: [(group: String, shard: Int, hours: [Int: Double])]) async throws {
        guard week.timeIntervalSince1970.isFinite, abs(week.timeIntervalSince1970) < Double(Int64.max) / 2_000 else {
            throw CKError(.invalidArguments)
        }
        guard week == week.weekStart, shardCount > 0 else {
            throw CKError(.invalidArguments)
        }

        let definition = try await registry.definition(entity: entity)
        guard let aggregate = definition.aggregates.first(where: { $0.name == name }), shardCount >= (aggregate.shards ?? 1) else {
            throw CKError(.invalidArguments)
        }

        var records: [VectorSlot: CKRecord] = [:]
        for vector in vectors {
            guard (0..<shardCount).contains(vector.shard), !vector.hours.isEmpty else {
                throw CKError(.invalidArguments)
            }
            guard aggregate.groupBy != nil || aggregate.measure?.histogram != nil || vector.group.isEmpty else {
                throw CKError(.invalidArguments)
            }
            let validHours = vector.hours.allSatisfy { hour, value in
                (0..<Date.hoursPerWeek).contains(hour) && value.isFinite
                    && (aggregate.since.map { week.hour(index: hour) >= $0 } ?? true)
            }
            guard validHours else {
                throw CKError(.invalidArguments)
            }

            let slot = VectorSlot(
                entity: entity, aggregate: name, group: vector.group, shard: vector.shard,
                part: vector.group.bucket(count: aggregate.partCount), week: week
            )
            guard records[slot] == nil else {
                throw CKError(.invalidArguments)
            }
            let record = CKRecord(recordType: VectorSlot.recordType, recordID: slot.recordID)
            VectorDelta(kind: aggregate.fold, cells: vector.hours).apply(record: record)
            records[slot] = record
        }

        guard !records.isEmpty else {
            return
        }

        for batch in Array(records.values).chunked(size: maxBatchSize) {
            try await database.modifyRecords(saving: batch, deleting: [])
        }

        let head = VectorIndex(entity: entity, aggregate: name)
        let weekKey = week.millisecondsSince1970
        var pages = Array(records.keys).indexPages
        pages[head] = IndexPage(weeks: [weekKey], groups: [], shards: [String(weekKey): shardCount])
        try await database.write(wanted: pages)
    }
}
