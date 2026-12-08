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

    func reconcile(entity: String, proposal: @Sendable (EntityDefinition?) throws -> EntityDefinition?) async throws {
        let id = SchemaDescriptorEntry.recordID(entity: entity)
        for attempt in 1...4 {
            let stored = try await database.fetchRecord(id: id)
            let previous = try stored.map { try SchemaDescriptorEntry(record: $0).definition }
            guard let next = try proposal(previous) else {
                if let previous {
                    remember(previous)
                }
                return
            }

            try next.validate()
            let entry = SchemaDescriptorEntry(definition: next)
            let record: CKRecord

            if let stored {
                try entry.apply(to: stored)
                record = stored
            } else {
                record = try entry.record
            }

            do {
                guard let result = try await database.saveIfUnchanged([record]).first else {
                    throw SchemaError.malformedRecord(id.recordName)
                }

                _ = try result.1.get()
                remember(next)
                return
            } catch  where attempt < 4 && RecordConflictError(error: error) != nil {
                continue
            }
        }
    }

    private func remember(_ definition: EntityDefinition) {
        if (cache[definition.entity]?.version ?? 0) <= definition.version {
            cache[definition.entity] = definition
        }
    }

    func publish(definition: EntityDefinition) async throws {
        try definition.validate()
        let record = try SchemaDescriptorEntry(definition: definition).record
        try await database.modifyRecords(saving: [record], deleting: [])
        cache[definition.entity] = definition
    }
}
