//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

public actor SchemaRegistry {
    private let database: any CloudDatabase
    private var cache: [String: EntityDefinition] = [:]
    private var loading: [String: Task<EntityDefinition, any Error>] = [:]

    /// Creates a registry backed by any `CloudDatabase` implementation.
    public init(database: any CloudDatabase) {
        self.database = database
    }

    func definition(entity: String) async throws -> EntityDefinition {
        if let cached = cache[entity] {
            return cached
        }
        if let inFlight = loading[entity] {
            return try await inFlight.value
        }

        let task = Task { () throws -> EntityDefinition in
            let id = SchemaDescriptorEntry.recordID(entity: entity)
            guard let record = try await database.fetchRecord(id: id) else {
                throw SchemaError.unknownEntity(entity)
            }
            return try SchemaDescriptorEntry(record: record).definition
        }

        loading[entity] = task
        defer {
            loading[entity] = nil
        }

        let definition = try await task.value
        cache[entity] = definition
        return definition
    }

    /// Loads published schemas into the registry in batches.
    ///
    /// Missing schemas stay uncached so a later lookup can confirm their absence.
    public func prefetchSchemas(for entities: [String]) async throws {
        let missing = Set(entities).filter { cache[$0] == nil && loading[$0] == nil }
        guard !missing.isEmpty else {
            return
        }

        let ids = missing.map { SchemaDescriptorEntry.recordID(entity: $0) }
        let records = try await database.fetchRecords(ids: ids, batchSize: maxBatchSize)
        let definitions = try records.map { record in
            let definition = try SchemaDescriptorEntry(record: record).definition
            guard missing.contains(definition.entity), SchemaDescriptorEntry.recordID(entity: definition.entity) == record.recordID else {
                throw SchemaError.malformedRecord(record.recordID.recordName)
            }
            return definition
        }

        // A concurrent read or publication may have populated the cache while we waited.
        for definition in definitions where cache[definition.entity] == nil && loading[definition.entity] == nil {
            cache[definition.entity] = definition
        }
    }

    /// The entity's schema as a caller sees it: the fields a write may carry
    /// and the rules over them, without the storage the library keeps to
    /// itself.
    ///
    public func schema(for entity: String) async throws -> EntitySchema {
        EntitySchema(definition: try await definition(entity: entity))
    }

    /// The entity's schema, or `nil` when nothing is published under the name.
    ///
    /// Only a genuinely missing descriptor maps to `nil`; a fetch that fails
    /// for any other reason — a network drop, a throttle — rethrows, so a
    /// caller deciding between creating and updating never mistakes a
    /// transient failure for a blank slate.
    ///
    public func publishedSchema(for entity: String) async throws -> EntitySchema? {
        do {
            return try await schema(for: entity)
        } catch SchemaError.unknownEntity {
            return nil
        }
    }

    func publish(definition: EntityDefinition) async throws {
        try definition.validate()
        let record = try SchemaDescriptorEntry(definition: definition).record
        try await database.modifyRecords(saving: [record], deleting: [])
        cache[definition.entity] = definition
    }
}
