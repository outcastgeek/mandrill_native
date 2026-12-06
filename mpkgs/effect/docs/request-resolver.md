# Request and RequestResolver

`Request[Q, A, E]` associates an owned application input with stable logical
identity and a compatible batching group. `RequestResolver[Q, A, E, R]` groups
new requests, shares pending work for equal keys, and returns results in input
position order. Completed keys are forgotten; later requests start fresh work.

The public types are exported from `effect`. The importable
[workflow source](../examples/request_resolver_workflow.mojo) supplies ordinary
and prepared loaders, installation recipes, stable identities, a move-only
three-request array, and ordered result consumption. The application selects
memory and MAX services, drives the returned effects, and closes the owning
scope. An import-only consumer of the workflow source compiled with the package
compiler and source import roots. The consumer binary was not executed;
workflow behavior and the implementation's runtime contracts remain unverified.

## Identity and ownership

`RequestKey.from_stable(key)` and `RequestGroup.from_stable(group)` preserve
canonical namespaced bytes from `StableKey[D]`. `as_bytes()` borrows those bytes;
comparison and hashing use them without retaining a borrowed application key.
The key and group roles are distinct types. Neither is a process hash or source
location.

Construct a request with `Request[Q, A, E](key^, group^, payload^)`. `key()`,
`group()` and `payload()` borrow its fields; `into_parts()` consumes the request.
Equal keys within one resolver environment must describe semantically equivalent
requests with the same result contract and group. Payloads are not compared to
establish that equivalence. Equal pending keys share one accepted input and
outcome without requiring `Q`, `A` or `E` to implement `Copyable`.

`RequestScope(memory)` creates a counted process-local token in selected memory.
`try_clone()` retains the same token; `same(other)` checks its identity. It is
not a durable or serialized identity. The construction run binds the resolver
to its environment token; a different token produces `WrongEnvironment`.

## Environment and constructors

`R` implements `HasMemory`, `HasRequestScope` and `HasMAXTaskProvider` and is
owned and retainable for native work. It supplies `memory()`, `request_scope()`
and `task_provider()`, including the provider's compile-time task width. The
constructor's `retain: def(R) thin raises MemoryError -> R` creates each
accepted loader's owned environment. Retain the same request token and selected
native provider in that callback. No `HasClock` or application `HasScope`
capability is required: the owner is an explicit
`SharedScope[RequestResolverError[E]]` argument.

All constructors are cold recipes. They retain owned callback state in mutable
`construction: PreparedMemory` and return
`Effect[RequestResolver[Q, A, E, R], RequestResolverError[E], R]`.
Retained captures, environments and payloads follow the owned-capture audit;
Mojo does not express Rust's `Send + Sync` traits with those Rust spellings.

| Constructor | Selected admission | Loader |
| --- | --- | --- |
| `make[C, run, retain](scope, capture, construction)` | Ordinary selected memory | Ordinary callback |
| `make_with_prepared_index[C, run, retain, on_capacity](scope, index, capture, construction)` | Prepared pending index and invocation bounds | Ordinary callback |
| `make_with_prepared_batches[C, run, retain, on_capacity](scope, index, capture, construction)` | Prepared index plus batch inventories | Prepared callback |

The ordinary callback is
`def(C, RequestGroup, var PreparedValues[Q], mut R) thin -> Effect[PreparedValues[Exit[A, E]], E, R]`.
It returns exactly one ordered outcome per accepted input. The prepared callback
is `def(C, RequestGroup, var PreparedRequestBatch[Q, A, E], mut R) thin -> Effect[PreparedRequestBatch[Q, A, E], E, R]`.
It returns the same admitted writer after filling its positions.

The thin capacity mapper is `def(MemoryError) thin -> RequestResolverError[E]`.
Both configured constructors also accept captured mapping state: add
`Mapping, on_capacity` after `retain`, pass owned mapping state after the loader
capture, and supply
`def(Mapping, var MemoryError) thin -> RequestResolverError[E]`.
A constructor's inability to retain its own recipe remains a structured memory
refusal. Native task/frame internals retain the runtime's dependency boundary.

The configured callback applies to resolver-owned physical admission: initialized
constructor state and scope/configuration retention; query environment retention
and invocation limits; key, group and position bounds; registry and staging
storage; writer, loader and callback authority; prepared cancellation checkout;
checked native task memory admission; and reaping, group retention and result
appends. Runner-owned physical writer, context and input failures use that same
configured mapping authority. Existing native `FailureReason` values are
preserved without invoking the capacity callback.

