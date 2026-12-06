# DependencyCache

`DependencyCache[K, D, A, E]` adds dependency invalidation to the scoped Cache
engine. Equivalent keys share pending work. Successful values record explicit
application dependency identities. A dependency change fences matching successes
and conservatively fences pending loads and retained failures, whose complete
dependency set is unavailable.

The source contracts come from the current
[Rust implementation](../../../crates/effect/src/dependency_cache.rs) and its
[prepared implementation](../../../crates/effect/src/dependency_cache/prepared.rs).
The [native Mojo workflow](../examples/dependency_cache_workflow.mojo) shows
caller-provided R capabilities, ordinary and prepared loaders, physical storage,
lookups and dependency invalidation. Runtime behavior remains unverified.

## Policies and construction

Retained caches select `DependencyCachePolicy[K, D, A, E]`: positive retention,
independent active-load and dependency-width limits, stable key and dependency
equality, a predicate for retaining application loader errors, and explicit
`CacheTtl[DependencyValue[A, D], DependencyCacheError[E]]` expiry.
Policy callbacks execute outside the cache gate. Capacity errors are never
retained by the ordinary dependency policy.

`DependencyCachePolicy.functions(retention, maximum_active,
maximum_dependencies, key_equal, dependency_equal, cache_failure, ttl)` checks
its positive bounds. The coalescing policy's `.functions` takes only active and
dependency bounds and both equality callbacks. `DependencyEqual[T]` and
`DependencyFailurePolicy[E]` support thin `.functions(callback)` and audited
`.captured[C, callback](capture, controls)` forms. Their `try_clone()` methods
retain callback authority instead of copying application keys, dependencies or errors.

`DependencyCacheCoalescingPolicy[K, D]` selects active and dependency limits and
both equality callbacks. It retains neither completed successes nor completed
failures. A lookup after settlement starts fresh work; no zero-TTL approximation
implements this mode. Joining an equivalent active producer uses no additional
active slot.

Ordinary loader output is `Tuple[A, PreparedValues[D]]`, adapting Rust's owned
value/vector pair. `make` and `make_coalescing` borrow `K` while invoking the
loader. `make_with_shared_key` and `make_coalescing_with_shared_key` transfer an
owned `EntryKey[K]` handle that deferred work can retain. The corresponding
`make_with_prepared_index` and `make_coalescing_with_prepared_index` variants
select fixed index, diagnostic, observer and maintenance inventories without
claiming full payload preparation.

Construction uses the Cache-style explicit `Services`, `BusinessR`, run `R`,
loader type, `make_services`, and `make_business` parameters. `Services` supplies
`HasMemory & HasClock & HasMAXTaskProvider`; `BusinessR` supplies `HasMemory`.
Construction-run `R` supplies `HasMemory & HasScope` with
`R.E == SharedValue[DependencyCacheError[E]]`. The run selects the scope and
retained services; each accepted producer derives its own business environment.
All recipe constructors take mutable `construction: PreparedMemory` and remain
cold until driven. Retained values and captures follow the owned-capture audit.
Mojo does not express Rust's `Send + Sync` bounds with those Rust traits.

## Ordinary operations and ownership

Each operation below takes mutable `construction: PreparedMemory` after its
owned arguments and returns an Effect in caller-selected `R: HasMemory`.
Its typed error is `SharedValue[DependencyCacheError[E]]`; structured execution
also preserves interruption, refusal, defects, provider failure and cleanup
through `FailureReason` before an application policy interprets the outcome.

| Operation | Success | Contract |
| --- | --- | --- |
| `get[R](key, construction)` | `SharedValue[A]` | Reuse, join or dispatch a load |
| `get_observed[R](key, construction)` | `CacheLookup[A]` | Preserve original Retained/Shared/Loaded acquisition |
| `try_get[R](key, construction)` | `Optional[SharedValue[A]]` | Inspect only fresh retained success without dispatch or joining |
| `set[R](key, value, dependencies, construction)` | `NoneType` | Replace with owned value and explicit ordered dependency identities |
| `invalidate[R](key, construction)` | `NoneType` | Fence the keyed generation and join retired producer cleanup |
| `invalidate_dependency[R](dependency, construction)` | `NoneType` | Fence equal dependency matches and unknown pending/failed entries |
| `clear[R](construction)` | `NoneType` | Retire current entries while keeping admission open |
| `shutdown[R](construction)` | `PoolEndStatus` | Close admission and join canonical closure |

