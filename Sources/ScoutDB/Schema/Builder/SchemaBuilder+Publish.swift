//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import Foundation

extension SchemaBuilder {
    /// Publishes version 1 of the entity, over the vectors it builds itself.
    ///
    /// Every groupable field — a scalar string, reference, int or double in a
    /// slot — gets an aggregate counting its values. So `count` and `totals(metric:group:)`
    /// are answered from a vector without anyone declaring anything;
    /// ``sum(_:by:at:shards:)`` and its siblings remain for the shapes nobody can
    /// guess, like a metric over a field — and they join the count rather than
    /// standing in for it, since a cell holds one number.
    ///
    /// A vector covers one group over one week, holding a cell per hour of it.
    /// Nothing filters them server-side: a vector is reached by the digest of
    /// its key, and an index record per aggregate — with one per week under it
    /// — names the weeks and groups that exist, so a fold over every group
    /// knows what to reach for.
    ///
    /// The vectors cost the writes they save the reads: an entity carrying them
    /// reads its records before it rewrites them and rewrites its cells after,
    /// and a group or week seen for the first time costs a read and a write of
    /// the index besides. `update()` inherits whatever this published — it
    /// never builds vectors of its own, so a field added later needs its
    /// aggregate declared.
    ///
    /// ```swift
    /// try await store.schema("purchase")
    ///     .field("product_id", .string, .required)
    ///     .field("amount", .double)
    ///     .field("date", .timestamp)
    ///     .create()
    /// ```
    ///
    public func create() async throws {
        try await registry.publish(definition: initialDefinition())
    }

    private func initialDefinition() throws -> EntityDefinition {
        var allocator = SlotAllocator(fields: [])

        let fields = try declarations.map {
            FieldDefinition(declaration: $0, storage: try allocator.storage(declaration: $0), since: nil)
        }

        var taken = Set(aggregates.map(\.name))
        var vectors = aggregates

        for field in fields {
            guard !field.storage.isPayload, field.isGroupable else {
                continue
            }
            guard taken.insert("by_\(field.name)").inserted else {
                continue
            }
            vectors.append(AggregateDefinition(group: field.name))
        }

        return EntityDefinition(entity: entity, version: 1, fields: fields, aggregates: vectors)
    }

    /// Creates the entity or adds fields and aggregates whose names have not been published.
    ///
    /// Existing rules and retired fields are preserved. Use `update()` for a migration.
    public func reconcile() async throws {
        try await registry.reconcile(entity: entity) { previous in
            guard let previous else {
                return try initialDefinition()
            }

            return try additions(to: previous)
        }
    }

    private func additions(to previous: EntityDefinition) throws -> EntityDefinition? {
        let fieldNames = Set(previous.fields.map(\.name))
        let aggregateNames = Set(previous.aggregates.map(\.name))
        let newFields = declarations.filter { !fieldNames.contains($0.name) }
        let newAggregates = aggregates.filter { !aggregateNames.contains($0.name) }

        guard !newFields.isEmpty || !newAggregates.isEmpty else {
            return nil
        }

        let version = previous.version + 1
        var allocator = SlotAllocator(fields: previous.fields)
        let added = try newFields.map { declaration in
            let storage = try allocator.storage(declaration: declaration)
            let field = FieldDefinition(declaration: declaration, storage: storage, since: version)
            guard field.required != true || field.defaultValue != nil else {
                throw SchemaError.missingField(field.name)
            }
            return field
        }

        let start = Date().nextHourStart
        return EntityDefinition(
            entity: entity,
            version: version,
            fields: previous.fields + added,
            aggregates: previous.aggregates + newAggregates.map { $0.with(since: start) }
        )
    }

