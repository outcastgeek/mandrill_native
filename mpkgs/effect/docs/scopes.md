# Services, layers and scopes

Behavioral reference: Rust revision
`52fa8be5b85cfe2503bdc3c734b0775d76e68260`, `crates/effect/src/scope.rs`,
`resource.rs`, `layer.rs`, and their resource, scope and environment tests.
Implementation uses the installed `mojo-syntax` skill and package-scoped
Mojo 1.3.0.dev2026120405 environment.

`service` selects from the R supplied to that run. `provide_some` constructs a
fresh typed inner environment lazily and verifies that it retains the same
application allocation lineage. Distinct partitions of one MemoryPlan are valid;
an unrelated inner allocation returns the supplied `wrong_memory` error before
the inner program executes. The projected cursor retains the selected work reserve through admission,
independently of the validated application region. RunFrames may select work
from another allocation while the outer and inner application regions retain
their required common lineage.
`PreparedMemory.try_clone()` retains its existing
region. Construction and run storage may differ, and each reservation remains
charged to its selected region in that plan's accounting.

Projection owns an admitted child cursor and its inner environment. A pending
child returns control to the enclosing driver; projection does not synchronously
spin until that child completes. Child polling receives the same `RunContext`,
including cancellation and protection state. The pending operation retires
before its enclosing recipe and R. Internal pointers rely on that explicit
retirement order and never become public resource views.

`Layer[I,E,O].make` admits a capture and pairs its concrete build callback with
its destructor, without invoking business work. It lifts ordinary factory
`Outcome[O,E]` failures into the expected channel. `make_context` is the typed
context-aware factory role returning an internal `Exit[O,E]`. `layer_from_effect`
adapts an Effect without classifying its internal failures. `try_clone()` retains
the same admitted recipe without executing a builder or reserving a new capture.
Each build constructs fresh services; sharing the recipe does not memoize its
output. Owner retention can refuse with `MemoryError`, before business work.
For an explicit diamond, construct `base.provide(left.merge(right))`: the base
build runs once for that build and both dependent branches receive its same
constructed environment in one scope. `layer_diamond.mojo` checks both branches
mutating one service, one acquisition/release per run, and fresh service state
on a second run. Duplicating a base recipe into separate branches does not
automatically deduplicate its acquisitions; no automatic memo table is
implemented. Rust `Layer::clone` retains the builder (`layer.rs:23`), while
`merge`/`provide` invoke their composed builds (`layer.rs:132`, `layer.rs:203`);
the reviewed public/prepared implementations do not implement memoization.
`Layer.new` accepts a cold typed factory receiving a counted `SharedScope` and
returning an ordinary Effect. `build_effect` runs it in an existing shared
scope; `scoped` constructs a `ResourceValue` through the same acquisition
engine; `provide_to` builds, uses, and closes before publication. Legacy direct
builders delegate through metadata facades of that same authority. Mixing
legacy and Effect builders shares capacity promises, LIFO ordering, phase and
cleanup custody. `map_error` and `or_else` are not public Layer operations in
the current reviewed Rust `layer.rs`; no separate semantics were invented.

A construction refusal remains cold until build. The layer's own
`on_memory` maps it to E in direct builds and inside `merge`, `provide`,
and `provide_layer`. Builders and Effect bodies that depend on the refused
layer are skipped.
`build_effect` preserves its selected mapper for wrapper admission and scope
retention. Factory-state admission and scoped-capture retention use the layer's
mapper. These failures precede the corresponding business callback; they do
not consume an extra cleanup slot merely to retain an existing cleanup report.
`merge` builds left before right in one scope; `provide` builds a dependent layer
using the first output. Their admitted build cursors preserve order across
suspension and retain the allocation authority selected at admission. Before
starting a builder that consumes R, the scope checks that R still selects
that allocation root. An already started builder still settles.
`merge` checks the left output before starting the right layer and validates
both outputs before calling the combiner. An unrelated allocation returns
typed `InvalidLayout`. Cancellation after a successful build skips the
combiner and closes the scope.
`request_cancel` forwards to the active, unmasked builder or body through
merged, dependent and projected environments. Scoped release still completes
before the observer receives the cancellation outcome.
`provide_layer` polls construction, then the body, then closes the
scope before publishing. Once a layer yields its inner environment, the body
cursor retains its validated allocation region before the first poll. A
retention refusal skips the body and still drives scope close. The public
Effect runner applies its exhaustive
`FailurePolicy` once after settlement. Calling `Layer.build` directly is an
explicit synchronous driving boundary; yielding integration uses `provide_layer`.
Direct builds and successful `build_effect` results validate a memory-bearing
input and output against the scope's allocation root. Cancellation skips any
layer builder that has yet to start.
An accepted builder still settles, and the enclosing scope releases any
resources it acquired.
Rejected registrations settle their cleanup before publication, including on
driver loss. An already-recorded builder failure remains the primary outcome;
rejection cleanup failures append in order using their existing storage.

