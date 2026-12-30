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

@_spi(AggregateSeeding) @testable import ScoutDB

@Suite("The index that names the vectors")
struct VectorIndexTests {
    let database = InMemoryDatabase()
    let noon = Date(timeIntervalSince1970: 36_000)

    private let counting = AggregateDefinition(group: "product", date: "date")
    private let spread = AggregateDefinition(group: "product", date: "date", parts: 8)
    private let products = (0..<64).map { "sku-\($0)" }

    private var offPart: String? {
        products.first { $0.bucket(count: spread.partCount) != 0 }
    }

    private let payment = makeDefinition(
        entity: "payment",
        version: 1,
        fields: [
            FieldDefinition(name: "product", type: .string, storage: .slot(.string, "s_02")),
            FieldDefinition(name: "amount", type: .double, storage: .slot(.double, "d_00")),
            FieldDefinition(name: "date", type: .timestamp, storage: .slot(.timestamp, "t_00")),
        ]
    )

    private func payments(_ products: [String], at date: Date? = nil) -> [EntityRecord] {
        products.enumerated().map { index, product in
            EntityRecord(
                entity: "payment",
                uuid: "p-\(index)",
                schemaVersion: 1,
                values: ["product": .string(product), "amount": .double(1), "date": .date(date ?? noon)]
            )
        }
    }

    private func page(week: Date?, part: Int) -> IndexPage {
        let index = VectorIndex(entity: "payment", aggregate: counting.name, week: week, part: part)

        let stored = database.records.first { $0.recordID == index.recordID }
        return stored?.indexPage ?? IndexPage(weeks: [], groups: [])
    }

    private var head: IndexPage {
        page(week: nil, part: 0)
    }

    private func groups(week: Date, parts: Int = 1) -> [String] {
        Set((0..<parts).flatMap { page(week: week, part: $0).groups }).sorted()
    }

    private func aggregator(_ slots: VectorCache = VectorCache()) -> VectorAggregator {
        aggregator(counting, slots: slots)
    }

    private func aggregator(_ aggregate: AggregateDefinition, slots: VectorCache = VectorCache()) -> VectorAggregator {
        VectorAggregator(database: database, aggregates: [aggregate], slots: slots)
    }

    @Test("A write names the week it lands in and the group it counts")
    func namesWhatItWrote() async throws {
        try await aggregator().rebalance(old: [], new: payments(["app", "book"]))

        #expect(head.weeks == [noon.weekStart.millisecondsSince1970])
        #expect(groups(week: noon.weekStart) == ["app", "book"])
    }

