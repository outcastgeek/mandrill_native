# Lazy computations

`Effect[A, E, R]` owns a lazy recipe. `R` implements `HasMemory`:

```mojo
@fieldwise_init
struct Environment(HasMemory):
    var storage: PreparedMemory
    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage
```

Construction and execution can use different physical backing. Constructors
receive construction storage once; business callbacks receive the actual R.
A run selects its physical work authority before invoking callbacks. Outputs
and dynamic continuation records use that authority; explicit `RunFrames` may
select work independently of R's default pool. Ordinary value/exit transforms
reuse their uniquely owned admitted cell after checking the new layout. A construction
refusal stays cold until evaluation, when the refused recipe's `on_memory`
converts the stored `MemoryError` into an expected E. That E can reach
`recover` and `map_error` through normal composition. A refused recipe
returned from `bind` or `defer` keeps its own mapper and uses the output slot
admitted before the factory ran. If a composition cannot admit its nodes, it
immediately retires the unreachable predecessor graph and captures. A prior
construction refusal keeps its original code and requested/available values
when the attempted continuation also runs out of storage.

The interpreter retains its starting R allocation witness independently of
selected work frames. If a callback changes R to a foreign root, an already
produced complete failure retains its original primary and every ordered
cleanup. A successful continuation becomes typed `InvalidLayout`; further
success callbacks do not execute against the foreign authority. Same-error
whole-exit conversions preserve that failure rather than recovering it into
successful data. Typed error mapping still preserves its complete cleanup
chain while converting the declared E. Pending factories compare R before and
after factory execution, not R against the independently selected output
pool; accepted work settles before publication. A sibling region under the
same allocation remains within the existing root witness.

`run(env, policy)` requires a complete `FailurePolicy` whose E matches the
recipe. It classifies remaining structured refusal, interruption, provider
failure, defect and cleanup failure once at the public boundary. If a step
cannot reserve a compatible intermediate output, the interpreter delivers the
outer recipe's mapped capacity error in the public exit. That exit needs no
output cell from R.

Library authors can declare a `@fieldwise_init` operation conforming to
`Leaf`. Declare `A`, `E`, and `R` on the operation and implement
`apply(self, mut env: Self.R) -> Outcome[Self.A, Self.E]`. Use
`operation^.effect[refusal](storage)` to infer `Effect[A,E,R]` from
the operation. The recipe owns the capture and borrows it during each run,
including when the capture is move-only. An exhausted output region returns E
before `apply` runs. See [the receipt example](../examples/core_dsl.mojo).

`Effect[A,E,R].leaf[C, apply, on_memory](capture, storage)` offers the same
contract with a separate callback, `def(C, mut R) -> Outcome[A,E]`.
Repeated runs produce fresh outcomes. `try_clone_recipe(mut construction)`
admits one immutable shared root on its
first call and returns a checked retained owner. Later `try_clone_shared()`
retains that root without allocation, including an existing inert refusal.
`try_clone_recipe` raises an inline construction refusal's original `MemoryError`
without allocating or consuming the source. Internal composition retains that
refusal explicitly with its original lazy capacity mapper. A refused ownership
retain leaves the source recipe valid. Composition of a retained owner creates an import node; shared topology
is never mutated by composition or execution. Import roots retire iteratively,
including repeated clone/append/abandon chains.

`map`, `bind`, and `fold_exit` store their compile-time callback in the graph
node and need no separate capture cell. A fresh leaf followed by 100,000 map
or bind nodes fits in 100,002 construction cells.

