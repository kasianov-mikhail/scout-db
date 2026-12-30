//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

struct VectorIndexReader {
    let database: any CloudDatabase
    let entity: String
    let aggregate: AggregateDefinition

    var head: IndexPage {
        get async throws {
            let index = VectorIndex(entity: entity, aggregate: aggregate.name)

            guard let record = try await database.fetchRecord(id: index.recordID) else {
                let empty = IndexPage(weeks: [], groups: [])
                try? await database.write(wanted: [index: empty])
                return empty
            }

            return try record.indexPage(id: index.recordID)
        }
    }

    func keys(weeks: [Date]) async throws -> [VectorKey] {
        var named: [CKRecord.ID: VectorIndex] = [:]

        for week in weeks {
            for part in 0..<aggregate.partCount {
                let index = VectorIndex(
                    entity: entity,
                    aggregate: aggregate.name,
                    week: week,
                    part: part
                )
                named[index.recordID] = index
            }
        }

        var keys: [VectorKey] = []
        while !named.isEmpty {
            let pages = try await database.fetchRecords(ids: Array(named.keys), batchSize: maxBatchSize)
            var next: [CKRecord.ID: VectorIndex] = [:]

            for record in pages {
                guard let index = named[record.recordID], let week = index.week else {
                    continue
                }

                let page = try record.indexPage(id: record.recordID)
                keys.append(contentsOf: page.groups.keys(week: week))

                if page.sealed {
                    for child in index.children {
                        next[child.recordID] = child
                    }
                }
            }
            named = next
        }
        return keys
    }
}

struct VectorKey {
    let group: String
    let week: Date
}

extension [String] {
    func keys(week: Date) -> [VectorKey] {
        map { VectorKey(group: $0, week: week) }
    }
}
