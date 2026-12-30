//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import Foundation

private let pageByteLimit = 750_000

extension IndexPage {
    func adding(_ additions: Self, at index: VectorIndex, creating: Bool, contended: Bool) throws -> (page: Self, data: Data?, children: [VectorIndex: IndexPage]) {
        let encoder = JSONEncoder()

        if !sealed {
            let merged = merging(other: additions)
            guard creating || merged != self else {
                return (self, nil, [:])
            }

            let data = try encoder.encode(merged)
            // Heads cannot split. Decline optional group growth before it crowds out future weeks.
            if index.week == nil && data.count > pageByteLimit && additions.weeks.isEmpty {
                if additions.shards.keys.contains(where: { $0.contains("|") }) {
                    return (self, nil, [:])
                }
            }
            if index.week == nil || (!contended && data.count <= pageByteLimit) {
                return (merged, data, [:])
            }
        }

        let missing = Set(additions.groups).subtracting(groups)
        guard !missing.isEmpty else {
            return (self, nil, [:])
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

        return (closed, data, try index.descendants(for: missing))
    }

    private func merging(other: Self) -> Self {
        Self(
            weeks: Set(weeks).union(other.weeks).sorted(),
            groups: Set(groups).union(other.groups).sorted(),
            shards: shards.merging(other.shards, uniquingKeysWith: Swift.max)
        )
    }
}