The callback does not cover every enclosing Effect allocation. Public recipe
and capture allocation, pending-operation frame/output/node admission before
the resolver factory, and initial root retention in the fallible query factory
use the generic Effect capacity policy, currently the resolver's default
`_request_memory` mapping to `RequestResolverError.Memory`. Applications must
handle that outer refusal too. This is a current mapping-boundary limitation;
the configured callback is not claimed to intercept all memory failures.

## Ordered inputs and results

`resolve_many(requests^, construction)` and
`resolve_many_prepared(requests^, construction)` both return
`Effect[PreparedResolvedBatch[A, E], RequestResolverError[E], R]`.
The latter requires prepared batch storage. An empty prepared input yields an
empty result without checking out a result-vector slot.

Both accept owned `PreparedValues[Request[Q, A, E]]` directly or owned
`RequestBatchInput[Q, A, E]`. The wrapper supplies these adapters:

| Adapter | Ownership and admission |
| --- | --- |
| `from_prepared(values^)` | Transfers existing ordered storage without allocating |
| `from_array(array^, memory)` | Preadmits selected storage, then moves each position once in order |
| `from_list(list^, memory)` | Preadmits selected storage, then moves each position once in order |

The wrapper supports `len`, `is_empty`, borrowed `as_span()`, and consuming
`into_values()`. The array adapter requires no payload copy. This explicit
memory-bearing wrapper adapts Rust's sealed vector/array `RequestBatchInput`
trait. Consuming a stdlib `List` retires its original backing when conversion
finishes. Individual moved payloads retain their original owners; destination
request rows use the explicitly selected memory.

Query recipes consume input on their first run. Replaying that consumed recipe
produces `InputConsumed`; create a fresh query recipe to query again. Equivalent
pending positions share work. The collector preserves all original positions,
including duplicates and interleaved groups. Conflicting groups are rejected.

`PreparedResolvedBatch[A, E]` owns ordered
`Exit[SharedSlot[A], RequestResolverError[E]]` rows. It supports `len`,
`is_empty`, consuming `pop_front()`, and borrowed `with_item(index, inspect)`.
The outer effect can succeed while individual rows fail. Successful rows share
`A`; expected errors share `E`. Escaped handles retain their cells after the
batch is released. These shared slots adapt Rust's shared-value result handles.

`resolve(request^, construction)` returns
`Effect[SharedSlot[A], RequestResolverError[E], R]` for one row. Ordinary
`resolve` and `resolve_many` use ordinary result collectors even if their
resolver has prepared pools. Use `resolve_many_prepared` to select prepared
result-vector admission.

## Prepared storage and completion

`PreparedResolverIndex[Q, A, E]` owns shared physical storage with one exclusive
live resolver binding. `try_clone()` shares it and `capacity()` returns its
bounds; cloning creates no additional inventory. A second simultaneous binding
refuses. Storage becomes reusable when the prior binding's actual owners retire.

| Capacity field | Bound |
| --- | --- |
| `pending` | Distinct pending keys |
| `invocations` | Concurrent batch invocations, including suspended sharing observers |
| `requests_per_batch` | Input positions including duplicates |
| `key_bytes`, `group_bytes` | Maximum canonical encoded identity lengths |
| `retained_values` | Live admitted success payloads including escaped handles; error backing is derived separately |
| `cleanup_copies` | Reusable prepared cleanup destinations |
| `cleanup_retained` | Secondary failures retained beyond the first per destination |
| `child_cancellation_listeners` | Prepared cancellation listeners per selected loader group |

`storage_bytes(capacity)` and `prepare(memory, capacity)` select an index with
ordinary completion storage. `storage_bytes_with_batches[R](capacity)` and
`prepare_with_batches[R](memory, capacity)` include prepared payload, result,
scratch, cleanup, cancellation and concrete native-wrapper inventories.
All sizing/preparation calls are checked and can raise `MemoryError`.
Capacities are nonnegative and checked for arithmetic overflow. Zero capacity
denies the corresponding nonempty work. Sizing includes control ownership and
child-partition alignment. Backing memory must physically admit the child
regions; arbitrary business work and MAX internals keep their existing domains.

Prepare a batch-capable index before `make_with_prepared_batches`; a base index
cannot supply those inventories and is refused with
`MemoryError.MissingRuntimeStorage`. Application loader recipes still select
their own construction/run memory. The example's `prepare_batches` and
`install_prepared` functions show the separate steps.

`PreparedRequestBatch[Q, A, E].next_request()` transfers inputs in order. Call
`push(Exit[A, E])` once per input and return that same writer. Completion checks
cardinality and rejects a writer from another table using retained table
identity. Result/error destinations are admitted before loader work, and partial
admission returns acquired reservations. Prepared result, scratch and table
storage return when the corresponding owners actually retire.