    /// Publishes the next version, diffed against the current one, and names
    /// the fields it added that nothing counts by.
    ///
    /// A field keeps its slot while its name and type hold; retyping moves it
    /// to a fresh slot and closes the old one at this version; omitting it
    /// closes it outright. A closed field declared again under its name and
    /// type reopens its last slot instead of drawing a fresh one, so versions
    /// that drop and restore a field in turn don't drain the pool. Records
    /// written under earlier versions stay readable through their own, so
    /// nothing is rewritten here. Aggregates join rather
    /// than replace — one lapses only with the field it is kept over.
    ///
    /// A kept field may widen its `min` and `max` or drop them, never narrow
    /// them: nothing rewrites the records already outside the narrower range,
    /// and ``QueryBuilder/count()`` reads the bounds as the field's whole
    /// domain. Narrowing one throws instead of publishing.
    ///
    /// A version builds no vector of its own: the entity already holds records,
    /// and a fresh cell counts only what lands after it. An aggregate that
    /// joins here, dated `at` a field, notes the first whole hour it sees, and
    /// a read over earlier hours counts them from the records instead. The
    /// returned names are
    /// that missing coverage — declare `count(by:)` for them on a further
    /// version to have it kept from there on, mark them `.ungrouped` to say they
    /// are meant to go uncounted, or leave them to be answered by reading
    /// records.
    ///
    /// ```swift
    /// let uncounted = try await store.schema("purchase")
    ///     .field("product_id", .string, .required)
    ///     .field("status", .string)
    ///     .field("date", .timestamp)
    ///     .update()
    /// // ["status"]
    /// ```
    ///
    @discardableResult public func update() async throws -> [String] {
        let previous = try await registry.definition(entity: entity)
        let version = previous.version + 1

        var allocator = SlotAllocator(fields: previous.fields)
        var fields: [FieldDefinition] = []
        var carried: Set<String> = []

        for declaration in declarations {
            let active = previous.activeFields.first { $0.name == declaration.name }

            if let active, active.type == declaration.type, active.storage.isPayload != declaration.wantsSlot {
                var kept = FieldDefinition(declaration: declaration, storage: active.storage, since: active.since)

                guard kept.coversBounds(other: active) else {
                    throw SchemaError.invalidDefinition(.narrowedBounds(field: declaration.name))
                }

                kept.until = active.until
                fields.append(kept)
                carried.insert(declaration.name)
            } else if let closed = previous.lastClosed(declaration: declaration) {
                let reopened = FieldDefinition(declaration: declaration, storage: closed.storage, since: version)

                guard reopened.coversBounds(other: closed) else {
                    throw SchemaError.invalidDefinition(.narrowedBounds(field: declaration.name))
                }

                fields.append(reopened)
            } else {
                let storage = try allocator.storage(declaration: declaration)
                fields.append(FieldDefinition(declaration: declaration, storage: storage, since: version))
            }
        }

        for field in previous.fields {
            let redeclared = carried.contains(field.name) && field.isActive(version: previous.version)
            if redeclared {
                continue
            }

            var closed = field
            if field.isActive(version: previous.version), field.until == nil {
                closed.until = version
            }
            fields.append(closed)
        }

        let active = Set(fields.filter { $0.isActive(version: version) }.map(\.name))

        let inherited = previous.aggregates
        let byName = Dictionary(aggregates.map { ($0.name, $0) }, uniquingKeysWith: { _, last in last })

        var merged = inherited.map { aggregate in
            byName[aggregate.name]?.with(since: aggregate.since) ?? aggregate
        }

        let start = Date().nextHourStart
        let inheritedNames = Set(inherited.map(\.name))
        let joined = aggregates.filter { !inheritedNames.contains($0.name) }
        merged += joined.map { $0.with(since: start) }

        let carriedViews = merged.filter { aggregate in
            [aggregate.groupBy, aggregate.measure?.field, aggregate.measure?.histogram?.field]
                .compactMap(\.self)
                .allSatisfy(active.contains)
        }

        try await registry.publish(
            definition: EntityDefinition(
                entity: entity,
                version: version,
                fields: fields,
                aggregates: carriedViews
            )
        )

        let counted = Set(carriedViews.compactMap(\.groupBy))

        return fields.filter { field in
            guard field.since == version, !field.storage.isPayload else {
                return false
            }
            return field.isGroupable && !counted.contains(field.name)
        }
        .map(\.name)
    }
}

extension EntityDefinition {
    fileprivate func lastClosed(declaration: SchemaBuilder.Declaration) -> FieldDefinition? {
        fields
            .filter {
                $0.name == declaration.name
                    && $0.type == declaration.type
                    && $0.storage.isPayload != declaration.wantsSlot
                    && !$0.isActive(version: version)
            }
            .max { ($0.until ?? 0) < ($1.until ?? 0) }
    }
}

extension AggregateDefinition {
    fileprivate func with(since: Date?) -> AggregateDefinition {
        var aggregate = self
        aggregate.since = since
        return aggregate
    }
}

extension FieldDefinition {
    fileprivate init(declaration: SchemaBuilder.Declaration, storage: Storage, since: Int?) {
        self.init(name: declaration.name, type: declaration.type, storage: storage, since: since)
        for constraint in declaration.constraints {
            constraint.apply(field: &self)
        }
    }

    fileprivate func coversBounds(other: Self) -> Bool {
        (min ?? -.infinity) <= (other.min ?? -.infinity) && (max ?? .infinity) >= (other.max ?? .infinity)
    }
}