`ensuring(body, cleanup, storage)` attaches a cleanup recipe to a body with
the same E and R. It admits space for a cleanup failure before the body starts
and polls cleanup under interruption protection. The observer receives the
body's outcome after cleanup settles. If cleanup fails, the failure policy
receives the primary outcome and ordered cleanup failures together.
If cleanup-context or cleanup-record admission fails, the selected `on_memory`
mapper receives that `MemoryError` before either recipe starts. Unclassified
construction retains the ordinary typed refusal instead.
Destroying the driver can settle accepted work synchronously. If a pending
cleanup cannot finish during destruction, the outcome reports its loss.
Settlement retains the cleanup's complete outcome: a cleanup continuation
that recovers its loss into success adds no cleanup failure to the primary.

`on_interrupt(body, cleanup, storage)` uses the same admission and protected
settlement when the body's primary outcome is interruption, including when
the body already reports cleanup failures. Success and other failures pass
through directly. A failure from the interruption cleanup is appended to
any cleanup failures already reported by the body.

When the body and cleanup have known cleanup bounds, both combinators carry
their combined bound into composition. A downstream `map_error` can reserve
its converted cleanup records before starting the body and preserve the order
of all reported failures.

`ScopeOwner[E]` owns cleanup authority. `HasScope` projects the corresponding
scope from an environment with the same associated E. Each acquisition admits
**four physical records before acquisition**: resource cell, release capture,
registration and a reserved cleanup-error record. It obtains the shared view
owner before entering acquisition as well. Refusal rolls these owners back
without entering the factory. The cleanup record initializes only if cleanup
fails; error delivery needs no later allocation.

`provide_layer` pins the outer R's allocation root before invoking the layer.
Resource and child admission can use sibling regions of that root. A foreign
region returns typed `InvalidLayout` before reservation or startup. A standalone
scope takes its root from the first layer input that supplies memory or the
first successful registration. After a layer
builds successfully, the provided scope checks both the current outer R and
the returned inner R. A foreign root closes the scope with the configured
`wrong_memory` error before the body runs.

`acquire` is the direct domain-error convenience entry point with an explicit
memory-refusal mapper. `acquire_reason` retains unclassified runtime failures.
`acquire_memory` exposes the exact MemoryError channel for allocation-backed
acquisitions. `acquire_outcome` registers an owned release which borrows the
original `PrimaryOutcome[E]`, including runtime refusal/provider channels.
The framework layer path uses unclassified reasons until its root runner.

`ResourceView.with_value` returns an Optional result and exposes no unrestricted
resource reference. Close invalidates the resource cell before invoking release.
A retained view returns None after closing and keeps its cell physically alive
until its last owner retires. Inspection and invalidation use the pinned standard
library `BlockingSpinLock` only for state transitions. Inspection pins the value,
then runs its callback with the lock released. An origin-tracked shared owner
stays live through unlocking. Pending scope close invalidates immediately and
waits for active pins before invoking release. Synchronous close cannot await an
active callback: it reports cleanup `Defect(4107, ...)`, invalidates the view,
and retains the payload until the last pin finishes, then destroys it outside
the lock. This loss path does not acknowledge successful release.

`close` drains registrations once in reverse order and transfers each complete
`CleanupFailure[E]` to its nonraising sink. `close_collect(primary)` retains the
original primary and ordered failures in a `ScopeFinalization`. Failed cleanup
records transfer to `CleanupCustody[E]`; resource/finalizer registrations can
retire immediately. `close_exit` returns the unchanged clean primary or an
unclassified composite failure. Nested cleanup composites flatten in observed
order. `retain_cleanup_failure` and `finish_cleanup` provide the same mechanism
to other protected operations using a caller-preadmitted cleanup record.
Repeated close invokes no duplicate release. Abandonment invalidates and drops
resource values iteratively but does not acknowledge asynchronous release.