## Errors, cancellation and closure

`RequestResolverError[E].kind` distinguishes `RequestFailed`, `BatchFailed`,
`ConflictingGroup`, `CardinalityMismatch`, `WrongEnvironment`, `Closed`,
`Memory`, `InputConsumed` and `Uncompleted`. `with_error(inspect)` borrows `E`;
`with_key(inspect)` borrows a conflicting key. Cardinality errors carry
`expected` and `actual`; `memory_error()` exposes checked memory facts.
`try_clone()` retains payload owners fallibly; `clone()` converts a retention
refusal into `Memory`.

Interruption, provider failure, defects and compound finalization remain in
`FailureReason[RequestResolverError[E]]` before application policy interpretation.
Request-level expected errors become `RequestFailed`; a whole-loader expected
failure becomes `BatchFailed`.

Ordinary completion admits the full actual cleanup report. Configured prepared
completion preserves the first cleanup plus its declared retained suffix and
records omitted failures with `CleanupOverflow`. If error mapping physically
refuses, a preheld diagnostic retains the unchanged `ErrorMapRefusal[E]`, with
original primary, cleanup custody and exact refusal; `with_mapping_refusal`
exposes it. `with_publication_refusal` borrows the canonical report when
publication or observed cloning refuses. These Mojo accessors preserve source
custody beyond Rust's plain `Memory(MemoryError)` error surface.

Native loaders are protected scoped children. Cancelling an observer interrupts
its unobserved positions while accepted loader work continues independently;
unsubmitted groups withdraw. Canonical publication precedes native retirement,
and observers wait for actual native join before returning those outcomes.
Completed observed registrations retire. Unobserved batch failure remains in
the child scope report. Drive the parent `SharedScope` through its suspending
close path: it joins the child scope before resolver storage retires. The parent
finalizer retains a weak resolver reference to avoid an ownership cycle.

## Source crosswalk and validation status

| Rust responsibility | Mojo source |
| --- | --- |
| Stable identity, grouping, owned typed request and ordered input | [request.mojo](../effect/data/request.mojo), [primary_key.mojo](../effect/data/primary_key.mojo) |
| Scope token, error variants and diagnostic custody | [_request_roles.mojo](../effect/data/_request_roles.mojo) |
| Ordinary/configured/prepared constructors and dispatch | [request_resolver.mojo](../effect/data/request_resolver.mojo), [_request_config.mojo](../effect/data/_request_config.mojo) |
| Pending membership, group partition and native fork admission | [_request_index.mojo](../effect/data/_request_index.mojo), [_request_group.mojo](../effect/data/_request_group.mojo), [_request_fork.mojo](../effect/data/_request_fork.mojo) |
| Sizing, binding, quotas and inventory reuse | [request_index.mojo](../effect/data/request_index.mojo), [_request_capacity.mojo](../effect/data/_request_capacity.mojo), [_request_storage.mojo](../effect/data/_request_storage.mojo), [_request_cancel.mojo](../effect/data/_request_cancel.mojo) |
| Writer identity, result order and cardinality | [request_batch.mojo](../effect/data/request_batch.mojo) |
| Loader execution, publication and native settlement | [_request_runner.mojo](../effect/data/_request_runner.mojo), [_request_publish.mojo](../effect/data/_request_publish.mojo), [_request_native.mojo](../effect/data/_request_native.mojo) |
| Error sharing, cleanup projection and observation | [request_mapping.mojo](../effect/data/request_mapping.mojo), [_request_observation.mojo](../effect/data/_request_observation.mojo), [_request_projection.mojo](../effect/data/_request_projection.mojo) |
| Canonical retirement and scope ownership | [_request_lifetime.mojo](../effect/data/_request_lifetime.mojo), [request_resolver.mojo](../effect/data/request_resolver.mojo) |

This crosswalk records source locations, not semantic completion. The user now
requires compile-only checking of all code. Tests, examples, compiler harnesses
and probes must not execute while the global execution gate remains closed;
all implementation and test/example source for the entire plan must first be
present. Historical execution results do not qualify current behavior.

The workflow's compile-only check built a temporary consumer containing
`import request_resolver_workflow` and an empty `main`, using
`pixi run --manifest-path mpkgs/effect/pixi.toml mojo build` with
`-I mpkgs/effect -I mpkgs/effect/examples`. The command exited successfully with
output under `/tmp`. The temporary consumer and binary were subsequently removed
during the user-requested cleanup; the workflow source remains in `examples/`.
This checks consumer import compilation; it does not claim execution or
coverage of every generic specialization.