    @Test("A second week joins the first rather than replacing it")
    func weeksAccumulate() async throws {
        let later = noon.addingTimeInterval(7 * 86_400)

        try await aggregator().rebalance(old: [], new: payments(["app"]))
        try await aggregator().rebalance(old: [], new: payments(["app"], at: later))

        #expect(
            head.weeks == [
                noon.weekStart.millisecondsSince1970, later.weekStart.millisecondsSince1970,
            ]
        )
        #expect(groups(week: later.weekStart) == ["app"])
    }

    @Test("A group already named is not written twice")
    func groupsStayDistinct() async throws {
        try await aggregator().rebalance(old: [], new: payments(["app"]))
        database.resetRequests()

        try await aggregator().rebalance(old: [], new: payments(["app"]))

        #expect(groups(week: noon.weekStart) == ["app"])
        #expect(database.requests[.conditionalSave] == 1)
    }

    @Test("A vector written by an earlier run is named without being rewritten")
    func coldSlotIsNamedAgain() async throws {
        try await aggregator().rebalance(old: [], new: payments(["app"]))

        for record in database.records where record.recordID.recordName.hasPrefix("index-") {
            try await database.modifyRecords(saving: [], deleting: [record.recordID])
        }

        try await aggregator().rebalance(old: [], new: payments(["app"]))

        #expect(head.weeks == [noon.weekStart.millisecondsSince1970])
        #expect(groups(week: noon.weekStart) == ["app"])
    }

    @Test("A failed index write leaves no vector behind")
    func indexPrecedesTheVector() async throws {
        database.writeErrors = [CKError(.networkFailure)]

        await #expect(throws: (any Error).self) {
            try await aggregator().rebalance(old: [], new: payments(["app"]))
        }

        #expect(database.records.filter { $0.recordType == VectorSlot.recordType }.isEmpty)
    }

    @Test("A page that does not decode is refused rather than read as empty")
    func malformedPageIsRefused() async throws {
        try await aggregator().rebalance(old: [], new: payments(["app"]))

        let head = VectorIndex(entity: "payment", aggregate: counting.name)
        let record = try #require(database.records.first { $0.recordID == head.recordID })
        record[IndexPage.key] = Data([0x7b, 0x00])

        await #expect(throws: SchemaError.malformedRecord(head.recordID.recordName)) {
            try await VectorReader(database: database, definition: payment, aggregate: counting)
                .rows(groups: nil)
        }
        await #expect(throws: SchemaError.malformedRecord(head.recordID.recordName)) {
            try await database.write(
                wanted: [
                    VectorSlot(
                        entity: "payment",
                        aggregate: counting.name,
                        group: "book",
                        shard: nil,
                        part: 0,
                        week: noon.weekStart
                    )
                ]
                .indexPages
            )
        }
    }

    @Test("A read of an aggregate nothing has written leaves the head behind for the next one")
    func readSeedsTheMissingHead() async throws {
        let head = VectorIndex(entity: "payment", aggregate: counting.name)

        let rows = try await VectorReader(database: database, definition: payment, aggregate: counting)
            .rows(groups: nil)

        #expect(rows.isEmpty)

        let record = try #require(database.records.first { $0.recordID == head.recordID })
        #expect(record.indexPage == IndexPage(weeks: [], groups: []))

        database.resetRequests()
        _ = try await VectorReader(database: database, definition: payment, aggregate: counting).rows(groups: nil)

        #expect(database.requests[.conditionalSave] == 0, "A head that stands is read, not written again")
    }

    @Test("A read leaves the head a write already named as it is")
    func readKeepsTheStandingHead() async throws {
        try await aggregator().rebalance(old: [], new: payments(["app"]))

        _ = try await VectorReader(database: database, definition: payment, aggregate: counting).rows(groups: nil)

        #expect(head.weeks == [noon.weekStart.millisecondsSince1970])
        #expect(groups(week: noon.weekStart) == ["app"])
    }

    @Test("A fold reads every group the index names")
    func foldSeesEveryGroup() async throws {
        try await aggregator().rebalance(old: [], new: payments(["app", "book", "toy"]))

        let rows = try await VectorReader(database: database, definition: payment, aggregate: counting)
            .rows(groups: nil)
            .vectorRows(kind: .sum)

        #expect(rows.keys.sorted() == ["app", "book", "toy"])
        #expect(rows.values.reduce(0, +) == 3)
    }

    @Test("An aggregate without parts keeps one page per week")
    func unsplitAggregateWritesOnePage() async throws {
        try await aggregator().rebalance(old: [], new: payments(products))

        #expect(page(week: noon.weekStart, part: 0).groups == products.sorted())
        #expect((1..<8).allSatisfy { page(week: noon.weekStart, part: $0).groups.isEmpty })
    }

    @Test("A week's groups spread over the aggregate's parts by name")
    func groupsSpreadOverParts() async throws {
        try await aggregator(spread).rebalance(old: [], new: payments(products))

        let pages = (0..<spread.partCount).map { page(week: noon.weekStart, part: $0).groups }

        #expect(pages.filter { !$0.isEmpty }.count > 1)
        for (part, named) in pages.enumerated() {
            #expect(named.allSatisfy { $0.bucket(count: spread.partCount) == part })
        }
        #expect(groups(week: noon.weekStart, parts: spread.partCount) == products.sorted())
    }

    @Test("Raising the parts keeps the page written before them readable")
    func unsplitPageIsRead() async throws {
        let product = try #require(offPart)

        try await aggregator().rebalance(old: [], new: payments([product]))

        let rows = try await VectorReader(database: database, definition: payment, aggregate: spread)
            .rows(groups: nil)
            .vectorRows(kind: .sum)

        #expect(rows == [product: 1])
    }

    @Test("A group named in the old page and in its part is counted once")
    func overlappingPagesCountOnce() async throws {
        let product = try #require(offPart)

        try await aggregator().rebalance(old: [], new: payments([product]))
        try await aggregator(spread).rebalance(old: [], new: payments([product]))

        #expect(page(week: noon.weekStart, part: 0).groups == [product])
        #expect(page(week: noon.weekStart, part: product.bucket(count: spread.partCount)).groups == [product])

        let rows = try await VectorReader(database: database, definition: payment, aggregate: spread)
            .rows(groups: nil)
            .vectorRows(kind: .sum)

        #expect(rows == [product: 2])
    }

    @Test("An index page that changed under the write merges into the server's copy without a second fetch")
    func lostRaceMergesIntoTheServerCopy() async throws {
        let index = VectorIndex(entity: "payment", aggregate: counting.name)
        try await database.write(wanted: [index: IndexPage(weeks: [1], groups: [])])

        let racing = RacingIndexWrites(backing: database, rival: [index: IndexPage(weeks: [2], groups: [])])
        try await racing.write(wanted: [index: IndexPage(weeks: [3], groups: [])])

        #expect(head.weeks == [1, 2, 3])
        #expect(racing.fetches == 1)
    }

    @Test("The first part keeps the name the week page had before the parts")
    func firstPartKeepsItsName() {
        let week = noon.weekStart
        let index = VectorIndex(entity: "payment", aggregate: counting.name, week: week, part: 0)
        let components = ["payment", counting.name, String(week.millisecondsSince1970)]

        #expect(index.recordID.recordName == "index-" + contentDigest(components: components))
    }
}