`add_finalizer(memory, callback)` registers an owned standalone synchronous
callback borrowing the primary outcome. It admits callback, registration and
cleanup custody before acceptance; it does not acquire a placeholder resource.
Closed synchronous registration runs cleanup immediately and retains the
closed-registration defect with any cleanup failure. `add_release[make](...)`
registers a standalone pending release in an open suspending scope.
`scope.registration.register_release(...)` is the cold Effect entry: an open
scope accepts the release, while a closed scope polls it immediately under
protection until settlement. Physical preadmission refusal skips its factory,
as in Rust `scope/typed_release.rs:119`; a post-admission closed rejection
retains the original closed defect and cleanup report together.
`register_shared_release` is the owning counted-scope Effect entry.
The shared scope also bounds registration metadata independently of physical
cells. Resource admission reserves its metadata promise before acquisition;
Full skips that acquisition. A standalone release rejected after physical
admission executes immediately and retains the original Full refusal or
Closed defect together with cleanup failure. An unpromoted unique scope has
no extra logical bound; promoting it preserves all existing entries and the
one registration authority.

Use `scope.acquire_pending[release=make_release](memory, acquire)` from a layer
provided by an Effect to register a release that can suspend. The release
factory takes the resource and can inspect the original primary outcome. It
returns a `PendingOperation` with unit success and `FailureReason[E]`.
Its state and failure custody fit in the same four admitted records as a
synchronous registration. During close, the active release keeps its place
ahead of older registrations until it settles. The scope masks cancellation
during release and the Effect publishes only after the remaining releases.
On synchronous close or driver loss, the drain first gives each release one
protected poll, including a release whose factory has not yet started. A ready
synchronous release completes normally. A still-pending release gets its
`settle_driver_loss` hook; no arbitrary pending release is spun to completion.
An operation unable to acknowledge settlement reports a cleanup defect. Ordinary
synchronous scopes reject pending registrations at acquisition.

`SharedScope.from_owner` retains a handle while the original lexical
`ScopeOwner` controls abandonment. `scoped` admits one canonical shared scope
before invoking its body factory, then transfers the body's actual primary
through cleanup before publication. Lower-level `SharedScope.prepare` creates
counted manual authority; its users explicitly drive close. Cloning that
manual authority does not introduce a separate lexical body owner.
`closed()` observes status without executing cleanup. `closed_wait(memory)`
admits a native awaitable registration; `await_closed` exposes the same
observation as an Effect. Dropping either observer only removes its waiter.
`close_operation` and `close_scope` join the one protected close drain and
return its status; canonical errors remain with the enclosing owner. Waiter
notification runs after metadata unlock. `shared_wait.mojo` checks actual
native suspension, independent Effect observation and cancellation during
pending close, with one finalizer execution and one retained cleanup report.

`ResourceBinding.new` owns a promoted acquisition recipe and typed release
capture. `try_clone` retains them without business work. `acquire_scoped`
installs into an existing counted scope; `use_with` creates a scope per run and
passes a checked `ResourceValue` to the body factory. An escaped handle owns
its invalidatable cell and application-memory authority, not the released T.
`ResourceValue.access` is cold Effectful access: it pins T during the callback
and reports `LibraryDefect.ResourceScopeEnded` after invalidation.
`ResourceAdmission` owns its application environment explicitly: one additional
preadmitted environment cell is retained by acquisition and release, so R is
not destroyed before the registered finalizer finishes. Admission reserves
release controls and metadata without running acquisition. Consuming
`run` enters its recipe; `settle` routes an externally produced raw Exit through
the identical installation/rejected-release engine. Dropping an unused token
refunds its promises and cells. Acquisition graph work and a caller's pending
runner/output controls still require their producer's admission.