Checked constructors validate the complete stored capture and the terminal
A/E and environment R types before erasure. Auditing a captured `Effect` also
checks all three types. The scoped borrowed APIs retain their origin-sensitive
lifetime boundary and use reviewed internal constructors.
Plain owned structs and canonical scalar and string values work directly.
The compiler recursively checks payloads in standard `Tuple`, `Optional`,
`Array`, `List` and `Variant` values and in `SlotLease[T]` and `SharedSlot[T]`.
Every variant arm is checked at construction. Local-origin pointers, borrowed
closures and unaudited opaque fields fail before storage, even in an inactive
variant arm. Container metadata only identifies candidates. The checker
confirms the exact standard-library type before trusting its payload list.
[Array metadata](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/collections/array.mojo#L250) · [Variant storage contract](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/utils/variant.mojo#L485)

A recipe moves an already constructed `List` into capture storage and lends it
to each run. The list's backing remains owned by the list and follows its
original allocator. [Pinned `List` implementation](https://raw.githubusercontent.com/modular/modular/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/collections/list.mojo)

`borrowed_leaf[apply=read, on_memory=refuse, use=run_scoped](input, env^, storage)`
calls the supplied scoped consumer with a lazy recipe and a
`BorrowedEnvironment` whose `R` carries the input's origin. Pass the input
directly, including a move-only value. The thin `apply` callback reads the
input and receives the base environment. The `use` callback is generic in the
borrow's origin and can compose the recipe and run it with the normal drivers.
Only checked owned values can return from that callback. The compiler rejects
an origin-dependent [driver result](../tests/compiler/fail/borrowed_environment_driver_escape.mojo)
and a [callback that captures the source mutably](../tests/compiler/fail/borrowed_leaf_captured_mutation.mojo).
The [consumer example](../tests/compiler/pass/borrowed_environment.mojo) covers
an owned outcome and typed construction refusal.

For pending work, implement `BorrowedPendingOperation` with associated `Input`,
`A` and `E`, and use `borrowed_pending[Operation, factory=make,
on_memory=refuse, use=run_scoped](input, env^, storage)`. The factory returns
owned operation state. The scoped driver lends the input separately to each
`poll` and to `settle_driver_loss`. The ordinary pending interpreter admits
the frame and output before calling the factory. The compiler rejects a
[state that retains a borrowed pointer](../tests/compiler/fail/borrowed_pending_retained_pointer.mojo).
The consumer fixture waits through the bundled AsyncRT on the successful
path and checks typed cancellation and driver loss before the scope returns.

`UnsafeAuditedCapture.audit_capture()` is an explicitly unsafe evidence hook
for reviewed ownership layouts. Its implementation must recursively check
application payloads and prove every owner header's retirement order. The
compiler does not prove that declaration. Explicit `unsafe_leaf*`,
`unsafe_pending*` and `unsafe_defer` constructors leave this proof to the caller;
they are used by native pointer instrumentation and reviewed internal adapters.
The checked subset is conservative. Generic opaque capture discovery remains
open. The scoped pending adapter holds the borrow while the application state
passes the owned capture check.

`leaf_once` instead accepts `def(var C, mut R) -> Outcome[A,E]`. It reserves the
output before atomically claiming C. Admission refusal preserves C for retry.
A later attempt to claim an already consumed callback reports a defect,
matching Rust's `SyncCallbackConsumed`. Abandoning an unclaimed recipe
destroys C exactly once.

Consuming `recipe^.map[B, transform, on_memory](storage)` appends a pure callback
`def(var A) -> B`. `bind[B, next, on_memory]` appends a callback
`def(var A, mut R) -> Effect[B,E,R]`. Binding validates the input and common E/R
at compilation. Map, bind and fold move the predecessor outcome out of its
cell before attempting to reserve the next typed output. A failed predecessor
skips the bind callback and its branch reservations. Before invoking a
successful bind or a deferred factory, the interpreter reserves the output,
graph owner and continuation. If the graph owner or continuation reservation
refuses after the output is available, the node uses its `on_memory` to report
E in that output without entering the factory. Child graphs are interpreted
with the same explicit stack. For the distinct checked one-shot prepared graph
to dependent synchronous callback path, see [prepared sync bind](prepared-sync-bind.md).
That path admits the dependent callback frame before predecessor business.
Graph preparation checks the size and alignment of each known map, bind and
fold output against the run's current slot layout before entering that graph.
This includes an intermediate type that disappears from the final signature.
The check reserves no cells. Actual availability is checked at checkout.
If a valid child graph exhausts storage during preparation, the interpreter
releases the child's reservations and leaves the parent's reservations in
place. It retires the child before attempting to reserve its typed output.
When that output can be reserved, the child's `on_memory` supplies the E
that the parent continuation receives. If the output reservation also fails,
the public exit carries the original preparation error mapped by the outer
recipe. Top-level preparation can return its mapped E directly.

`map_error[E2, transform, on_memory]` transforms expected errors, including
those retained inside primary and cleanup reports. A same-type mapping keeps
the original cleanup cells and updates their contents in order. When E
changes type, the source must have a known finite cleanup demand. Before any
source callback, the mapper admits its control and output records and any
target cleanup records required for the new E. An explicit `cleanup_bound=N`
requires a verified source demand at most N.
`leaf_bounded` accepts `BoundedExit[A,E,N]`, whose checked reason
witness transfers the entire unchanged source on an excessive report. Raw
reason sources and opaque dynamic binds can use same-type mapping without a
bound. Type-changing mapping for unknown cleanup demand remains outstanding.

For a dynamic `bind` or `defer`, supply `child_cleanup_bound=N` when the
factory can return only recipes with a known cleanup demand at most N. The
runner checks the returned recipe before starting it and delivers a typed
`ValueTooLarge` through the child's capacity mapper if it cannot satisfy that
bound. A bind combines the bound with the preceding recipe's known demand.
The DSL exposes the same parameter on `bind_effect`.

Fixed DSL segments declare zero cleanup records when lowered. `provide_some`
carries the inner recipe's cleanup bound across the environment projection.
This lets a consumer apply `map_error` after binding a fixed plan and
projecting its environment.

`recover[handler,on_memory]` handles expected errors, including E produced by
a recipe's construction-refusal mapper. Interruption, defect, provider
refusal and complete cleanup reports bypass the handler.
`fold_exit[B,E2,handler,on_memory]` intentionally exposes the complete
unclassified `Exit[A,E] = Outcome[A,FailureReason[E]]` to a callback. Cleanup
reports retain their primary and every ordered failure in physically admitted
linked custody; there is no fixed truncation buffer.

`pending[C, Op, factory, on_memory]` requires `Op: PendingOperation` with matching
A and E. The factory stays cold until the run reserves the operation frame and
its eventual outcome. If the output reservation succeeds and frame admission
refuses, the pending node puts the E from `on_memory` in that output and skips
the factory. A `None` poll retains both across suspension and a ready
outcome retires the operation and advances the next map or bind. The same cursor
backs synchronous `run` and the asynchronous driver adapter. The synchronous
runner drives polls until completion; asynchronous providers drive the retained
cursor between polls. `pending_reason` instead accepts an operation whose E is `FailureReason[E]`,
retaining structured reasons until the same final policy. Pending operations
must settle accepted work and cleanup
before publishing a terminal outcome after cancellation.

Graph retirement detaches links before destroying them. Dynamic invocation
frames retire iteratively too. `tests/graph/graph_depth.mojo` executes, abandons, and
physically refuses a 100,000-link chain. `tests/graph/graph.mojo` verifies independent
runs, move-only captures, ownership counts, typed errors, bind laziness, physical
refusal and retry. `tests/graph/graph_bounded_mapping.mojo` verifies larger mapped errors, complete
ordered cleanup custody, pre-source physical refusal and unchanged excess
report ownership. `tests/graph/graph_retained.mojo` exercises 100,000 imported roots
on execution and abandonment. `tests/graph/graph_reasons.mojo` verifies expected-only recovery and exactly one
classification for each runtime reason. `tests/graph/graph_pending.mojo` observes actual pending polls,
retained physical cells, continuation resumption and cancellation settlement.

Internal raw-pointer fields and `_GraphState._unsafe_poll` are unsafe interfaces,
not safe public authoring APIs. The cursor caller must retain the exact recipe
and R for every poll, and destroy cursor state before those owners. Mojo 1.3
underscores do not enforce access control; no compiler privacy guarantee is
claimed. Public runners maintain the cursor's ownership obligations.

`uninterruptible(storage)` masks accepted work across pending polls and restores
the exact ambient depth on every poll return. A run cancelled before startup
still skips its factory, matching current Rust protection tests. A successful
protected body publishes interruption after restoring an interrupted parent;
protected failures and complete cleanup reports remain intact. Subsequent
unmasked stages do not execute business callbacks after interruption.

On driver loss, a reason-aware pending operation settles before its frame,
graph and backing retire. Its already-admitted terminal output carries the
primary and every cleanup reason through typed remaining processing and one
final policy classification. Ordinary domain-only pending operations settle
ownership and publish an unclassified driver defect; their domain E supplies
no evidence for a distinct cleanup channel. Expected-error recovery cannot
catch that defect. `tests/graph/graph_driver_loss.mojo` exercises both roles under
physical exhaustion.

`from_result[on_memory=...]` retains a Mojo `Outcome[A,E]` and explicitly copies
its active payload on each run; A and E must implement `Copyable`.
`from_option[on_none=..., on_memory=...]` copies a present A or calls the thin
`on_none` callback to produce E during execution. Their `from_result_once` and
`from_option_once` counterparts accept move-only payloads and share the
`leaf_once` claim rule: output refusal leaves the payload available for retry.
All four constructors leave callbacks cold during construction.

Option constructors also accept runtime callback state as an extra owned
`missing` argument: `from_option[on_none=..., on_memory=...](value, missing,
storage)` and `from_option_once[on_none=..., on_memory=...](value, missing,
storage)`. The reusable adapter takes `C`; the once adapter takes `var C`.
A present option never invokes the adapter. On an absent option, the reusable
form borrows its retained state on every admitted run and the once form moves
its state into the adapter. Both option `*_with_storage` forms support the
same extra argument after `value`, using the construction descriptor's
recipe backing and capacity policy. Captures undergo the ordinary recursive
ownership audit. Refusal or interruption before the once claim preserves both
payload and callback state. Replaying a claimed once recipe remains a defect.

`recipe^.either[on_memory](storage)` and its `result` alias produce an
`Outcome[A,E]` as successful data. `option` produces `Optional[A]`, discarding
only an expected error. Defects, interruption, provider failures and structured
finalization failures retain their original failure channel and cleanup custody.
The conversion node and its output use the same construction and run admission
rules as `fold_exit`. See [the conversion fixture](../tests/graph/graph_conversion.mojo)
and [construction refusal fixture](../tests/graph/graph_refusal.mojo).

`left^.zip[B, on_memory](right^, construction)` runs left before right and
returns `Tuple[A,B]`. A left failure skips right. Each invocation owns its left
value and the left output cell, retyped as an initialized pair carry, while
right is pending. Shared right recipes
stay immutable; each invocation creates an admitted import and combination
capture. Cancellation settles right before retiring the retained left value.

`Effect[A,E,R].all[on_memory=...](programs^, construction)` consumes a fixed
`Array[Effect[A,E,R],N]` and returns `Effect[Array[A,N],E,R]`.
`for_each[body=..., on_memory=...](values^, construction)` accepts a fixed
`Array[T,N]`, with `T: Copyable`, and a thin
`def(var T, mut R) -> Effect[A,E,R]`. It invokes each body only when its input
is reached. Both operations preserve input order, stop at the first failure,
and retain move-only results inline. Their graph and per-run records use the
existing admission policy; they allocate no growable result list. Empty input
returns an empty array. Large fixed results must fit the selected slot layout.
[Sequential fixture](../tests/graph/graph_sequential.mojo) exercises suspended
right work, cancellation, physical refusal, move-only delivery and empty input.
The Rust counterparts are `Effect::zip`, `all` and `for_each` in
[`effect.rs`](../../../crates/effect/src/effect.rs).

`EffectConstruction[E,R].from_environment(environment, on_memory)` retains the
region selected by `environment.memory()`. Its `from_selected_environment`
variant takes a thin selector returning an owned `PreparedMemory`; the selector
runs once. The capability exposes `memory()`, `capture(value)`, `try_clone()`,
`capacity_error(error)` and `with_capacity(mapper)`. `from_pool` retains an
explicit construction authority, `build_for_environment` invokes a one-shot
builder with the same authority and policy, and `retain_effect` supplies a
checked per-run retained construction capability. Retention failures raise
`MemoryError`. This corresponds to Rust's `EffectConstruction::from_environment`,
not an Effect business callback.

`program^.provide[Outer=..., clone_environment=..., on_memory=...](inner^,
construction)` supplies the program's complete R. Each accepted run calls the
thin `clone_environment: def(R) raises E -> R` to obtain its own mutable
inner environment. The outer R supplies only the wrapper's memory authority;
the supplied inner R chooses its program's services and storage. Projection
failure stays in E. Pending inner work shares the parent's run context and
settles before its owned environment retires. Unlike Rust's `Arc<R>` interface,
this API requires explicit per-run ownership because Mojo callbacks mutate R.

`tap[observe, on_memory]` accepts a borrowed observation callback
`def(A, mut R) -> Effect[NoneType,E,R]`. It executes that effect after source
success, then transfers the original A without copying it. A source failure
skips observation; an observation failure becomes the resulting failure.

`sandbox[on_defect, on_memory]` maps only a top-level `Defect` into expected E.
It preserves interruption, refusal, provider and structured finalization
failures. `materialize_exit(storage)` returns
`Effect[Exit[A,E],Infallible,R]`, matching Rust's absent outer expected-error
channel. Every completed source exit becomes successful data. Construction and
execution admission can still fail through unclassified runtime reasons;
materialization does not manufacture an `Infallible` value. Pre-start
cancellation still prevents the conversion graph from running.

A caller using the classified `run` boundary can explicitly widen the empty
expected-error domain with `map_error`, then use its ordinary failure policy.
For example, a concrete `def widen(var impossible: Infallible) -> AppError`
may return any valid `AppError`: it cannot run because its argument has no
values. The widened graph's refusal mapper and runner policy handle actual
runtime failures. Materialization itself takes no `on_memory` callback.
The [authoring fixture](../tests/graph/graph_authoring.mojo),
[construction fixture](../tests/graph/graph_construction.mojo), and
[type/channel fixture](../tests/graph/core_materialize_algebra.mojo) exercise
these paths.

`map_error_with[C,E2,transform,on_memory,cleanup_bound=...](capture^,
construction)` owns a checked runtime capture C. Its thin transform has role
`def(C, var E) -> E2`; the node lends C while invoking the synchronous mapper.
Its return must match E2 exactly and it cannot raise. The same-E path reuses
existing cleanup cells; type-changing maps use the same pre-source physical
`ErrorMapAdmission` as `map_error`. Captures stay owned across repeated runs
and retire with the graph. The
[captured mapping fixture](../tests/graph/graph_captured_mapping.mojo) exercises
both paths and proves physical preparation refusal skips source and mapper.


`sync`, `try_sync`, `fail_with`, `sync_once`, `try_sync_once` and
`sync_exit_once` expose owned capture roles explicitly. Reusable callbacks
borrow C; once callbacks consume C only after their output is admitted.
`from_exit_once` preserves the complete owned Exit and its exact cleanup count.
`succeed` and `fail` accept explicitly `Copyable` payloads, including nontrivial
fixed arrays; their once counterparts accept move-only payloads.

Construction-capability forms (`sync_with_storage`, `try_sync_with_storage`,
`sync_once_with_storage`, `try_sync_once_with_storage`, `service_with_storage`,
`fail_with_storage`, `die_with_storage`, the result/option/Exit constructors,
and `leaf_once_reason_with_storage`/`leaf_once_bounded_with_storage`) use the
capability's existing capacity mapper. The bounded once form preserves its
producer witness without truncation. A descriptor's runtime business-error
mapper is distinct from this selected physical-capacity policy.

`fold_exit_with_unclassified[C,B,transform](capture^, construction)` uses the
same owned-exit composition kernel with a callback from `Exit[A,E]` to
`Exit[B,E]`. Physical composition refusal remains a structured `Refusal` for
the public failure policy; it requires no fabricated E or allocating error
callback. The callback handles any fallible payload projection explicitly and
can forward an existing failure unchanged.

`from_exit_once_unclassified(exit^, construction)` transfers an already owned
terminal exit into the existing once-only recipe. It retains the exit's cleanup
demand and leaves physical construction refusal to the public failure policy.

`flat_map_with_unclassified[C,B,next](capture^, construction)` uses the same
captured continuation kernel when no allocating domain capacity mapper is
available. `provide_unclassified[Outer,clone_environment](environment^,
construction)` similarly reuses the owned provided-environment operation;
its clone callback reports `MemoryError` directly as structured refusal.

`map_with`, `bind_with`, `fold_exit_with`, `recover_with`, `sandbox_with` and
`tap_with` retain an owned C for their explicit typed callback. `flat_map`
forwards to `bind`; `catch_all`/`catch_all_with` select a fresh Effect only for
an expected failure. Runtime reasons and structured finalization failures do
not enter expected-error recovery. `map_with_storage`,
`flat_map_with_storage`, `map_error_with_storage`, `catch_all_with_storage`,
`either_with_storage`, `sandbox_with_storage` and
`uninterruptible_with_storage` retain the descriptor's selected policy.

`try_sync_in` invokes its callback factory only after reserving the node and
capture in the environment-selected construction pool. `try_map_in` and
`try_flat_map_in` additionally retain/materialize a private source wrapper
before that factory runs. Admission refusal raises `CompositionRefusal[Source]`;
`into_parts()` returns the actual MemoryError and the still-usable original
source. `construction_error()` inspects an inert refusal without executing or
retaining another recipe.

A type-changing prepared mapper needs an honest structural cleanup bound.
An unknown producer refuses with `UnsupportedRunContract`; a known bound
exceeding selected capacity refuses with `ValueTooLarge`. The lossless same-E
reuse path can retain an unknown chain. A numeric target capacity alone does
not establish an unknown producer's bound.

`Effect[NoneType,E,R].while_loop` uses the existing iterative cursor: it tests
a cold guard, creates one fresh body and settles it before testing again.
`for_each_sequential` creates a fresh owning `EffectIterator` on every run;
`next()` supplies move-only items, and the next item is requested only after
the previous body succeeds. These unit operations do not retain a growing
result collection. [Iteration verification](../tests/graph/graph_iteration.mojo)
covers actual pending bodies, replay, move-only items, failure stopping and
reclaimed bounded execution storage.

`RunFrames` retains distinct physical work and cleanup pools and rejects the
same pool as `ControlPoolAlias`. `run_with_frames` is synchronous typed
observation. `runtime.framed.try_owned_run_with_frames` and
`try_owned_run_cancellable_with_frames` return separate admitted driver and
observer handles; admission raises MemoryError before work, while execution
publishes A/E. The cancellable variant reads the external R source on the
first poll and retains the separately published internal cancellation handle.
Pending imports and error-map targets select the actual work/cleanup
capabilities. Scope finalizers use a protected cleanup context with preserved
trace/readiness and the cleanup reserve as their execution authority.
`with_cancellation`, `with_child_cancellation` and
`with_child_cancellation_groups` prepare separate cancellation banks from an
explicit MemoryPlan. Root/linked token and tree reservations use those banks;
configured exhaustion does not fall back to unrelated work cells. Usage and
checked cloning retain the actual bank controls. A child-only bank selects an
ordinary root from work controls before dispatch.

`MemoryLayout` exposes compiler-derived size and alignment. Core
`sync_recipe_layout[C]` reports the maximum of the separate node/capture
layouts (`sync_recipe_slots()` is two), `sync_execution_layout` covers leaf
outputs and graph continuation controls, and `pending_execution_layout[Op]`
includes the complete concrete pending frame. These queries execute no factory
and admit no storage. Family wrappers expose their concrete pending layout;
fixed test buffers must fund that real demand as wrapper state evolves.

[Construction and storage verification](../tests/graph/graph_construction.mojo)
covers cold callback factories, nontrivial copying, once retry, captured
composition, original-source recovery on actual admission refusal, and full
primary/cleanup custody after region closure and R replacement.
[Explicit-frame verification](../tests/graph/graph_frames.mojo) covers real
independent work authority, alias rejection, larger output layouts, zip
continuations, owned-run admission boundaries and lazy external cancellation
without borrowing R's zero-capacity default pool.

Native constructors use an owning `FutureFactory` with associated `Value`
and `Environment` roles. Its `make(ref self, ref environment, mut context)`
returns a Coroutine whose origins name those stable owners. Recipe/factory,
environment and the per-invocation `FutureContext` stay live through actual
native completion and join. A once invocation moves its factory to an admitted
cell before borrowing it; a refusal before this claim leaves the factory
available. `FutureContext` retains trace, selected work/cleanup authorities and
cooperative cancellation. `FutureCancellation.try_clone` retains every parent,
external and canonical token source.

`from_future`/`from_future_with_env`, their stored variants and the once forms
produce A. `try_future` and its environment/stored/once variants map an explicit
native Outcome[A,X] through the owned M and typed thin mapper into E. A
contextual exit future can return the complete Exit[A,E] unchanged. Physical
admission uses the caller-selected policy, independently of this business error
mapper. `pending_reason_with_storage` provides the guarded fallible contextual
pending boundary used by these constructors.

[Native integration verification](../tests/graph/graph_native_future.mojo)
passes through the packaged artifact: cold repeat/once factories, actual native
completion, environment reads, captured expected-error mapping, physical
refusal before the once claim, suspension and settled cooperative interruption.
The native frame and AsyncRT chain allocation boundary remains upstream;
these records are not claimed as physically admitted through R.

The complete core contract is not closed yet. The [prepared synchronous callback
bind](prepared-sync-bind.md) and [prepared-description successor bind](prepared-then-bind.md)
paths have checked witnesses/layouts and admit their dependent storage before
predecessor business. The [prepared blocking description](prepared-blocking.md)
adds an owned-job path through the existing MAX blocking provider. The
[reserved callback conversions](prepared-blocking-callbacks.md) add normal and
retiring owned-environment modes. Dependent blocking-bind wrappers, the special
literal retiring bind and scheduled native-future variants remain open; this is not full blocking-family
coverage. The explicit prepared-native entry,
additional native lifecycle/ownership coverage, and ordinary dynamically sized
type-changing error mapping remain open; prepared error mapping continues to
require its honest producer bound.
