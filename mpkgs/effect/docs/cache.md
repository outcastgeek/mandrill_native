# Cache

The main cache types and loader-demand helpers are exported from `effect`.
`PreparedCacheStorage[K, A, E]` and `PreparedCacheIndex[K, A, E]` use the
canonical cache entry and diagnostic types through that public facade.
The [Cache workflow source](../examples/cache_workflow.mojo) contains importable
installation, observed lookup, peek, replacement and prepared-key recipes.
It includes concrete `Application`, `Services` and `Business` capability types,
borrowed/shared/prepared-key loaders, and ordinary/prepared installation.
The containing application supplies their selected memory, scope, clock and
MAX provider, and drives returned effects through the native execution API.

All cache operations return `Effect[A, SharedValue[E], R]`. Their actual
settlement is `Outcome[A, FailureReason[SharedValue[E]]]` before an application
failure policy interprets it. Expected loader errors share `E`; interruption,
refusal, provider failure, defects and compound finalization remain structured.
The operations consume owned keys and replacement values. Creating a recipe
retains its capture in `construction`; executing it admits work from the selected
run capabilities. A recipe-construction refusal stays cold until observation.

The cache separates settled retention from active producer admission. Equivalent
keys share accepted work. A retained successful value can be reused without
dispatching another producer, while an active lookup joins its existing
producer. Observed lookups classify that acquisition as `Retained`, `Shared`
or `Loaded` when selection occurs.

Construction selects an owning scope, clock and MAX task provider through the
run environment. The current Mojo MAX adapter validates that selected service,
business and prepared loader controls share an allocation root; sibling regions
in one `MemoryPlan` satisfy that existing native adapter check. Construction and
loader recipes use explicit construction memory. Ordinary startup coordination
selects `R.memory()`; explicit-storage constructors select their supplied
construction controls before cloning them. This local selection is not a proof
that every allocation in the containing program uses its required R authority.

The construction run selects retained services through `make_services`.
Accepted producers derive their business environment through `make_business`.
Lookup callers observe that cache-owned work through their own run memory and
cancellation context. Dropping an observer does not shorten the lifetime of
accepted business work or its cleanup.

| Constructor family | Loader key |
| --- | --- |
| `make`, `make_with_options`, `make_borrowed_with_storage` | Borrowed `K` |
| `make_with_shared_key`, `make_with_storage`, `make_with_prepared_index` | Shared `EntryKey[K]` |
| Prepared constructors | Prepared `CacheKey[K]` |

All constructors are available as `Cache[K, A, E]` static methods. Their
compile-time parameters select `Services`, `BusinessR`, construction-run `R`,
the loader type, `make_services`, and `make_business`. Construction-run `R`
implements `HasMemory & HasScope`, with `R.E == SharedValue[E]`.
`Services` implements `HasMemory & HasClock & HasMAXTaskProvider`;
`BusinessR` implements `HasMemory`. Both projections can raise `MemoryError`.
Retained callbacks and payloads must satisfy the package's owned-capture audit;
Mojo does not express Rust's `Send + Sync` bounds with those Rust traits.

| Additional constructor argument | Purpose |
| --- | --- |
| `make_with_storage`, `make_borrowed_with_storage`: `EffectConstruction[SharedValue[E], R]` | Retain selected construction memory and its typed capacity-error policy for recipe, pending and startup admission |
| `make_with_prepared_index`: `PreparedCacheIndex[K, A, E]` | Select bounded membership and coordination inventories |
| `make_prepared`: `PreparedCacheStorage[K, A, E]` | Select index, payload, loader and observer inventories |
| `make_prepared_with_refusals`: storage and `PreparedCacheRefusals[E]` | Select physical refusal and active saturation callbacks separately |
| `make_prepared_independent`: storage and refusals | Admit independent work without retaining membership |
| `make_prepared_with_active_refusals`: configuration, TTL, active bound, storage and refusals | Supply an explicit active bound with the retained active-refusal factory |

The explicit-storage ordinary constructors also retain their raw
`PreparedMemory` overloads. The typed `EffectConstruction` overloads preserve
the caller's `MemoryError -> SharedValue[E]` policy; that callback must use
available shared-result authority when admission is exhausted. The workflow's
`install_selected_shared_cache` and `install_selected_borrowed_cache` accept
that caller-provided descriptor without inventing an allocating fallback.

`make_with_prepared_index` and `make_prepared`
accept a `CacheMemoryMapper[E]` or their typed `MemoryError -> E` callback
overload. Each selected mapper is retained
with the recipe. Explicit options override the legacy configuration TTL.