Resource and standalone cleanup records use the selected RunFrames cleanup
reserve before business work. The finalizer retains the protected context and
executes with cleanup selected as work, while resource-control records remain
charged to their explicitly selected scope pool. Native readiness is forwarded
to the active closing driver. `resource_frames.mojo` checks work exhaustion with
successful protected release and a zero-capacity cleanup reserve that refuses
before acquisition. Public compiler-derived layout helpers describe concrete
wrapper/control sizes; opaque acquisition/body producers supply their own
demands rather than relying on guessed cell sizes.

`acquire_effect` preserves an already-produced terminal T under late
cancellation and installs its release before publication. Native driver loss
also joins an accepted acquisition and routes successful T through that same
installation path; `acquisition_loss.mojo` checks this using a real coroutine
that returns its resource after receiving cancellation. Cooperatively pending
releases still require their acknowledged loss role; synchronous destruction
cannot await arbitrary external readiness.

`ResourceOwner[T]` is an independent move-only owner. Its explicit `escape`
transfers cleanup authority to `EscapingResourceOwner[T]`. Neither owner claims
asynchronous release from a destructor. The concrete owner's `inspect` and
`close_with` thin roles preserve declared pointee origins without erasure.
A compiler fixture reads and mutates a caller-owned Int through its declared
pointer origin; its invalid neighbor cannot return that pointer with a static
origin. This typed lexical path does not close the erased-scope origin gap.

`ScopedOperation` supplies asynchronous acquire/use/release polling. Its thin
roles share one value/error/resource signature. For composition, use it as the
operation type in `Effect.pending` with an owned capture and the run's R.
`start_effect` admits the graph driver and completion, then Effect admits the
scope operation and its output before acquisition. Successful acquisition
installs ownership before checking cancellation. Late cancellation skips use
and begins release. Release polls under the same context's interruption mask;
observation stays pending until release settles. The cleanup callback consumes
the primary outcome and cleanup error. If cancellation arrives during release
after a successful body, the primary becomes interruption once release settles.
Direct interruption is latched into the polling context and forwarded once to
the active acquisition/use phase when it implements `PendingOperation`.
Release is protected from that forwarding. On driver loss, typed phase hooks
settle accepted work without starting cold acquisition or polling asynchronous
cleanup. A matching terminal acquisition installs its resource and skips use;
its release receives the resource once. Full release outcomes distinguish
successful acknowledgment from cleanup failure. Callback-only states expose
no loss-settlement hook: their destructor and classified loss remain the
fallback, without a claim that asynchronous release completed.
The native cleanup test runs both cases through the checked Effect constructor
and awaits the observer with upstream AsyncRT. Each case verifies one release,
one publication and complete slot retirement.

Stored-capture boundaries apply `require_owned_capture`. The strict default
rejects reflected references and opaque native fields before testing exact
primitive identities. This ordering matters on the pinned compiler, where a
reflected `ref[T]` can compare equal to T. Ordinary structs recurse through
fields. Reviewed owning headers implement the explicitly unsafe
`UnsafeAuditedCapture` hook and recursively check every retained application
payload; owning a slot does not by itself prove its T is safe to erase.
Direct local-pointer captures and nested pointer payloads are rejected.
Unaudited opaque aggregates are rejected rather than presumed owned.

Concrete thin release roles are normalized into reviewed code-only owners;
other stored releases must pass the same capture audit. The owned String
release, invalid borrowed release and valid immediate borrowed inspection have
paired external compiler fixtures. The provided-resource fixture captures a
real SharedSlot-owned atomic counter by move, without waiving the strict gate.

Borrowed pending projection/layer cursors are not globally advertised as owned
captures. Their internal factories and raw-pointer constructor arguments are
explicitly unsafe, and their public composition bridges retain the exact root
recipe/R until the cursor settles or loss handling completes. These internal
pairing obligations do not authorize arbitrary users to erase a borrowed cursor.

`BorrowedEnvironment(input, base)` accepts a reference with the caller's
origin. `input()` returns a read-only reference with that same origin. A scoped
consumer can use `provide_some` to build a fresh environment from it while
preserving the borrow and selecting storage from the original allocation root.

