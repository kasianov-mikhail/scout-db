//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

actor VectorCache {
    private var entries: [CKRecord.ID: Entry] = [:]
    private var completed: [CKRecord.ID] = []
    private var clock: Int64 = 0
    private let limit: Int

    init(limit: Int = 200) {
        self.limit = limit
    }

    func record(id: CKRecord.ID) -> CKRecord? {
        guard let entry = entries[id] else {
            return nil
        }
        entries[id] = Entry(record: entry.record, usage: tick())
        return entry.record.duplicate()
    }

    func pages(_ ids: [CKRecord.ID]) -> [CKRecord.ID: IndexPage] {
        var pages: [CKRecord.ID: IndexPage] = [:]
        for id in ids {
            pages[id] = entries[id]?.record.indexPage
        }
        return pages
    }

    func completed(_ id: CKRecord.ID) {
        completed.append(id)
        if completed.count > limit {
            completed.removeFirst()
        }
    }

    func unresolved(_ ids: Set<CKRecord.ID>) -> Set<CKRecord.ID> {
        ids.subtracting(completed)
    }

    func forget(id: CKRecord.ID) {
        entries[id] = nil
    }

    func keep(record: CKRecord) {
        entries[record.recordID] = Entry(record: record.duplicate(), usage: tick())
        evict()
    }

    func keep(records: [CKRecord]) {
        for record in records {
            keep(record: record)
        }
    }

    private func tick() -> Int64 {
        clock += 1
        return clock
    }

    private func evict() {
        guard entries.count > limit + limit / 10 else {
            return
        }
        for victim in entries.values.sorted().prefix(entries.count - limit) {
            entries[victim.record.recordID] = nil
        }
    }
}

private struct Entry: Comparable {
    let record: CKRecord
    let usage: Int64

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.usage < rhs.usage
    }
}