Shared and prepared callbacks receive their key handle by owned transfer and
may retain it across deferred business work. Borrowed callbacks inspect `K` for
the duration of their invocation.

`make` uses the configuration's fixed TTL and unbounded active admission.
`make_with_options` selects expiry and active admission explicitly. Prepared
construction validates its selected active and membership bounds against the
physical index before accepting loader work.

`try_get` inspects only fresh retained successes. An absent, expired, active or
failed entry produces no value and dispatches no loader. Expected failures are
retained only when the failure predicate accepts them. TTL starts at producer
settlement, using the environment clock. Fixed TTL and outcome-dependent TTL
select retention lifetime; expiry does not cancel producer execution.

Retention supports unbounded, positive bounded and no-retention policies.
Active admission separately limits independent producers; joining an equivalent
producer does not spend another active slot. Completed entries are eligible for
eviction, and retained hits update recency. External shared handles preserve
their values after the cache removes membership.

`CachePolicy[K, E].functions(capacity, equal, cache_failure)` stores stateless
borrowing callbacks. `captured[C, equal, cache_failure](capacity, capture,
controls)` stores an audited capture in the selected control memory. Cloning a
policy retains its capture; it does not copy application keys or errors.
`CacheConfig[K, E](policy, ttl)` supplies the legacy fixed lifetime.
`CacheOptions[A, E](ttl, admission)` selects explicit outcome expiry and active
admission separately.

`CacheTtl[A, E].fixed()` selects no expiry. A duration selects one fixed
lifetime. `outcome(callback)` and `captured[C, callback](capture, controls)`
receive the full borrowed settled `Outcome[A, FailureReason[E]]` and return
`Outcome[Optional[Duration], Defect]`; a callback defect stays a defect.
`CacheAdmission[E].bounded(maximum, capacity_error)` supplies the typed active
refusal factory. Its captured form stores that factory's audited state in
caller controls. Positive bounds use `UInt`; `unbounded()` selects no explicit
active limit.

Cache construction preserves raw refusal when producing a shared domain error
would itself require unavailable storage. `Effect.pending_reason_unclassified`
and `Effect.refused(error)` retain `FailureReason` directly through the existing
execution kernel. Existing constructors with a selected domain mapper continue
to map admission errors through that callback.

Prepared constructors accept typed `MemoryError -> E` mappers or retained
`CacheMemoryMapper[E]` authority. `CacheMemoryMapper[E].from_error(mapper,
controls)` owns that callback and preadmits its shared-result cell before
invoking it. The typed constructor overloads use this adapter automatically.
`PreparedCacheRefusals[E]` keeps physical
memory refusal separate from independent active-producer saturation. Captured
mappers retain their audited state in caller controls. If publishing a mapped
error itself refuses admission, the original checked publication error remains
a defect and the application mapper does not run.

`CacheCapture.new(cache)` retains the cache or records its original retention
refusal together with the original mapper. It invokes no application mapper
during capture. Releasing unrelated owners later does not change that deferred
refusal into a fresh cache-retention attempt.
If retaining the original mapper authority also fails, `CacheCapture.new`
raises `MemoryError` immediately; it does not invoke the mapper as a fallback.

Cache values use shared ownership so a lookup can return a move-only application
value without copying it. `SharedValue[T]` and `WeakValue[T]` retain the selected
physical memory owner. `try_clone()` creates another handle to the same value;
`same_value(other)` compares that identity.

`with_value(inspect)` borrows the value for a callback. Consuming
`try_into_owned()` returns `(Some(value), None)` for a unique strong owner, or
`(None, Some(original_handle))` when another strong owner remains. A weak handle
does not keep the payload alive. `upgrade()` returns no value after the last
strong owner retires, including after that physical slot is reused.

`PreparedSharedValuePool[T]` admits from caller-selected `PreparedMemory`.
`reserve()` obtains a physical value slot before application work;
`reservation.publish(value)` initializes that preheld slot. Pool exhaustion
returns `MemoryError.NoSlot`. Closing admission preserves published handles
until their last owner retires.

`SharedValue[T].layout()` describes the guarded cell. `prepared_storage_bytes()`
accounts for one such cell. `prepare_region(memory, value)` publishes in caller
memory, and `reserve_with_construction(storage)` uses `storage.memory()` to
admit a publishing reservation before the payload is produced. Inspection runs
under the value's gate; the callback borrow ends before the gate is released.

`PreparedCacheCapacity` separates these physical inventories:

