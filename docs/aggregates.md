# Aggregates

Use aggregates to read counts, totals, hourly series and percentiles.

## Groups and hours

Group results by a field such as `product_id` to get a separate result for each product.
Omit the grouping field for a single result across all records. Series report results by hour.

A count and a sum over the same grouping are two aggregates.

## Automatic counts

`create()` adds a count for each `.string`, `.reference`, `.int` or `.double` field unless you mark it
`.payload` or `.ungrouped`.

So after this declaration, `count()` filtered by `product_id` or `status` works with no extra code:

```swift
try await store.schema("purchase")
    .field("product_id", .string, .required)
    .field("status", .string)
    .field("order_id", .string, .ungrouped)
    .field("date", .timestamp)
    .create()
```

Mark a field `.ungrouped` when it has many distinct values that nobody counts by, such as an id or
free text. Each groupable field adds work to every write.

`update()` never adds automatic counts. See
[Schema evolution](schema-evolution.md#what-update-returns).

## Declaring aggregates

Declare everything else on the schema builder:

```swift
try await store.schema("purchase")
    .field("product_id", .string, .required)
    .field("amount", .double, .required)
    .field("date", .timestamp)
    .sum("amount", by: "product_id", at: "date")
    .min("amount", by: "product_id")
    .max("amount", by: "product_id")
    .create()
```

| Builder method | Keeps |
|-|-|
| `count(by:at:shards:parts:)` | The number of records per group. Use it for `.ungrouped` fields, for sharding, or for a count with no grouping. |
| `sum(_:by:at:shards:parts:)` | The running total of a numeric field per group. |
| `min(_:by:at:)` | The smallest value per group. |
| `max(_:by:at:)` | The largest value per group. |
| `histogram(of:bounds:at:)` | Bucket counts of a numeric field, for percentiles. |

Parameters:

- **`by`** — the grouping field. Omit it for one group over all records.
- **`at`** — a `.timestamp` field that dates the record. Without it, a record lands in the hour of
  the write. Set `at` when you read [series](#series).
- **`shards`** — `2...64`. Use it only when many devices write the same group at the same time.
  After repeated write conflicts, ScoutDB can increase the shard count for just that group and week.
  Upgrade all readers to support group-specific shards before deploying writers with this feature.
  Older readers can silently omit contributions from additional shards.
- **`parts`** — `2...64`. Use it for thousands of distinct groups, such as device IDs.
  You can increase it later with `update()` without losing access to earlier results.

`min` and `max` are running extremes. Deleting or rewriting the record that set the extreme does not
lower it: the aggregate answers with what the group once reached.

## Reading single values

These methods read one number for the records that match the builder's filters.

```swift
let paid = try await store.query("purchase").filter("status", .equals, "paid").count()
let revenue = try await store.query("purchase").filter("product_id", .equals, "sku-42").sum("amount")
let cheapest = try await store.query("purchase").min("amount")
let peak = try await store.query("purchase").max("amount")
let basket = try await store.query("purchase").average("amount")
```

| Method | Needs | Empty result |
|-|-|-|
| `count()` | a count aggregate covering the filter | `0` |
| `sum(_:)` | a `sum` aggregate of the field | `0` |
| `min(_:)`, `max(_:)` | a `min` or `max` aggregate of the field | `nil` |
| `average(_:)` | a `sum` of the field and a count, over the same grouping | `nil` |

`sum`, `min`, `max` and `average` need an `.int` or `.double` field. `average` also needs the field to
be `.required` or to carry a `.defaultValue`. The count divides by every record of the group, so a
record without the field would pull the mean down.

### Which filters an aggregate can serve

If no declared aggregate covers the query, the error names the aggregate to declare. You can use

- no filter, or
- an equality or an `.in` on the aggregate's grouping field, including combinations with `||`.

  ```swift
  try await store.query("purchase")
      .filter("product_id" == "sku-42" || "product_id" == "sku-7")
      .count()
  ```

### Count

`count()` also serves a range filter on an `.int` field that a count aggregate groups by, when the
field has both `.min` and `.max`.

```swift
try await store.schema("rating")
    .field("stars", .int, .required, .min(1), .max(5))
    .create()

let positive = try await store.query("rating").filter("stars" >= 4).count()
```

`count()` stops at the builder's [`limit`](queries.md#limits).

## Totals per group

`totals(_:metric:group:)` returns one `AggregateTotal` per group across all hours.

```swift
let revenue = try await store.query("purchase")
    .totals("amount", metric: .sum, group: "product_id")
// [AggregateTotal(group: "sku-42", value: 481628.9), ...]

let orders = try await store.query("purchase")
    .totals(metric: .sum, group: "product_id")
// record counts per product
```

- Omit the field to read the count of records per group. The metric is then `.sum`.
- `metric` chooses which aggregate answers: `.sum`, `.min`, `.max` or `.average`. `.average` divides
  the `sum` aggregate by the count aggregate of the same grouping.
- Use `.equals` or `.in` on the grouping field. Repeated filters select the intersection of their
  keys. An empty list selects no groups. Other filters throw.
- `AggregateTotal` is `Comparable` by group, so `totals.sorted()` orders the rows by group.

## Series

`series(_:metric:group:range:)` returns one `SeriesPoint` per group and hour in a date range.

```swift
let now = Date.now
let lastWeek = now.addingTimeInterval(-7 * 24 * 3600)..<now

let hourly = try await store.query("purchase")
    .filter("product_id", .in, .strings(["sku-42", "sku-85"]))
    .series("amount", metric: .sum, group: "product_id", range: lastWeek)
```

- An hour is the finest resolution. Roll the points up into days or weeks on the client.
- The series is sparse. An hour without writes has no point, not a zero point.
- `SeriesPoint` has `group`, `date` (the start of the hour) and `value`. It is `Comparable` by date,
  then group.
- `metric`, `group` and the allowed filters work as in `totals`.

## Percentiles

Declare a histogram with the upper bounds of its buckets, then read percentiles from it:

```swift
try await store.schema("request")
    .field("latency", .double, .ungrouped)
    .histogram(of: "latency", bounds: [10, 25, 50, 100, 250, 500, 1_000])
    .create()

let p95 = try await store.query("request").percentile(0.95, of: "latency")
```

- Bounds are exclusive upper bounds, ascending and distinct, 1 to 63 of them. `n` bounds make `n + 1`
  buckets; the last bucket takes every value at or above the last bound.
- The answer is interpolated inside its bucket, so its precision follows the bounds you choose.
- A percentile that falls in the first or the last bucket returns that bucket's bound.
- `rank` is in `0...1`. The result is `nil` when no record carries the field.
- A histogram has no grouping, and `percentile` does not accept filters.
- Mark the field `.ungrouped` unless you also want a count per distinct value.

## What aggregates cost

Each aggregate adds work to every write. Declare only the aggregates you use and mark fields
`.ungrouped` if you do not need automatic counts.

Reading more groups costs more. If you only need a few groups, select them with `.equals` or `.in`.
