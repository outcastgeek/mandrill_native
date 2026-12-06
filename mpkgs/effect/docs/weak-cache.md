# WeakCache

`WeakCache[K, A, E]` shares scoped producer work by application key-owner identity
and partition, while retaining settled associations weakly. The contract follows
[current Rust `weak_cache.rs`](../../../crates/effect/src/weak_cache.rs), including
its deliberately weak consumer-retention behavior.

The cache keeps weak key and weak entry references. A consumer's
`WeakCacheValue[K, A, E]` retains the entry and its shared payload. Dropping the
last consumer may cause a miss even while the application key remains alive.
A value referencing its own key cannot keep a settled association alive through
the cache. This is weaker retention than a tracing-GC ephemeron.

## Partition and key identity

`CachePartition.default()` selects the unnamed default arm without allocating.
`CachePartition.named(name, memory)` copies exact UTF-8 from a Mojo `String`
into immutable caller-selected memory and can raise `MemoryError`. Empty,
whitespace-only and embedded-NUL names are accepted without trimming or
normalization. `Default` differs from `Named("")`. Independently admitted names
with identical string content compare equal; named identity is not the physical
allocation address of the name.

`try_clone()` retains the same immutable name owner, and `equals`/`==` compare
partition identity. `is_default()` selects the arm; `name()` returns an optional
borrowed `StringSpan` tied to the partition owner, with absence only for Default.
The name borrow must not outlive that owner. This adapts Rust's `Arc<str>` to
explicit R-selected memory without retaining a borrowed caller string.

Key identity is the identity of the shared key owner, not `K` value equality.
Two independent shared allocations holding equal application values remain
different weak-cache keys. Partition names distinguish associations of the same
key owner. `invalidate(key, construction)` fences the key across partitions;
it does not invalidate every key sharing an equal payload.
Mojo uses `SharedValue[K]` for that owner and a generation-aware weak handle for
index membership. Reusing a retired physical slot does not create the same key.

## Construction, lookup and consumers

Construction is lazy and uses the existing scoped Cache engine, clock and native
task provider. `Services` supplies `HasMemory & HasClock & HasMAXTaskProvider`;
construction-run `R` supplies `HasMemory & HasScope` with
`R.E == SharedValue[E]`. The constructor's explicit `make_services` callback
retains the selected services. No application loader is fixed at construction:
each lookup supplies its own cold loader factory and caller environment.

| Constructor | Selected admission |
| --- | --- |
| `make[Services, R, make_services](construction)` | Ordinary selected coordination memory |
| `make_with_prepared_storage[Services, R, make_services, Mapper](storage, on_error, construction)` | Fixed weak associations and prepared no-retention Cache storage, with typed memory mapping |
| `make_with_prepared_refusals[Services, R, make_services](storage, refusals, construction)` | Fixed storage and retained shared refusal authority |

The typed constructor error is `SharedValue[E]`. Structured interruption,
refusal, provider failure, defects and compound cleanup remain in `FailureReason`
before an application's failure policy interprets the outcome. A constructor's
selected mapper does not imply interception of every outer generic Effect
recipe, output or frame allocation; those boundaries retain their execution
kernel capacity policy.

`get` selects Default. `get_partition` takes an owned `CachePartition`, the
application's shared key owner and the loader factory. A live matching consumer
or pending producer can supply the existing entry without invoking the new
factory. A missing association admits a claim and dispatches the selected
factory through the existing cache/native environment. Loader failures stay in
shared typed E; equivalent observers do not copy application A or E.
Both return `Effect[WeakCacheValue[K, A, E], SharedValue[E], R]`.
Their compile-time parameters are `[R, Load, retain]`, with
`Load: def() -> Effect[A, E, R]` and
`retain: def(R) thin raises MemoryError -> R`. That explicit callback retains
the accepted requester's whole environment for deferred business work. The
factory is invoked for accepted new work; selecting a live association does
not call the replacement factory. Both operations take mutable construction
memory after their owned arguments.

`WeakCacheValue.try_clone()` retains both entry and shared payload before
exposing another consumer. `with_value(inspect)` borrows `A` only during the
callback. A naked payload alias and a weak-cache consumer have different
retention authority: consumer ownership is what keeps the settled association
available. Scope and producer ownership remain with the existing Cache engine.