| Field | Retained authority |
| --- | --- |
| `retention` | Settled membership limit |
| `active` | Concurrent independent loaders |
| `lookups` | Concurrent lookup snapshots |
| `diagnostics` | Pending or retained unobserved cleanup diagnostics |
| `observers` | Concurrent suspended observations |
| `keys` | Keys held by recipes, loader views and entries |
| `entries` | Records held by membership, work and observers |
| `values` | Successes, including escaped external handles |
| `errors` | Expected errors, including escaped external handles |
| `cleanup_outcomes` | Pending, published and observed compound outcomes |
| `maintenance_outcomes` | Maintenance outcomes and maintenance recipe keys |
| `cleanup_entries` | Retained secondary failures after the first |

Shutdown has a separate retirement outcome. Lookup keys and maintenance keys
have independent inventories. A `CacheKey` retains its physical key and the
identity of its preparing cache storage, so another storage cannot accept that
key as its own. Cloning it retains that same key cell.

`storage_bytes(capacity, demand)` reports the actual child partitions
prepared by `prepare(plan, capacity, demand)`. The compiler-derived loader demand
includes its concrete cell layout and cells per active load. The plan's own control
allocation is additional. Prepared outcome admission reserves a value, a
complete expected-error row and cleanup backing before publication. A partial
refusal returns every reservation already obtained. Bounded publication shares
the primary and retained cleanup errors; omitted expected suffix payloads do
not consume error cells. Ordinary outcome publication preserves its complete
cleanup report.

Obtain actual native loader demand from the matching construction helper:
`prepared_loader_demand_for[K, A, E, Services, BusinessR, Load, make_business]()`
for prepared key callbacks, `loader_demand_for` for shared key callbacks, or
`borrowed_loader_demand_for` for borrowed keys. These include the constructor's
actual key adapter and compute layout and control-cell demand without
constructing a driver or invoking the loader.

The preparation order is: select the concrete loader and business projection,
obtain its matching loader demand, call
`PreparedCacheStorage[K, A, E].storage_bytes(capacity, demand)` to budget the
plan, and call `.prepare(plan, capacity, demand)` before sealing that plan.
The demand argument is Mojo-specific because it includes the concrete selected
native adapter. Prepared retention must be bounded or `no_retention()`;
`PreparedCacheCapacity.validate()` rejects nonpositive physical inventories
and negative cleanup suffix capacity. `cleanup_entries` may be zero.
These are physical limits, so an escaped result can exhaust `values` even when
membership has space. These counts describe cache storage; they do not budget
the entire business computation. The whole-program R-backed allocation
requirement also applies to application pointees, loader work and native MAX
integration. Select their memory authorities through the application's R and
retained projections, and include their actual backing/control demand in the
application budget. A successful cache build or a complete cache capacity table
does not establish that broader allocation requirement by itself.

`clone_observed` shares the completed outcome's payloads and merges an optional
`CacheCleanup` tail. Invalidation changes the observed primary to interruption.
A nonempty tail follows the observed first cleanup before the observed remaining
cleanups; bounded retention applies in that order. A failed checked clone
returns its memory error while preserving the source and reusable tail authority.

Membership snapshots, active work, maintenance, shutdown, diagnostics and
observers use separate prepared inventories. Removing membership does not
reclaim payload cells still held by external values or errors. Capacity becomes
reusable after the corresponding actual owner returns.

Lookup recipes are lazy. Prepared lookup recipes retain an admitted key for
reuse; `get_prepared` and `try_get_prepared` reuse an existing `CacheKey` without
spending another key slot. `prepare_key` returns the unchanged original key
together with any physical admission error. `get_observed` returns a shared
success with the classification selected when it acquired the entry.

The following calls all take an explicit mutable `construction: PreparedMemory`
after their owned arguments. Their run environment needs `HasMemory`.

| Operation | Success type | Work when executed |
| --- | --- | --- |
| `get[R](key, construction)` | `SharedValue[A]` | Reuse, join, or dispatch an equivalent-key producer |
| `get_observed[R](key, construction)` | `CacheLookup[A]` | Same acquisition, with immutable classification |
| `try_get[R](key, construction)` | `Optional[SharedValue[A]]` | Inspect retained success only |
| `get_prepared[R](key, construction)` | `SharedValue[A]` | Lookup using a key admitted by this storage |
| `try_get_prepared[R](key, construction)` | `Optional[SharedValue[A]]` | Inspect using an already admitted key |
| `invalidate[R](key, construction)` | `NoneType` | Fence and retire the equivalent-key generation |
| `invalidate_prepared[R](key, construction)` | `NoneType` | Invalidate using an already admitted key |
| `clear[R](construction)` | `NoneType` | Fence and retire current membership, keeping admission open |
| `set[R](key, value, construction)` | `NoneType` | Publish a replacement and retire the old generation |
| `shutdown[R](construction)` | `PoolEndStatus` | Close admission and join canonical closure |

