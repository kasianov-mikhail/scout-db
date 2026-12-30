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

        func page(_ id: CKRecord.ID) -> IndexPage? {
            guard let count = widths[id.recordName], count > 1 else {
                return nil
            }
            return IndexPage(weeks: [], groups: [], shards: [String(week): count])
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

    func update(pages: [CKRecord.ID: IndexPage], week: Int64, previous: Snapshot?) {
        var widths = previous?.widths ?? [:]
        for (id, page) in pages {
            widths[id.recordName] = page.shards[String(week)]
        }

        let next = Snapshot(week: week, widths: widths)
        guard next != previous, previous != nil || !widths.isEmpty else {
            return
        }

        try? JSONEncoder().encode(next).write(to: file, options: .atomic)
    }

    func remember(_ raised: [VectorIndex: IndexPage]) {
        let week = Date().weekStart.millisecondsSince1970
        let previous = load(week: week)
        var pages: [CKRecord.ID: IndexPage] = [:]

        for (index, page) in raised {
            let known = previous?.widths[index.recordID.recordName] ?? 1
            guard let count = page.shards[String(week)], count > known else {
                continue
            }
            pages[index.recordID] = page
        }
        if !pages.isEmpty {
            update(pages: pages, week: week, previous: previous)
        }
    }
}
