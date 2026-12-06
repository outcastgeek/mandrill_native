# Reactivity

The public family is exported by `effect.reactivity`. Its reference is the
[current Rust Reactivity facade](../../../crates/effect/src/reactivity/mod.rs)
and the operation bodies behind those exports. Reactivity's implementation,
required test/example source and compilation milestone is complete, bringing the
implementation count to 14/20. Runtime verification remains deferred.
Tests, examples and emitted binaries have not been executed during this phase.

| Contract | Mojo entry points | Source and consumer guide |
| --- | --- | --- |
| Complete asynchronous status | `AsyncResult[A,E]`, `AsyncResultPhase` | [Status owner](../effect/reactivity/async_result.mojo), `tests/reactivity/async_result.mojo` |
| Mutable source and tracked observations | `AtomRef[A]`, `AtomRefMemory[A]`, `AtomReadContext` | [Source implementation](../effect/reactivity/atom_ref/runtime.mojo), `tests/reactivity/atom_ref.mojo` |
| Derived state and typed reusable recipes | `Atom[A,E,R]`, `AtomMemory`, `AtomProgram[A,E,R]` | [Atom and native body guide](reactivity-atom.md) |
| Stable identity, dependencies and ordered invalidation | `AtomRegistry`, `AtomRegistryMemory`, `PreparedAtomRegistry`, `InvalidationRegistry`, `InvalidationMemory` | [Registry guide](reactivity-registry.md) |
| Pull-driven reevaluation | `ReactiveQuery[A,E,R]`, `ReactiveQueryMemory[A,E]` | [Query implementation](../effect/reactivity/query/description.mojo), `tests/reactivity/query.mojo` |
| Independent snapshot and change channels | `ReactiveStateSource`, `EffectStreamSource`, Atom/AtomRef source adapters, `TxSubscriptionSource` | [Source implementation](../effect/reactivity/source.mojo), [source example](../examples/reactivity_source_workflow.mojo) |
| Typed RPC query and mutation integration | `RpcQueryAtom`, `RpcMiddlewareQueryAtom`, `RpcMutationAtom`, `RpcMiddlewareMutationAtom` and their memory/error types | [RPC adapters](../effect/reactivity/rpc/__init__.mojo), `tests/reactivity/rpc.mojo` |
| Versioned single-value and heterogeneous import/export | `HydrationSchema`, `HydrationSet`, prepared schema/bytes/pages/set family | [Hydration facade](../effect/reactivity/hydration/__init__.mojo), `tests/reactivity/hydration*.mojo` |
| Cache and durable-store bridges | `AtomCache`, `PersistedAtom`, typed load/save outcomes | [Integration facade](../effect/reactivity/integrations/__init__.mojo), `tests/reactivity/integrations.mojo` |

`AsyncResult` distinguishes Initial, Running and Settled. Running and Settled
carry a checked nonzero `UInt64` generation. A settled value owns the complete
`Exit[SharedValue[A],SharedValue[E]]`, including structural failure and cleanup
custody. `current_success()` uses the current successful result or the retained
previous success; `outcome()` exposes only the actual settled outcome. Checked
cloning retains the same value owners, and `into_outcome()` consumes a settled
status without allocating a replacement result.

`ReactiveQuery.new` and `new_with_memory` retain an owned evaluator and normalize
owned stable dependencies after evaluator and key-buffer admission. The evaluator
has the exact role `def() -> Effect[A,E,R]`. The first stream pull yields Initial,
the second Running, and the third evaluates. Relevant invalidation or lag then
requires a fresh dependency snapshot; lag is not proof that no update occurred.
Evaluation failures remain data in `AsyncResult`; subscription, admission and
query-lifecycle failures use the separate `ReactiveQueryError` channel. Query
memory includes the actual evaluator layout, rather than a guessed callback size.

A `ReactiveStateSource` declares `Snapshot`, `ReadError`, `StreamError` and
`Environment`. `read()` and `changes(construction, cleanup)` keep those errors
separate. An initial snapshot/subscription boundary belongs inside the change
source: separately calling `read` and then opening changes is not an atomic
observation protocol. `EffectStreamSource.new(read, changes, controls)` retains
caller-owned factories. Its no-argument `changes()` returns the stream assembled
by that factory with its existing authority.

RPC adapters accept a `ReactiveRpcClient` or `ReactiveRpcMiddleware` capability
with exact associated request, response, complete client-error, environment,
metadata and call-memory types. This is the Mojo typing mechanism for the real
client capability; it does not implement a wire client. The middleware `call`
contract includes before/raw/after; `call_raw_with_storage` includes before/raw,
with the typed Raw result as acknowledgement. Reactive mutations publish local
invalidation before invoking the retained after-handler. A client failure skips
invalidation. Publication failure after acknowledgement is
`CommittedWithoutInvalidation`; an after-handler failure is
`CommittedWithMiddlewareFailure`. Full exits and cleanup failures remain
structured through mapping.

Query request, call-ID and metadata factories run in that order only when the
query evaluates. Exact nonraising factories and factories that raise
`MemoryError` are accepted. The latter use the retained caller
`EffectConstruction` before the client is called. `RpcQueryMemory[C].try_new`
takes query memory, the client's call-memory descriptor and that construction;
`evaluator_layout[Request,Call,Metadata]()` reports the actual combined capture.
Mutation memory retains caller-selected construction and cleanup; middleware
memory also retains the actual runtime after-capacity function.

`HydrationSchema[A]` binds an atom identity, record version and JSON codec to
selected memory and parse limits. Encoded records retain identity, version,
revision and value. Decode rejects an incorrect identity/version or malformed
record before source import. `HydrationSet[R]` registers heterogeneous sources
from the same registry and preflights whole-batch routing. The prepared family
uses retained byte owners, finite input/output pages and explicit capacity.
`only_if_newer()` and `force_monotonic()` select the import conflict rule;
prepared owned input pages are affine and replay reports InputConsumed.

`AtomCache[A,E,R]` requires `HasWallClock`. `new(atom, ttl, memory)` retains the
actual atom and a semaphore; `refresh(force, construction)` reuses a successful
timestamp only when outcome, generation, TTL and registry currency all match.
`PersistedAtom[A].new(source, schema, memory)` uses hydration with the caller's
key-value-store capability. `load(now, policy, construction)` distinguishes
Missing, Expired and Imported. Conditional `save(expected, expires_at,
construction)` distinguishes acknowledged Written and Conflict. UncertainWrite
retains the backend error and a checked key-owner outcome; it is not reported as
an acknowledged durable write.

The caller supplies Effect-owned recipe, graph, request, output, observation,
cleanup and prepared-inventory storage. Ordinary growth retains that selected
memory; prepared descriptors enforce their declared inventories. Compile/link
results do not demonstrate whole-program allocation provenance for compiler or
runtime internals. That evidence remains separately tracked by the full plan.

Reactivity tests run via the consolidated `test-reactivity-suite-1` through
`test-reactivity-suite-4` tasks and `example-reactivity-atom-workflow` in
[`mpkgs/effect/pixi.toml`](../pixi.toml), all verified passing at runtime against
`dist/mojo/effect.mojoc` (historical source/compiler evidence is preserved in
the [T02 evidence note](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/reactivity-source-closure.md)).
