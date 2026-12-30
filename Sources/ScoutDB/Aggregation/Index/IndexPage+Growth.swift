//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import Foundation

private let pageByteLimit = 750_000

extension IndexPage {
    func adding(_ additions: Self, at index: VectorIndex, creating: Bool, contended: Bool) throws -> (data: Data?, children: [VectorIndex: IndexPage]) {
        let encoder = JSONEncoder()

        if !sealed {
            let merged = merging(other: additions)
            guard creating || merged != self else {
                return (nil, [:])
            }

            let data = try encoder.encode(merged)
            if index.week == nil || (!contended && data.count <= pageByteLimit) {
                return (data, [:])
            }
        }

        let missing = Set(additions.groups).subtracting(groups)
        guard !missing.isEmpty else {
            return (nil, [:])
        }

        if missing.count == 1, let group = missing.first {
            let single = IndexPage(weeks: [], groups: [group])
            guard try encoder.encode(single).count <= pageByteLimit else {
                throw VectorIndexError.oversizedGroup
            }
        }

        // Make the children discoverable before writing them. A retry can resume at any sealed page.
        let closed = IndexPage(weeks: weeks, groups: groups, shards: shards, sealed: true)
        let data = sealed ? nil : try encoder.encode(closed)

        return (data, try index.descendants(for: missing))
    }

    private func merging(other: Self) -> Self {
        Self(
            weeks: Set(weeks).union(other.weeks).sorted(),
            groups: Set(groups).union(other.groups).sorted(),
            shards: shards.merging(other.shards, uniquingKeysWith: Swift.max)
        )
    }
}