The ordinary result intentionally exposes only shared `A`; dependency membership
remains with the cache's `DependencyValue[A, D]`. That record owns
`value: SharedValue[A]` and shared immutable `PreparedValues[D]` storage.
`try_clone()` retains the same underlying cache, equality and identity owners.
Neither moving a loader value nor cloning a result requires application `A` or
`E` to be `Copyable`.

The dependency-width bound applies to successful loader output and explicit
replacement. Oversized output fails without retention. `set` fences and joins
the old generation so its late result cannot overwrite the replacement.
External payload handles remain valid after eviction or invalidation, until
their last owners retire. TTL begins at settlement using selected clock services.

## Prepared dependency identities and values

`PreparedDependencyPool[D].storage_bytes(slots, identities)` budgets fixed
identity rows; `.prepare(plan, slots, identities)` provisions them before
loader work. `try_writer()` checks out one owned row. Dependency pool slots are
independent of retained cache entries and escaped value cells.

`PreparedDependencyWriter[D].push(identity^)` moves an identity into its row.
The writer counts attempted identities and remembers its first physical
failure, so ignoring an overflow cannot turn it into successful publication.
Dropping an unfinished writer destroys its identities and returns its row.
The selected loader must return the same writer slot it received; a foreign or
substituted writer is rejected. `with_logical_width_errors()` selects logical
width reporting for an overflowed loader writer; otherwise overflow remains an
exact physical memory refusal.

`PreparedDependencies[D]` shares an immutable row; `as_span()`/`as_slice()`
borrow its identities and `try_clone()` retains the actual row. The last owner
clears identities before the pool reuses it. `PreparedDependencyValue[A, D]`
owns `value: SharedValue[A]` and those dependencies.

`PreparedDependencyPolicy[K, D, A, E]` selects existing `CacheConfig` and
`CacheOptions` for the prepared wrapper value plus dependency equality.
`PreparedDependencyCache[K, D, A, E].make` selects a
`PreparedDependencyPayloadIndex` and dependency pool and gives the loader an
owned `EntryKey[K]` and admitted writer. Loader output is
`Tuple[A, PreparedDependencyWriter[D]]`.

`make_prepared`, `make_prepared_with_refusals`, and
`make_prepared_independent` select `PreparedDependencyStorage[K, D, A, E]`
and give each loader an owned prepared `CacheKey[K]`. Full storage includes
outer cache outcomes plus separately reserved shareable `A` cells; the dependency
writer pool is selected independently. The actual admission order retains the
key, checks out the dependency writer, reserves the independent value cell,
then invokes the user loader. The refusal variant retains `PreparedCacheRefusals[DependencyCacheError[E]]`
authority. Independent mode admits separate loads without retained membership;
its close drains accepted work. Caller cancellation still cancels and joins its
own independent load through the Cache contract.

Obtain concrete native demand with
`PreparedDependencyCache[K, D, A, E].loader_demand_for[Services, BusinessR, Load, make_business]()`.
Pass it to `PreparedDependencyStorage.storage_bytes(cache_capacity, values, demand)`
and `.prepare(plan, cache_capacity, values, demand)` before sealing the plan.
The demand includes the selected key/writer adapter; an unrelated loader's
layout is not a substitute. The example's `prepare_and_install` performs this
sequence, while `install_prepared` accepts storage already selected by its caller.

Prepared `get` returns `SharedValue[PreparedDependencyValue[A, D]]`;
`get_observed` returns `CacheLookup[PreparedDependencyValue[A, D]]`, and
`try_get` returns an optional shared wrapper. This differs from ordinary lookup:
the result exposes the exact retained dependency row alongside the shared value.
Borrow the wrapper through `with_value`; borrow its `value` through another
`with_value` and its dependencies through `as_span`. Do not let either callback
borrow escape its owner.

