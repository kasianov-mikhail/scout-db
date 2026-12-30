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
    private let groupWidths: [String: Int]
    private let predictions: [String: Int]

    init(aggregate: AggregateDefinition, head: IndexPage?, predictions: [String: Int] = [:]) {
        let widths = head?.shards ?? [:]
        var weeks: [Int64: Int] = [:]
        for (key, value) in widths {
            if let week = Int64(key) {
                weeks[week] = Swift.max(weeks[week] ?? value, value)
            }
        }

        self.aggregate = aggregate
        self.grown = weeks
        self.groupWidths = widths.count > weeks.count ? widths : [:]
        self.predictions = predictions
    }

    func count(week: Date) -> Int? {
        [grown[week.millisecondsSince1970], aggregate.shards].compactMap(\.self).max()
    }

    // Older writers can use any shard in the weekly range, even for a narrower group.
    func count(for key: VectorKey) -> Int? {
        let weekly = count(week: key.week)
        guard !groupWidths.isEmpty || !predictions.isEmpty else {
            return weekly
        }

        let name = key.shardKey
        let group = predictions.isEmpty ? groupWidths[name] : predictions[contentDigest(components: [name])]
        guard let group else {
            return weekly
        }
        return max(weekly ?? 1, group)
    }

    func shards(for key: VectorKey) -> Range<Int> {
        0..<max(1, count(for: key) ?? 1)
    }
}

extension VectorKey {
    var shardKey: String {
        "\(week.millisecondsSince1970)|\(group)"
    }
}
