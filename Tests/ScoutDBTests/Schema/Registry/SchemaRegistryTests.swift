//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation
import ScoutDBTesting
import Testing

@testable import ScoutDB

@Suite("Registry records, filed among the entities")
struct SchemaRegistryTests {
    let database = InMemoryDatabase()
    let store: EntityStore
    let registry: SchemaRegistry

    init() async throws {
        registry = SchemaRegistry(database: database)
        store = EntityStore(database: database, registry: registry)
        try await store.schema("purchase")
            .field("product_id", .string, .required)
            .field("amount", .double)
            .create()
    }

    @Test("Prefetch batches distinct schemas and reuses the registry cache")
    func prefetchSchemas() async throws {
        try await store.schema("customer").field("name", .string).create()
        let reader = SchemaRegistry(database: database)
        database.resetRequests()

        try await reader.prefetchSchemas(for: ["customer", "purchase", "purchase"])
        try await reader.prefetchSchemas(for: ["purchase"])
        #expect(try await reader.schema(for: "customer").entity == "customer")
        #expect(try await reader.schema(for: "purchase").entity == "purchase")
        #expect(database.requests.total == 1)
        #expect(database.requests.records == 2)
    }

    @Test("Prefetch respects the batch limit and leaves missing descriptors uncached")
    func missingSchemas() async throws {
        database.resetRequests()
        try await registry.prefetchSchemas(for: [])
        #expect(database.requests.total == 0)
        try await registry.prefetchSchemas(for: (0...maxBatchSize).map { "item\($0)" })
        #expect(database.requests.total == 2)

        try await EntityStore(database: database, registry: SchemaRegistry(database: database))
            .schema("item0").field("name", .string).create()
        #expect(try await registry.publishedSchema(for: "item0")?.entity == "item0")
    }

    @Test("A failed batch can be retried without losing published schemas")
    func prefetchRetry() async throws {
        let reader = SchemaRegistry(database: database)
        database.errors = [CKError(.networkUnavailable)]
        await #expect(throws: CKError.self) {
            try await reader.prefetchSchemas(for: ["purchase"])
        }

        try await reader.prefetchSchemas(for: ["purchase"])
        #expect(try await reader.schema(for: "purchase").entity == "purchase")
    }

    @Test("A descriptor for the wrong entity cannot populate the registry")
    func mismatchedDescriptor() async throws {
        let wrong = CKRecord(recordType: "Entity", recordID: SchemaDescriptorEntry.recordID(entity: "other"))
        let purchase = try #require(database.records.first)
        wrong[Envelope.entity] = SchemaDescriptorEntry.namespace
        wrong["b_00"] = purchase["b_00"]
        try await database.modifyRecords(saving: [wrong], deleting: [])

        let reader = SchemaRegistry(database: database)
        await #expect(throws: SchemaError.malformedRecord(wrong.recordID.recordName)) {
            try await reader.prefetchSchemas(for: ["purchase", "other"])
        }

        database.resetRequests()
        _ = try await reader.schema(for: "purchase")
        #expect(database.requests.total == 1)
    }

    @Test("A descriptor is an Entity record under the reserved namespace")
    func descriptorShape() async throws {
        let name = SchemaDescriptorEntry.recordID(entity: "purchase").recordName
        let record = try #require(database.records.first { $0.recordID.recordName == name })

        #expect(record.recordType == "Entity")
        #expect(record[Envelope.entity] as? String == SchemaDescriptorEntry.namespace)
        #expect(record[Envelope.uuid] as? String == name)
        #expect(record[Envelope.version] as? Int64 == 1)
        #expect(record["b_00"] is Data)
    }

    @Test("A descriptor is named what CloudKit takes, whatever the entity is called")
    func descriptorNameIsLegal() {
        let entities = ["purchase", "__schema", "order line", "Ünïcøde", String(repeating: "e", count: 400)]

        for entity in entities {
            let id = SchemaDescriptorEntry.recordID(entity: entity)
            #expect(id.isLegalRecordName, "\(entity) is filed under \(id.recordName)")
        }

        #expect(Set(entities.map { SchemaDescriptorEntry.recordID(entity: $0) }).count == entities.count)
    }

    @Test("A published version overwrites the one before it")
    func onePerEntity() async throws {
        _ = try await store.schema("purchase")
            .field("product_id", .string, .required)
            .field("amount", .double)
            .field("status", .string)
            .update()

        let descriptors = database.records.filter {
            $0[Envelope.entity] as? String == SchemaDescriptorEntry.namespace
        }
        #expect(descriptors.map(\.recordID) == [SchemaDescriptorEntry.recordID(entity: "purchase")])
        #expect(descriptors.first?[Envelope.version] as? Int64 == 2)

        let definition = try await SchemaRegistry(database: database).definition(entity: "purchase")
        #expect(definition.version == 2, "A registry with no cache reads the descriptor by name")
    }

    @Test("A published schema reads back through the registry")
    func roundTrip() async throws {
        let definition = try await registry.definition(entity: "purchase")

        #expect(definition.version == 1)
        #expect(definition.fields.map(\.name) == ["product_id", "amount"])
    }

    @Test("A scan of the entity never reaches the descriptors")
    func descriptorsStayOutOfScans() async throws {
        try await store.write(
            [EntityWrite(values: ["product_id": .string("sku-1"), "amount": .double(9.99)], uuid: "p-1")],
            entity: "purchase"
        )

        let records = try await store.query("purchase").take(100)
        #expect(records.map(\.uuid) == ["p-1"])
        #expect(try await store.query("purchase").count() == 1)
    }

    @Test("A published entity reads back through publishedSchema")
    func publishedSchemaPresent() async throws {
        let schema = try #require(await registry.publishedSchema(for: "purchase"))
        #expect(schema.fields.map(\.name) == ["product_id", "amount"])
    }

    @Test("An unpublished entity reads back as nil, not an error")
    func publishedSchemaAbsent() async throws {
        #expect(try await registry.publishedSchema(for: "unheard-of") == nil)
    }

    @Test("A fetch that fails does not read as an absent schema")
    func publishedSchemaRethrows() async throws {
        let registry = SchemaRegistry(database: Outage())

        await #expect(throws: CKError.self) {
            try await registry.publishedSchema(for: "purchase")
        }
    }

    @Test("The reserved namespace is not a name a caller may declare")
    func reservedNamespace() async throws {
        await #expect(throws: SchemaError.invalidDefinition(.reservedEntity(SchemaDescriptorEntry.namespace))) {
            try await store.schema(SchemaDescriptorEntry.namespace)
                .field("product_id", .string)
                .create()
        }
    }
}

private struct Outage: CloudDatabase {
    func records(matching query: CKQuery, desiredKeys: [String]?, resultsLimit: Int) async throws -> QueryPage {
        throw CKError(.networkUnavailable)
    }

    func records(continuingMatchFrom cursor: QueryCursor, desiredKeys: [String]?, resultsLimit: Int) async throws
        -> QueryPage
    {
        throw CKError(.networkUnavailable)
    }

    func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async throws {
        throw CKError(.networkUnavailable)
    }

    func saveIfUnchanged(_ records: [CKRecord]) async throws -> [(CKRecord.ID, Result<CKRecord, any Error>)] {
        throw CKError(.networkUnavailable)
    }

    func fetchRecord(id: CKRecord.ID) async throws -> CKRecord? {
        throw CKError(.networkUnavailable)
    }

    func fetchRecords(ids: [CKRecord.ID]) async throws -> [CKRecord] {
        throw CKError(.networkUnavailable)
    }
}
