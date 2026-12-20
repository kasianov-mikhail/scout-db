//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import Foundation

struct AggregateMatch {
    let definition: EntityDefinition
    let branches: [[ClientFilter]]

    func aggregate(field: String?, metric: Metric, group: String?) throws -> AggregateDefinition {
        let grouping = definition.aggregates.filter { $0.groupBy == group }

        guard let aggregate = grouping.covering(field: field, metric: metric) else {
            throw SchemaError.unsupportedQuery(
                .noAggregate(
                    entity: definition.entity,
                    grouping: group,
                    folding: field
                )
            )
        }
        return aggregate
    }

    func groups(group: String?) throws -> [String]? {
        guard branches.count == 1 else {
            throw SchemaError.unsupportedQuery(.disjunctionUnsupported)
        }

        var narrowed: Set<String>?
        for filter in branches[0] {
            guard let group, filter.field == group, let keys = filter.groupKeys else {
                throw SchemaError.unsupportedQuery(.groupMembershipOnly(group: group))
            }
            narrowed = narrowed?.intersection(keys) ?? keys
        }

        return narrowed.map(Array.init)
    }
}
