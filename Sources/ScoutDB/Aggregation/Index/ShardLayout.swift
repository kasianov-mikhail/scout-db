//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import Foundation

private let growthThreshold = 3

struct ShardLayout {
    let plans: [String: ShardPlan]

    init(_ plans: [ShardPlan]) {
        self.plans = Dictionary(uniqueKeysWithValues: plans.map { ($0.aggregate.name, $0) })
    }

    func raised(lost: [VectorSlot: Int]) -> [VectorIndex: IndexPage] {
        var raised: [VectorIndex: [String: Int]] = [:]

        for (slot, count) in lost where count >= growthThreshold {
            let index = slot.headIndex
            let plan = plans[slot.aggregate]
            let vector = VectorKey(group: slot.group, week: slot.week)
            let grouped = plan?.aggregate.groupBy != nil || plan?.aggregate.measure?.histogram != nil
            let key = grouped ? vector.shardKey : String(slot.week.millisecondsSince1970)

            // Several shards of the same group can lose races in one batch.
            let standing = max(1, plan?.count(for: vector) ?? 1)
            guard standing <= Int.max / 2 else {
                continue
            }
            raised[index, default: [:]][key] = standing * 2
        }

        return raised.mapValues { IndexPage(weeks: [], groups: [], shards: $0) }
    }
}