private final class RacingIndexWrites: CloudDatabase, @unchecked Sendable {
    private let backing: InMemoryDatabase
    private let lock = NSLock()
    private var rival: [VectorIndex: IndexPage]?
    private var fetchCount = 0
    private var failing: Set<CKRecord.ID>

    init(backing: InMemoryDatabase, rival: [VectorIndex: IndexPage]? = nil, failing: Set<CKRecord.ID> = []) {
        self.backing = backing
        self.rival = rival
        self.failing = failing
    }

    var fetches: Int {
        lock.withLock { fetchCount }
    }

    func records(matching query: CKQuery, desiredKeys: [String]?, resultsLimit: Int) async throws -> QueryPage {
        try await backing.records(matching: query, desiredKeys: desiredKeys, resultsLimit: resultsLimit)
    }

    func records(continuingMatchFrom cursor: QueryCursor, desiredKeys: [String]?, resultsLimit: Int) async throws
        -> QueryPage
    {
        try await backing.records(continuingMatchFrom: cursor, desiredKeys: desiredKeys, resultsLimit: resultsLimit)
    }

    func modifyRecords(saving records: [CKRecord], deleting recordIDs: [CKRecord.ID]) async throws {
        try await backing.modifyRecords(saving: records, deleting: recordIDs)
    }

    func saveIfUnchanged(_ records: [CKRecord]) async throws -> [(CKRecord.ID, Result<CKRecord, any Error>)] {
        let fail = lock.withLock {
            records.contains { failing.remove($0.recordID) != nil }
        }
        if fail {
            throw CKError(.networkFailure)
        }
        if let rival = lock.withLock({ self.rival.take() }) {
            try await backing.write(wanted: rival)
        }
        return try await backing.saveIfUnchanged(records)
    }

    func fetchRecord(id: CKRecord.ID) async throws -> CKRecord? {
        try await backing.fetchRecord(id: id)
    }

    func fetchRecords(ids: [CKRecord.ID]) async throws -> [CKRecord] {
        lock.withLock { fetchCount += 1 }
        return try await backing.fetchRecords(ids: ids)
    }
}

extension VectorIndexTests {
    private var root: VectorIndex {
        VectorIndex(entity: "payment", aggregate: counting.name, week: noon.weekStart, part: 0)
    }

    private var reader: VectorIndexReader {
        VectorIndexReader(database: database, entity: "payment", aggregate: counting)
    }

    private func createPayment(in store: EntityStore) async throws {
        try await store.schema("payment")
            .field("product", .string, .ungrouped)
            .field("date", .timestamp, .ungrouped)
            .count(by: "product", at: "date")
            .create()
    }

    private func fillPage() async throws -> String {
        let overhead = try JSONEncoder().encode(IndexPage(weeks: [], groups: [""])).count
        let group = String(repeating: "x", count: 750_000 - overhead)
        try await database.write(wanted: [root: IndexPage(weeks: [], groups: [group])])
        let record = try #require(database.records.first { $0.recordID == root.recordID })
        #expect((record[IndexPage.key] as? Data)?.count == 750_000)
        #expect(record.indexPage?.sealed == false)
        return group
    }