`invalidate` fences selected generations before joining producer cleanup, so
late completion cannot overwrite a later association. Existing escaped consumer
payloads remain readable after membership invalidation. `shutdown` closes weak
index admission and joins canonical cache closure, returning `PoolEndStatus`.
Drive the containing scope through its suspending close path before releasing
native service ownership.

## Prepared inventories

`PreparedWeakCacheCapacity` selects independent `associations`, `active`,
`lookups`, `diagnostics` and `observers` counts. Associations include unpublished
claims. Active producers, suspended observations and retained cleanup diagnostics
consume their own inventories. Default derived Cache capacities are:

| Inventory | Derived count |
| --- | --- |
| Entries and values | `associations + active` |
| Keys | `associations + active + lookups` |
| Cleanup outcomes | `active + lookups + diagnostics` |
| Maintenance outcomes | `lookups` |
| Retained cleanup suffix | `diagnostics` |
| Expected error cells | `cleanup_outcomes * (diagnostics + 2)` |

Associations may be zero; active, lookup, diagnostic and observer counts must
be positive. Sizing uses checked arithmetic. Physical refusal can occur while an escaped
consumer or result still owns backing even after membership is removed.
`PreparedWeakCacheStorage.storage_bytes`/`prepare` use those defaults;
`storage_bytes_with_cache`/`prepare_with_cache` accept independently selected
Cache payload and cleanup counts. The underlying Cache must select
`CacheCapacity.no_retention()`; strong retention is rejected. A separate fixed
retirement table holds selected association entries through committed
invalidation, and weak index admission is not changed before the core retirement
transaction commits.

Preparation includes the concrete selected native loader demand in Mojo, where
the adapter layout is a compile-time type. Application pointees, arbitrary
loader computation and native provider internals retain their existing memory
authority; the weak association count does not budget the entire program.
Obtain it from
`effect.cache.weak.construction.loader_demand_for[K, A, E, Services]()`.
Pass the returned demand to `.storage_bytes(capacity, demand)` and
`.prepare(plan, capacity, demand)` before sealing the plan. The explicit-cache
variants take `association_count, cache_capacity, demand` after their plan
argument for preparation, or without a plan for sizing.
Selected services and prepared native controls must satisfy the underlying
MAX adapter's allocation-root compatibility contract; sibling regions of the
same application `MemoryPlan` satisfy that existing check.

## Source and verification

The [native workflow source](../examples/weak_cache_workflow.mojo) uses
caller-selected R services, explicit shared key owners, exact named partitions,
ordinary and prepared construction, lookup and invalidation.

| Current Rust responsibility | Mojo source |
| --- | --- |
| Default/Named exact string identity | [partition.mojo](../effect/cache/weak/partition.mojo) |
| Weak key generations, cold loader authority and consumer ownership | [values.mojo](../effect/cache/weak/values.mojo) |
| Association claims, weak entry selection and generation publication | [associations.mojo](../effect/cache/weak/associations.mojo) |
| Derived capacities, fixed associations and retirement backing | [storage.mojo](../effect/cache/weak/storage.mojo) |
| Ordinary/prepared/refusal constructors, selected services and native demand | [construction.mojo](../effect/cache/weak/construction.mojo) |
| Lookup factory deferral, requester R retention and publication | [runtime.mojo](../effect/cache/weak/runtime.mojo) |
| Key-wide invalidation, committed retirement and shutdown | [lifecycle.mojo](../effect/cache/weak/lifecycle.mojo) |

Compile-only checking is required. Tests, examples, harnesses and produced
binaries must not execute while the whole-plan execution gate remains closed.
Three compile-only consumers succeeded with the package compiler and source
import roots: a concrete CachePartition consumer; an import-only workflow
consumer; and a concrete workflow consumer checking all three constructor
families, native loader-demand and prepared-storage sizing/preparation,
Default/Named lookup, key-wide invalidation, shutdown, key-owner construction,
cache cloning, and consumer cloning/inspection. The concrete specialization uses
`Int` keys, values and application errors with the example's `Services`,
`Application` and separate `LookupEnvironment` types. It does not cover all
generic payload types or runtime behavior.

Commands used `pixi run --manifest-path mpkgs/effect/pixi.toml mojo build`
with `-I mpkgs/effect`, adding `-I mpkgs/effect/examples` for workflow consumers.
No consumer binary was executed. The task's exact temporary consumers and
outputs were removed after recording their successful compile results.
