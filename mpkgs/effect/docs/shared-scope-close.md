# Shared scope close

`SharedScope[E]` handles refer to one scope generation. Cloning a handle retains
its metadata; it does not create a second resource lifetime or transfer the
lexical `ScopeOwner[E]`'s cleanup report.

Import close operations from `effect.scope.shared`. `scope.close[R, on_memory]`
constructs a cold `Effect[ScopeCloseStatus, E, R]`; `R` supplies `HasMemory`.
`scope.closed_effect[R, on_memory]` observes settlement without starting close.
For explicit pending-operation integration, use `scope.close_operation(memory)`
or `scope.closed_wait(memory)`. `scope.closed()` is a synchronous status query.

| Operation | Starts cleanup | Consumes cleanup errors |
|---|---|---|
| `close`, `close_operation` when first polled | Claims close if still open | No; returns `Clean` or `Failed` |
| `closed_effect`, `closed_wait`, `closed` | No | No |
| Enclosing scoped owner | Claims or joins the same close | Takes the canonical report once |

## Admission and start

Constructing an Effect does not close the scope. Its operation factory admits
the waiter and native driver controls using the invocation's selected work
memory. Direct `close_operation(memory)` performs that admission immediately,
and raises `MemoryError` if it cannot reserve the required storage. Refusal
leaves the scope open. Effect construction and operation-admission failures
follow the supplied memory-error policy.

The helper prepares a standard native task before publishing close. That task
waits on its start notification. Preparing or dropping a cold close operation
does not invoke releases. On the first poll, the operation captures a protected
cleanup context before attempting the irreversible open-to-closing transition.
The first claimant installs the canonical primary outcome and activates its
driver. Later closers join that same settlement; they do not replace the
primary or run another cleanup batch.

Low-level `begin_close(primary)` and `poll_close(context)` support an explicit
drain owner. A caller using that pair remains responsible for driving or
settling the drain; a subsequently created close operation observes the close
already claimed by that caller.

## Settlement, ownership, and wakeups

The close driver reuses the generic `_ServiceDriver` in
[`runtime/service_driver.mojo`](../effect/runtime/service_driver.mojo).
[`scope/close_driver.mojo`](../effect/scope/close_driver.mojo) supplies its scope
state and poll callback. It retains the exact metadata generation and an owned
protected context, rather than retaining a borrowed `R` address. Finalizer
records retain their cleanup context and capture or resource storage; the
enclosing graph retains any environment required by a graph-backed release
until that release cursor retires.

Accepted children are interrupted and settled before ordinary releases.
Releases drain in LIFO order. A pending release remains owned and blocks the
closed status until it settles or acknowledges driver loss. Cleanup failure is
retained in the canonical `ScopeFinalization[E]`; it does not stop later cleanup.
The enclosing owner merges that affine report into its terminal outcome, so
move-only errors need no clone and cannot be taken by ordinary close observers.

Metadata gates cover claims, list ownership transfers, report publication and
waiter registration. Release callbacks, child polls, loss callbacks, resource
retirement and notifications execute after the gate is released. A competing
poll cannot take a busy drain's report. A loss request received while busy is
latched and handled by the active publisher before it returns the drain.

The native driver awaits the pending operation's readiness channel when armed;
otherwise it yields through the standard runtime queue. `ScopeCloseOperation`
does not sleep and repoll cleanup in its destructor. Closed status is persisted
before close observers are notified. Waiter unlink and notification extraction
share the metadata gate; notifications and coroutine scheduling occur after
unlock. Dropping an observer removes its observation and does not close or
cancel the scope.

## Cancellation and loss

A direct close operation checks interruption before claiming close. Once close
starts, cooperative interruption cannot replace the canonical outcome or skip
cleanup. The Effect-returning close API uses its uninterruptible wrapper.

Losing the winning close operation requests driver loss, wakes the native
driver, and joins it before releasing its controls. Pending releases use their
own loss-settlement role; an operation without one records
`ScopeCloseDriverDropped`. Losing a joining closer leaves the canonical driver
with its existing owner. Dropping an open lexical owner invalidates its owned
resources and publishes `ScopeOwnerDropped`; abandonment does not execute
asynchronous release factories.

Effect-owned waiter, control, payload, wake and inline Task storage use selected
`PreparedMemory`. Compiler coroutine frames and AsyncRT internals retain their
upstream allocation boundary. This adapter does not establish that those
allocations route through `R`.

The reference behavior is implemented in current Rust
[`scope.rs`](../../../crates/effect/src/scope.rs),
[`scope/link.rs`](../../../crates/effect/src/scope/link.rs), and
[`scope/prepared/closed.rs`](../../../crates/effect/src/scope/prepared/closed.rs).
The Mojo ownership paths are in
[`scope/shared.mojo`](../effect/scope/shared.mojo) and
[`scope/owner.mojo`](../effect/scope/owner.mojo). This guide describes source
behavior; runtime verification remains deferred under the implementation gate.
