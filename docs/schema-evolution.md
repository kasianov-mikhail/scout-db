# Schema evolution

Each `update()` publishes a new version. Existing records stay readable with their original field names and types.

## Publishing a new version

`update()` takes the full declaration of the new version and compares it with the current one.

```swift
let uncounted = try await store.schema("purchase")
    .field("product_id", .string, .required)
    .field("amount", .double)
    .field("date", .timestamp)
    .field("status", .string)
    .update()
// uncounted == ["status"]
```

What happens to each field:

| Change | Result |
|-|-|
| Same name, type and `.payload` setting | Filters and sorts still include older records. |
| Change the type or add or remove `.payload` | Filters and sorts on the new definition exclude values written under the old one. |
| Remove a field | Older records still return its value. |
| Add a field | Older records have no value for it. |

A kept field may widen its `.min` and `.max` or drop them. Narrowing them throws, because records
outside the narrower range already exist.

### Renaming a field

There is no rename operation. Leave the old name out and declare the new one. Records written under
older versions decode the field under the name it had in their version.

### What `update()` returns

`update()` returns the names of new fields without a count aggregate. It does not add counts automatically.
For each returned field, choose one of these options.

- Declare `count(by:)` in a later version.
- Mark it `.ungrouped` to exclude it from automatic counts.
- Read the records yourself when you need a count.

Aggregates declared in an update join the existing ones. An aggregate with the same shape as an
existing one replaces it. An aggregate lapses only when a field it uses is closed.

## Field limits across versions

Removing a field does not free capacity. Changing its type or toggling `.payload` can count
toward another [field limit](schema.md#field-limits-and-payload-fields). Restoring a field
with its original name, type and `.payload` setting does not count twice.

## Migrations

A `Migration` wraps one schema change. Keep every migration you ever wrote in one ordered list, and
run the whole list at launch or from a setup tool:

```swift
struct CreatePurchase: Migration {
    func prepare(on store: EntityStore) async throws {
        try await store.schema("purchase")
            .field("product_id", .string, .required)
            .field("amount", .double)
            .field("date", .timestamp)
            .create()
    }
}

struct AddPurchaseStatus: Migration {
    func prepare(on store: EntityStore) async throws {
        try await store.schema("purchase")
            .field("product_id", .string, .required)
            .field("amount", .double)
            .field("date", .timestamp)
            .field("status", .string, .defaultValue("placed"))
            .update()
    }
}

try await store.migrate([CreatePurchase(), AddPurchaseStatus()])
```

Rules of `migrate(_:)`:

- It runs the migrations in order and awaits each one before it starts the next.
- There is no transaction. A migration that throws stops the run, and the migrations before it stay
  applied. Fix the failing migration and run the same list again.
- `create()` republishes version 1 over itself, so running it again is safe.
- `update()` always publishes the next version. Running the same list twice adds a version of the
  same shape. This does not change how records read, but it is not a no-op.

### Reverting

`revert(on:)` is optional; the default does nothing. Implement it only for what a store can give
back, such as records a migration seeded.

```swift
try await store.revert([CreatePurchase(), AddPurchaseStatus()])
```

`revert(_:)` runs the migrations newest first and stops at the first error. It does not roll back
the schema: published versions stay published. To undo a schema mistake, publish a further version
that declares the shape you want.
