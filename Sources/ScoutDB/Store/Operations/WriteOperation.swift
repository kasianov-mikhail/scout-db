//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

struct WriteOperation: Sendable {
    let database: any CloudDatabase
    let definition: EntityDefinition
    let aggregator: VectorAggregator

    func save(batch: [EntityWrite]) async throws -> [String] {
        var stored: Set<String> = []

        let records = try batch.map { entry in
            let resolved = try definition.resolve(values: entry.values, version: definition.version)

            if let assigned = entry.uuid {
                stored.insert(assigned)
            }

            return EntityRecord(
                entity: definition.entity,
                uuid: entry.uuid ?? UUID().uuidString,
                schemaVersion: definition.version,
                values: resolved
            )
        }
        .upserts

        let encoder = EntityEncoder(definition: definition)
        if definition.aggregates.isEmpty {
            let raw = try records.map { try encoder.encode(entityRecord: $0) }
            for chunk in raw.chunked(size: maxBatchSize) {
                try await database.modifyRecords(saving: chunk, deleting: [])
            }
        } else {
            for chunk in records.chunked(size: maxBatchSize) {
                try await saveAggregates(chunk, assigned: stored, encoder: encoder)
            }
        }
        return records.map(\.uuid)
    }

    private func saveAggregates(_ records: [EntityRecord], assigned: Set<String>, encoder: EntityEncoder) async throws {
        let ids = records.map(\.uuid).filter(assigned.contains).map(CKRecord.ID.init(recordName:))
        let token = VectorReceipt.makeToken()
        let now = Date()
        let loaded = try await aggregator.prefetch(entity: definition.entity, records: records, ids: ids, now: now)
        var previous = try checked(ids.compactMap { loaded.records[$0] })

        if try previous.contains(where: { try $0.pendingWrite != nil }) {
            try await aggregator.resume(previous)
            previous = try await checked(database.fetchRecords(ids: ids, batchSize: 100))
        }

        let byName = Dictionary(uniqueKeysWithValues: previous.map { ($0.recordID.recordName, $0) })
        let decoder = EntityDecoder(definition: definition)
        let layout = aggregator.layout(entity: definition.entity, heads: loaded.records)
        var names: Set<String> = []
        var touched: Set<VectorSlot> = []
        var sources: [CKRecord] = []

        for record in records {
            let existing = byName[record.uuid]
            if let existing, try existing.pendingWrite != nil {
                throw RecordConflictError(serverRecord: existing)
            }

            let old = try existing.map { try decoder.decode(record: $0) }
            let changes = layout.deltas(old: old.map { [$0] } ?? [], new: [record], now: now)
            let source = try encoder.encode(entityRecord: record, replacing: existing)

            if !changes.isEmpty {
                try PendingWrite(record: source, deltas: changes, token: token).store(in: source)
                touched.formUnion(changes.keys)
                names.insert(record.uuid)
            }
            sources.append(source)
        }

        if touched.isEmpty {
            try await database.saveRevisions(sources)
            return
        }

        let receipt = VectorReceipt(token: token, names: names, fallback: false)
        let recovery = AggregateRecovery(database: database, receipt: receipt)
        let vectors = try await aggregator.reserve(slots: touched, prefetched: loaded, recovery: recovery)
        let saved = try await recovery.publish(sources)

        let outcome = try await aggregator.save(vectors) { records, attempt in
            try await recovery.prepare(records, sources: attempt == 0 ? saved : nil)
        }

        try await aggregator.check(outcome, slots: touched, layout: layout)
        try await recovery.finish(saved)
        await aggregator.slots.completed(receipt.id)
    }

    private func checked(_ records: [CKRecord]) throws -> [CKRecord] {
        guard records.allSatisfy({ $0[Envelope.entity] as? String == definition.entity }) else {
            throw CKError(.invalidArguments)
        }
        return records
    }
}

extension [EntityRecord] {
    fileprivate var upserts: [EntityRecord] {
        var position: [String: Int] = [:]
        var records: [EntityRecord] = []

        for record in self {
            if let index = position[record.uuid] {
                records[index] = record
            } else {
                position[record.uuid] = records.count
                records.append(record)
            }
        }

        return records
    }
}

extension EntityStore {
    func write(entity: String) async throws -> WriteOperation {
        let entry = try await registry.descriptor(entity: entity)

        return WriteOperation(
            database: database,
            definition: entry.definition,
            aggregator: VectorAggregator(
                database: database,
                aggregates: entry.definition.aggregates,
                slots: slots,
                hints: entry.hints
            )
        )
    }
}