Prepared `set` consumes an explicit writer from `cache.try_writer()`, alongside
owned key and value. Pool origin and previous writer failure are checked before
publication. `dependency_capacity_error(maximum, observed)` shares a logical
width error using selected cache error storage; refusal to publish that error
uses the selected physical refusal authority. Its Mojo signature can raise
`MemoryError` if that shared diagnostic itself cannot be retained or published;
it does not promise an infallible fallback allocation. Prepared invalidation, clear and
shutdown use the same scoped engine as ordinary operations.

## Errors, invalidation and retirement

`DependencyCacheError[E].kind()` distinguishes `Load`, `DependencyCapacity`,
`ActiveCapacity`, and `Memory`. Logical width failures expose `maximum()` and
`observed()`; active refusal exposes `maximum()`; `memory_error()` returns exact
physical facts. `with_load(inspect)` borrows application `E`, and consuming
`into_load()` either extracts it or preserves the unchanged non-load error.
Expected errors are shared to observers rather than copied.

Dependency invalidation tests application equality against each successful
entry's immutable identities. Pending producers and retained failures are
conservatively selected on every dependency change. Failure to inspect or retain
required dependency authority must not silently preserve a potentially stale
entry. Selection and fencing precede cancellation and joined cleanup. An
observer dropping its lookup does not shorten accepted business work while
retention or another observer still owns it.

Drive the containing scope through its suspending close path, so accepted native
producer receipts and cleanup settle before scope closure completes. Explicit
`shutdown` joins the canonical closure; independent prepared mode drains its
accepted producers. See [Cache](cache.md) for underlying error mapping,
publication, observer cancellation and physical-owner retirement contracts.

## Validation status

The user requires all code to compile. Compile-only checking is permitted and
required; tests, examples, harnesses and compiled binaries must not execute
while the whole-plan execution gate remains closed. Runtime behavior is not
qualified by source presence or compilation alone.

The workflow compiled using the package environment with
`mojo build -I mpkgs/effect -I mpkgs/effect/examples` in two temporary consumers:
an import-only consumer, and a consumer retaining a concrete function containing
calls to ordinary installation, prepared installation, concrete loader-demand
and storage preparation, and every ordinary/prepared lookup, replacement,
key/dependency invalidation, clear and shutdown operation. The specialization
uses `Int` keys, dependencies, values and application errors with the example's
`Services`, `Business` and `Application` environments. This does not cover every
generic type combination or all constructor variants. Both compile commands
exited successfully with outputs under `/tmp`; neither binary was executed.
The temporary consumers and binaries were subsequently removed during the
user-requested cleanup. The retained workflow source remains in `examples/`.

| Current Rust responsibility | Mojo source |
| --- | --- |
| Typed load/width/active/memory errors | [errors.mojo](../effect/cache/dependency/errors.mojo) |
| Shared application value and ordinary immutable dependencies | [values.mojo](../effect/cache/dependency/values.mojo) |
| Retained, coalescing and prepared policies; stable equality | [policy.mojo](../effect/cache/dependency/policy.mojo) |
| Six ordinary constructor families, error mapping and width validation | [construction.mojo](../effect/cache/dependency/construction.mojo) |
| Ordinary payload projection and public keyed operations | [runtime.mojo](../effect/cache/dependency/runtime.mojo) |
| Conservative dependency invalidation and replacement publication | [invalidation.mojo](../effect/cache/dependency/invalidation.mojo) |
| Prepared pool, writer identity, sticky overflow and immutable rows | [prepared_values.mojo](../effect/cache/dependency/prepared_values.mojo) |
| Full backing with independent shareable value cells | [prepared_storage.mojo](../effect/cache/dependency/prepared_storage.mojo) |
| Prepared loader reservation, publication and native context | [prepared.mojo](../effect/cache/dependency/prepared.mojo) |