`CacheLookup[A]` owns `value: SharedValue[A]` and an `observation` whose `code`
is one of the `CacheObservation` constants. Classification describes the
original acquisition; a delayed observer does not reclassify a shared load as a
retained hit. `prepare_key(key)` acts immediately and can raise
`Tuple[MemoryError, K]`; destructure that error to recover the unchanged key.
Using a key prepared by another storage is rejected. Recipe reuse retains its
own admitted key authority; it does not consume a new physical key on every run.

Invalidation fences the selected generation before cancelling and joining its
accepted work. `clear` does the same for all entries and leaves the cache open
for subsequent loads. `set` publishes its replacement before retiring old work;
a late producer cannot overwrite it. Its owned key and value are consumed once.
Maintenance cleanup failures remain in the returned effect outcome; an old
producer's ordinary primary failure is not promoted into a cleanup failure.

`shutdown` closes admission and joins the canonical closure, including
concurrent shutdown observers. The scoped cache cancels accepted producers and
joins their cleanup. Independent prepared calls use no retained membership;
shutdown joins accepted independent work without cancelling it. Cancellation of
an independent caller cancels and joins its own work. Cancelling one ordinary
observer leaves a producer alive while another observer or retention owns it.
Drive the containing scope through its normal suspending close path so accepted
producers and native completion receipts settle before closure completes.

The current source crosswalk is:

| Rust Cache responsibility | Mojo source |
| --- | --- |
| Shared move-only payloads, weak generations and prepublication reservation | [shared.mojo](../effect/cache/shared.mojo) |
| Equality, failure retention, capacity, expiry and independent active admission | [policy.mojo](../effect/cache/policy.mojo), [config.mojo](../effect/cache/config.mojo) |
| Lazy constructor variants, selected services and scope registration | [construction.mojo](../effect/cache/construction.mojo) |
| Coalescing, retained peeks, classification and producer settlement | [lookup.mojo](../effect/cache/lookup.mojo), [runtime.mojo](../effect/cache/runtime.mojo), [driver.mojo](../effect/cache/driver.mojo) |
| Prepared keys, physical inventories and canonical public specializations | [prepared.mojo](../effect/cache/prepared.mojo), [index.mojo](../effect/cache/index.mojo), [storage.mojo](../effect/cache/storage.mojo) |
| Outcome reservation, rollback, observed cleanup ordering and diagnostics | [prepared_outcome.mojo](../effect/cache/prepared_outcome.mojo), [observation.mojo](../effect/cache/observation.mojo) |
| Retained mapper authority and stable deferred capture refusal | [errors.mojo](../effect/cache/errors.mojo), [capture.mojo](../effect/cache/capture.mojo) |
| Invalidation, replacement fencing, clear, shutdown and independent work retirement | [lifecycle.mojo](../effect/cache/lifecycle.mojo), [notice.mojo](../effect/cache/notice.mojo), [notification.mojo](../effect/cache/notification.mojo) |

This crosswalk records source locations. Compile-only import and concrete
workflow consumers built and linked with the package Pixi compiler, `-O0` and
`-I mpkgs/effect`. The concrete consumer specializes the nine Rust constructor
families plus the package's explicit-active-refusal helper, prepared storage
sizing/preparation, and every operation in the table above with the example's
`Application`, `Services`, `Business` and three loader types. It was rebuilt
after the closed capacity/admission policy representation change. The full
consumer was supplemented by a concrete build of both typed explicit-storage
constructors and the borrowed-policy overload using
`EffectConstruction[SharedValue[Int], Application]`. The
consumer emitted existing unused-assignment warnings in cache driver/runtime,
memory cleanup and scope ownership source; the import build had no diagnostics.
Exact temporary consumers and outputs were removed after recording results.

Compilation does not establish runtime behavior or whole-program allocation
compliance. Test, example, compiler harness and probe execution remains deferred
until all feature, test and example source for the whole plan is present; the
execution gate remains closed. The existing package tasks are `test-cache`,
`test-cache-prepared` and `test-cache-shared`; prior execution results are
historical and do not qualify the current source.
