# Metric

`effect.services.metric` implements the ordinary and prepared Metric family
from `crates/effect/src/metric.rs` and `metric/prepared.rs`. The application
selects `HasMetricRecorder.Recorder`; `record_metric[R,on_memory]` returns a
cold, reusable `Effect[NoneType,R.Recorder.Error,R]`. Delivery occurs through
the running environment's `metric_recorder()`. The existing
`prepared[factory]()` DSL composes the same Effect constructor.

`MetricName(String, controls)` and `MetricLabels(Dict[String,String], controls)`
validate Unicode-blank names and label keys, then move the supplied text into
admitted shared ownership. Empty `MetricLabels()` needs no admission. Checked
`try_clone()` retains the existing text instead of copying it. `as_str()` and
the read-only `as_map()` borrow that ownership; map `items()` follow lexical
key order, and `get()`/indexing borrow label values. Descriptors, names and
label sets compare by content in Rust's descriptor/label order.

`MetricDescriptor(name, kind, domain)` exposes its three fields; the
`queue_depth`, `retry_attempts` and `commit_latency` constructors select the
corresponding kind/domain. `MetricSample(descriptor, labels, value)` owns its
descriptor and labels and validates the value. `MetricValue.counter` takes a
`UInt64`; integer gauges use stock `Int128`, floating gauges use `Float64`,
and latency observations use the existing exact `Duration`.

Aggregates use stock `UInt128` counter totals, replace gauge values, and
retain latency count/total/minimum/maximum. Kind mismatches, nonfinite gauges
and arithmetic overflow return the matching `MetricError`. A refused update
preserves every aggregate field. The six errors retain Rust's names and
display as `EmptyName`, `EmptyLabel`, `WrongKind`, `NonFiniteGauge`,
`CapacityReached` or `Overflow`.

`MemoryMetricRecorder(capacity, controls, values)` admits shared recorder
state and grows its table using the application's existing R-backed
`PreparedValues`. `MetricCapacity.bounded(n)` requires a positive bound;
`unbounded()` imposes no cardinality policy cap while retaining the actual
physical R budget. Existing series remain updatable at the bound. Physical
recording refusal maps to its `MetricError.CapacityReached` channel.
`try_clone()` shares the state. `series_count()` reads distinct cardinality.
`snapshot(memory)` returns owning `PreparedValues[MetricSeries]` in descriptor
and label order. Each ordinary `MetricSeries` has real `descriptor`, `labels`
and `aggregate` fields. Snapshots copy aggregate values and checked-retain
the original text owners, so later recording or recorder retirement cannot
change their observations. Snapshot admission and owner-retention failures
remain typed `MemoryError`.

`PreparedMetricRecorder[series,labels].prepare(...)` takes explicit state,
identity-slot, draft-slot, byte-backing, control and snapshot regions, plus
`PreparedMetricCapacity`. Runtime bounds may use fewer than the compile-time
series/label slots. Series, drafts and snapshots are positive; label count
and byte capacity may be zero. `capacity.storage_bytes[series,labels]()`
checks the matching component layouts and their combined demand; a containing
`MemoryPlan` and different region geometry remain separately accounted.

`reserve_series(name, kind, domain)` admits a draft before formatting. Names
and `draft.push_label(key,value)` accept `Writable` values, including t-strings,
or synchronous callbacks taking `mut PreparedText` and raising
`MetricFormatError`. Label insertion is canonical, rejects duplicate/blank
keys, and rolls back text and labels on refusal. Sticky physical refusal takes
precedence over an additional formatter error. No truncated identity is
published. `record_prepared(draft,value)` checks recorder ownership before
recording; foreign drafts return `UnsupportedRunContract`. `record(sample)`
uses the sample directly and does not require a free formatting draft.

Prepared snapshots admit a complete page before observation and retain
immutable identity owners. `snapshot.series()` returns its borrowed series
view, with `count()`/`get(index)`; each series exposes `name()`, `kind()`,
`domain()`, ordered `labels()` and its copied `aggregate`. Individual label
name/value accessors are also available. Snapshots survive recorder retirement.
Formatting occurs outside the recorder lock; synchronized table operations
use stock Mojo synchronization, with the shared state visibly retained through
unlock on every exit. No formatter, exporter, sampling policy or allocator is
silently installed.

Build and run the focused packaged consumer:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml package
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I dist/mojo mpkgs/effect/tests/metric/runtime.mojo
```