    @Test("Regular writes and aggregate seeding automatically split full weekly pages", arguments: [false, true])
    func automaticGrowth(seeding: Bool) async throws {
        let original = try await fillPage()
        let store = EntityStore(database: database, registry: SchemaRegistry(database: database))
        try await createPayment(in: store)

        try await store.seedAggregate(
            entity: "payment",
            aggregate: counting.name,
            week: noon.weekStart,
            shardCount: 1,
            vectors: [(original, 0, [noon.hourOfWeek: 7.0])]
        )

        if seeding {
            try await store.seedAggregate(
                entity: "payment",
                aggregate: counting.name,
                week: noon.weekStart,
                shardCount: 1,
                vectors: [("extra", 0, [noon.hourOfWeek: 1.0])]
            )
        } else {
            let entry = EntityWrite(values: ["product": .string("extra"), "date": .date(noon)], uuid: "p-1")
            try await store.write([entry], entity: "payment")
        }

        let page = page(week: noon.weekStart, part: 0)
        #expect(page.sealed)
        #expect(page.groups == [original])
        let totals = try await store.query("payment").totals(metric: .sum, group: "product")
        #expect(totals.count == 2)
        #expect(totals.first { $0.group == original }?.value == 7)
        #expect(totals.first { $0.group == "extra" }?.value == 1)
    }

    @Test("Concurrent splits preserve the old page and route both writers through the winning branch")
    func concurrentSplit() async throws {
        let original = try await fillPage()
        let rival = RacingIndexWrites(backing: database, rival: [root: IndexPage(weeks: [], groups: ["rival"])])
        let additions = [root: IndexPage(weeks: [], groups: [original, "new"])]
        try await rival.write(wanted: additions)
        try await database.write(wanted: additions)

        let page = page(week: noon.weekStart, part: 0)
        #expect(page.sealed)
        #expect(page.groups.contains(original))
        let keys = try await reader.keys(weeks: [noon.weekStart])
        #expect(keys.count == 3)
        #expect(Set(keys.map(\.group)) == [original, "rival", "new"])
    }

    @Test("A batch can span several levels without exceeding the page limit")
    func multipleLevels() async throws {
        let groups = (0..<18).map { String($0) + String(repeating: "y", count: 100_000) }
        let additions = [root: IndexPage(weeks: [], groups: groups)]
        try await database.write(wanted: additions)
        database.resetRequests()
        try await database.write(wanted: additions)
        #expect(database.requests[.conditionalSave] == 0)

        let keys = try await reader.keys(weeks: [noon.weekStart])
        #expect(keys.count == groups.count)
        #expect(Set(keys.map(\.group)) == Set(groups))
        #expect(database.records.compactMap(\.indexPage).filter(\.sealed).count >= 2)
        for record in database.records {
            let payload = try #require(record[IndexPage.key] as? Data)
            #expect(payload.count <= 750_000)
        }
    }

    @Test("A single oversized group fails without publishing a branch")
    func oversizedKey() async throws {
        let page = IndexPage(weeks: [], groups: [String(repeating: "é", count: 380_000)])
        await #expect(throws: VectorIndexError.oversizedGroup) {
            try await database.write(wanted: [root: page])
        }
        #expect(database.records.isEmpty)
    }

    @Test("Three conflicts split the affected weekly page only")
    func contention() async throws {
        try await database.write(wanted: [root: IndexPage(weeks: [], groups: ["old"])])
        let record = try #require(database.records.first)
        database.writeErrors = (0..<3).map { _ in RecordConflictError(serverRecord: record.duplicate()) }
        try await database.write(wanted: [root: IndexPage(weeks: [], groups: ["new"])])

        #expect(page(week: noon.weekStart, part: 0).sealed)
        let keys = try await reader.keys(weeks: [noon.weekStart])
        #expect(keys.map(\.group).sorted() == ["new", "old"])
    }

    @Test("A failed child save can be retried after restart with the same UUID")
    func retryChildAfterRestart() async throws {
        let transport = RacingIndexWrites(backing: database, failing: Set(root.children.map(\.recordID)))
        let registry = SchemaRegistry(database: transport)
        let store = EntityStore(database: transport, registry: registry)
        try await createPayment(in: store)

        _ = try await fillPage()
        let batch = [EntityWrite(values: ["product": .string("new"), "date": .date(noon)], uuid: "same")]
        await #expect(throws: CKError.self) {
            try await store.write(batch, entity: "payment")
        }
        #expect(page(week: noon.weekStart, part: 0).sealed)
        #expect(try await store.fetch(entity: "payment", uuids: ["same"]).isEmpty)

        let restarted = EntityStore(database: database, registry: SchemaRegistry(database: database))
        try await restarted.write(batch, entity: "payment")
        try await restarted.write(batch, entity: "payment")
        let totals = try await restarted.query("payment").totals(metric: .sum, group: "product")
        #expect(totals.map(\.group) == ["new"])
        #expect(totals.map(\.value) == [1])
    }
}
