//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

struct ShardHints: Sendable {
    let file: URL

    init?(schema: CKRecord, directory: URL?) {
        guard let directory, let revision = schema.overrides.changeTag ?? schema.recordChangeTag else {
            return nil
        }

        // CKDatabase exposes no container identifier. Scope predictions to a published schema revision.
        let key = contentDigest(components: [schema.recordID.recordName, revision])
        file = directory.appending(path: "ScoutDB-Shards-" + key)
    }

    struct Snapshot: Codable, Equatable {
        let week: Int64
        let widths: [String: Int]
        let groups: [String: [String: Int]]?

        func plan(aggregate: AggregateDefinition, id: CKRecord.ID) -> ShardPlan {
            let page = widths[id.recordName].map { IndexPage(weeks: [], groups: [], shards: [String(week): $0]) }
            return ShardPlan(aggregate: aggregate, head: page, predictions: groups?[id.recordName] ?? [:])
        }
    }

    // Cache eviction, corruption and unavailable storage all fall back to ordinary prefetch.
    func load(week: Int64) -> Snapshot? {
        guard let data = try? Data(contentsOf: file) else {
            return nil
        }
        guard let saved = try? JSONDecoder().decode(Snapshot.self, from: data) else {
            return nil
        }
        return saved.week == week ? saved : nil
    }

    func update(pages: [CKRecord.ID: IndexPage], week: Int64, previous: Snapshot?, merging: Bool = false) {
        var widths = previous?.widths ?? [:]
        var groups = previous?.groups ?? [:]
        let key = String(week)

        for (id, page) in pages {
            let name = id.recordName
            if !merging {
                widths[name] = nil
                groups[name] = nil
            }
            if let count = page.shards[key] {
                widths[name] = max(widths[name] ?? 1, count)
            }

            // Keep raw group names out of the on-disk cache.
            for (group, count) in page.shards where group.hasPrefix(key + "|") {
                let digest = contentDigest(components: [group])
                let known = groups[name]?[digest] ?? 1
                groups[name, default: [:]][digest] = max(known, count)
            }
        }

        let next = Snapshot(week: week, widths: widths, groups: groups.isEmpty ? nil : groups)
        guard next != previous, previous != nil || !widths.isEmpty || !groups.isEmpty else {
            return
        }

        try? JSONEncoder().encode(next).write(to: file, options: .atomic)
    }

    func remember(_ raised: [VectorIndex: IndexPage]) {
        let week = Date().weekStart.millisecondsSince1970
        let pages = Dictionary(uniqueKeysWithValues: raised.map { ($0.key.recordID, $0.value) })
        update(pages: pages, week: week, previous: load(week: week), merging: true)
    }
}