**Outstanding guarantees:** there is no qualified generic comparison between
all origins contained in R and arbitrary capture C. The tested `origin_of(T)`
form is rejected because a type has no memory origin; generic overload fallback
is selected before specialization. Reflection exposes fields, not a general
contained-origin-set query. A typed-anchor design through R remains a proposal,
and general origin-preserving borrowed erased recipes/scopes remain incomplete.
The strict default blocks known escapes instead of silently dropping their
origins; an unsafe audit implementation still bears its stated responsibility.
`ScopeOwner.close` is synchronous. A scope explicitly constructed with
`suspending_releases=True` uses `poll_close` and keeps the same
`ScopeFinalization` through every poll. Subsequent polls after settlement
return ready and preserve the report, even if cancellation arrives later.
`provide_layer` owns this drive automatically. Dynamic scope child registration remains separate from the
lexical provider fiber API. `scope.fork(memory, context, start)` admits a
child using the selected scope memory before invoking `start`. The first
unprotected fork also admits the parent's shared cancellation record in R.
The compiler checks the erased child operation and both possible outcome
types for owned data. A child whose result carries a borrowed pointer fails
at the fork expression.
The parent's cancellation reaches linked descendants when they are polled.
A fork inside a protected region has independent cancellation and can still
notify the enclosing driver when it becomes ready.
Each child can also be interrupted independently. Accepted children
share the enclosing driver's readiness channel when it is enabled. If a
child is waiting during scope close, its readiness can wake the parent driver.
Interrupting that child leaves the parent's cancellation state unchanged.
Use `fiber.poll(context)` inside a pending parent operation to forward the
child's readiness to the enclosing driver. A wake-enabled driver can then
suspend while waiting for the child, with the scope still open.
The scope owns each child even after a `ScopedFiber` is dropped. A fiber can poll or
use the synchronous `join` and `interrupt_and_join` methods to take a terminal
outcome once. Child polling, interruption callbacks and native completion waits use exclusive
cell checkout; no resource-cell lock spans these operations. A busy checkout
records interruption for its next poll. The lexical handle does not promise
concurrent mutable control from multiple aliases. A synchronous join requires
any external work the child awaits
to progress independently. Scope close signals all
children before waiting for them, settles them before starting resource release,
and retains unobserved child failures in its cleanup report. Ordinary child
interruption is a successful cleanup. Synchronous loss settlement uses the
child operation's `settle_driver_loss` hook. An independently running operation
can forward the early signal to its worker through `request_interrupt`, as the
MAX CPU provider does.
`fork_owned` and `_fork_owned_with_context` preadmit a canonical `Deferred`
outcome cell plus its holder before starting the child. `OwnedFiber[Op,E]`
retains the invalidatable child control cell and completion owner without a
parent R or provider reference. Owned polling transfers its outcome once;
`await_exit_shared(context)` returns counted `SharedExit` observation without
copying A or E. Shared observation marks the child observed: scope cleanup then
leaves that canonical outcome with its observers. A shared exit remains usable
after scope closure and after the original fiber handle retires. An unobserved
child failure is instead consumed into scope cleanup; subsequent observation
reports `DeferredError.Consumed`. These distinct modes follow Rust
`Fiber::cleanup_ready` (`fiber.rs:1749`), rather than duplicating a move-only
failure between the report and observer. Outcome inspection uses Deferred's
separate payload gate; it does not hold a resource-cell metadata lock.

Native coroutine frames and AsyncRT bookkeeping retain the async runner's
explicit allocation-accounting limitation. These are open implementation work,
not additional user requirements or accepted exclusions.

Run a fixture from the repository root with the pinned package environment:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -j 3 -I mpkgs/effect mpkgs/effect/tests/scope/composite.mojo
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -j 3 -I mpkgs/effect mpkgs/effect/tests/scope/native_cleanup.mojo
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -j 3 -I mpkgs/effect mpkgs/effect/tests/scope/layer_pending.mojo
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -j 3 -I mpkgs/effect mpkgs/effect/tests/scope/projection_pending.mojo
```

`callback_access.mojo` checks unlocked inspection, active-pin settlement and
synchronous loss reporting. `resource_binding.mojo` checks reusable and single-use
resource admission; `layer_rejected.mojo` checks a close racing legacy
acquisition and pending rejected release. `layer_shared.mojo` checks retained recipes, vertical
composition, fresh construction and reverse cleanup order.

Other runnable cases cover ownership, physical refusal, LIFO errors, invalidated
views, abandonment, ordinary layers, projection and provided resource layers.
`policy.mojo` is a fixture helper rather than a runnable test.
