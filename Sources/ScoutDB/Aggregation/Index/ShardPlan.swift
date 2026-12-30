//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import Foundation

struct ShardPlan: Equatable {
    let aggregate: AggregateDefinition
    private let grown: [Int64: Int]
    private var groupWidths: [String: Int] = [:]

    init(aggregate: AggregateDefinition, head: IndexPage?) {
        var weeks: [Int64: Int] = [:]
        for (key, value) in head?.shards ?? [:] {
            if let week = Int64(key) {
                weeks[week] = Swift.max(weeks[week] ?? value, value)
            } else if key.contains("|") {
                groupWidths[key] = value
            }
        }

        self.aggregate = aggregate
        self.grown = weeks
    }

    func count(week: Date) -> Int? {
        [grown[week.millisecondsSince1970], aggregate.shards].compactMap(\.self).max()
    }

    // Older writers can use any shard in the weekly range, even for a narrower group.
    func shards(for key: VectorKey) -> Range<Int> {
        let weekly = count(week: key.week) ?? 1
        guard !groupWidths.isEmpty else {
            return 0..<max(weekly, 1)
        }
        let width = groupWidths["\(key.week.millisecondsSince1970)|\(key.group)"] ?? 1
        return 0..<max(1, weekly, width)
    }
}
