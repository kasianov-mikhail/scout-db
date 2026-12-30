//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import CryptoKit
import Foundation

struct VectorIndex: Hashable {
    static let namespace = "__index"

    let entity: String
    let aggregate: String
    let week: Date?
    let part: Int
    var path = ""

    var recordID: CKRecord.ID {
        var components = [entity, aggregate]
        if let week {
            components.append(String(week.millisecondsSince1970))
        }
        if part > 0 {
            components.append("part-\(part)")
        }
        if !path.isEmpty {
            components.append("branch-\(path)")
        }
        return CKRecord.ID(recordName: "index-" + contentDigest(components: components))
    }
}

extension VectorIndex {
    init(entity: String, aggregate: String) {
        self.init(entity: entity, aggregate: aggregate, week: nil, part: 0)
    }
}

extension VectorIndex {
    var children: [VectorIndex] {
        [child(bit: 0), child(bit: 1)]
    }

    private func child(bit: Int) -> VectorIndex {
        VectorIndex(entity: entity, aggregate: aggregate, week: week, part: part, path: path + String(bit))
    }

    func descendants(for groups: Set<String>) throws -> [VectorIndex: IndexPage] {
        let depth = path.count
        guard depth < SHA256.Digest.byteCount * 8 else {
            throw VectorIndexError.exhausted
        }

        // Use independent bits even when the initial part already used the low bits of the group hash.
        let buckets = Dictionary(grouping: groups) { group in
            let digest = SHA256.hash(data: Data(group.utf8))
            let byte = digest.withUnsafeBytes { $0[depth / 8] }
            return child(bit: Int(byte >> (depth % 8)) & 1)
        }
        return buckets.mapValues { IndexPage(weeks: [], groups: $0) }
    }
}
