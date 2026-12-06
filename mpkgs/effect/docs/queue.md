# FIFO queues through Effect

`AsyncQueue[T]` owns a FIFO and exposes lazy `Effect[A,QueueError,R]`
operations. `AsyncQueue.new(memory,capacity)` constructs a queue using selected
physical backing; `AsyncQueue.make[R](construction,capacity)` creates a fresh
queue when its Effect runs. `make` admits output before creating queue state.
Direct `new` can raise `MemoryError`; the lazy form retains its construction
policy and returns typed failure through Effect.

An `AsyncQueue` operation retains that particular queue. Supply an
`EffectConstruction[QueueError,R]` descriptor to choose recipe storage and its
capacity policy. Execution obtains operation cells from the actual run context
and R. Its methods are:

| Method | Behavior |
| --- | --- |
| `offer[R](construction,value^)` | Own one candidate and claim it on its first started run. A later run reports `QueueOfferConsumed`. |
| `offer_with[R](construction,factory^)` | Produce a fresh candidate per started execution using an owned reusable factory. |
| `offer_cloned[R](construction,value^)` | Explicitly copy a stored Copyable candidate for each execution. |
| `take[R](construction)` | Transfer T out of the next FIFO item and return its backing cell. |
| `size[R](construction)` | Observe buffered items when the Effect runs. Waiting offers and takers are not buffered items. |
| `shutdown[R](construction,mode)` | Close the queue and settle waiting operations. Drain preserves committed buffered items; discard retires them. |

`QueueCapacity.bounded(BoundedQueueCapacity(n))` requires n greater than zero.
`QueueCapacity.rendezvous` transfers directly between an offer and a take.
`QueueCapacity.unbounded` has no logical count limit; selected physical storage
can still refuse admission. There is no hidden growable payload pool.

Use `PreparedQueue[T]` when a returned item's backing ownership matters.
`take` produces `PreparedQueueItem[T]`; `value()` borrows T while retaining its
cell, and `into_inner()` moves T out and returns the cell immediately. Holding an
item can therefore exhaust physical payload storage even when buffered size is
zero. Releasing that owner permits retry.

For a reusable program that selects its queue from each execution's R, implement
`HasQueue`: `queue()` supplies the prepared FIFO, `queue_operations()` its default
operation region, and `memory()` the invocation region. These free functions
accept the selected construction descriptor:

| Function | Successful value |
| --- | --- |
| `offer_effect[R](factory,construction)` | None; the thin factory runs only after admission and the initial cancellation check. |
| `offer_captured_effect[R](factory^,construction)` | None; an owned affine factory is claimed after physical admission. Reuse reports `QueueOfferConsumed`. |
| `take_effect[R](construction)` | `PreparedQueueItem[R.Item]`. |
| `size_effect[R](construction)` | Current buffered count. |
| `shutdown_effect[R](mode,construction)` | None after closing the selected queue. |

The existing `PreparedMemory` plus static `on_memory` forms of offer, captured
offer and take remain available. For a queue built with the explicit-memory
constructors, the run-context work selection supplies operation cells, falling
back to `queue_operations()`. A queue built with `PreparedQueue.prepare` instead
uses its retained producer/taker banks; an unrelated explicit operation bank is
rejected. Queue state and payload cells stay with their selected backing.

`PreparedQueue.demand(logical,capacity)` computes checked demand for
`PreparedQueueCapacity(payloads,producers,takers)`. `PreparedQueue.prepare(plan,
logical,capacity)` carves separate state, payload, producer, taker, notification
and cancellation-control regions from the supplied `MemoryPlan`. Counts may be
zero. Escaped item owners still charge payload capacity; producer and taker
limits are independent. Demand describes actual Mojo records and excludes the
enclosing plan metadata and application payload pointees. See
[prepared capacity](prepared-queue-capacity.md) for the exact accounting and
diagnostic margins.

The prepared APIs expose distinct admission and execution phases:

| Entry | Ownership and outcome |
| --- | --- |
| `reserve_offer(operations)` / `reserve_native_offer()` then `reservation.start(factory^)` | Admit an unstarted offer before installing the factory. Native reservation selects the retained producer capability and raises MemoryError on refusal. Dropping it releases its records. |
| `offer_native(factory^[,operations])` | Return `QueueOfferRejection[F]` on admission failure; `into_parts()` recovers the error and original uninvoked factory. The no-operation-argument form uses retained prepared capabilities. |
| `offer_with_context(context,factory^,operations)` | Bind actual cancellation/readiness controls before accepting F; rejection returns F and leaves the borrowed context with the caller. |
| `offer_try_with_context(context,factory^,operations)` | Accept a `raises Defect` factory and preserve its typed defect in `FailureReason[QueueError]`. |
| `take(operations)` / `take_native()` | Admit a move-only pending take; first poll binds its context before publishing a waiting registration. Native form selects retained prepared taker capability. |
| `take_with_context(context[,operations])` | Bind and retain the caller's cancellation/readiness controls before returning the unpublished take. Refusal raises QueueError while the context stays borrowed by the caller. The no-operation-argument form selects retained taker capability. |
| `native_receiver(queue)` | Retain one prepared taker and readiness owner for repeated pulls without new per-pull waiter allocation. |

Offer, captured-offer, fallible-offer and take operations support
`await_in(readiness_memory)`. This nonraising call returns an origin-bound await
descriptor borrowing the operation through settlement; awaiting it returns
`Outcome` as data. Ordinary operations use `QueueError`; fallible offers
use the full `FailureReason[QueueError]`, preserving factory defects and runtime
refusals separately. A real readiness-admission refusal leaves an unstarted
factory cold. The adapters await the admitted wake channel after a pending poll;
they do not busy-poll or install a runtime.

`PreparedQueueReceiver.poll_take(context)` returns an optional typed outcome and
can raise `MemoryError` for receiver lifecycle/admission. Its native `take()`
returns an origin-bound descriptor; awaiting it yields a typed outcome.
Successful pulls rearm its existing take only after
previous notification aliases retire. A failed pull terminates the receiver;
later manual pulls report Closed. An escaped item remains valid after its
receiver or queue is released.

`shutdown_checked(mode)` reports competing prepared shutdown custody as
`MemoryError.Busy` before mutation, otherwise returns a full settled Exit.
`shutdown_now(mode)` is the nonraising compatibility form; a genuinely competing
shutdown can leave state unchanged. `shutdown_effect` uses the checked path and
preserves its Busy/capacity refusal through the full Effect reason. Ordinary
`AsyncQueue.shutdown` uses its ordinary close path,
so a concurrent Discard can still detach buffered work during another Drain's
outside-gate retirement. `rearm_quiescent()` requires a sole, closed, drained
root with no pending registration or shutdown custody; escaped item cells alone
do not prevent reopening.

Shutdown is an expected `QueueError`. Interruption, driver loss, repeated affine
offer and physical refusal retain their distinct internal channels until the
runner's failure policy classifies them. Physical refusal preserves the complete
original `MemoryError`. Cancellation withdraws uncommitted registrations and
retires their candidates; a completed transfer keeps its commit. A pre-start
cancelled run leaves an affine offer unclaimed.
For affine Effect offers, queue records and real cancellation/readiness controls
are admitted before the shared factory claim. Refusal before that claim leaves
the recipe reusable. Peer matching also checks stored cancellation before
committing a transfer; an owner need not poll again for its cancellation to be
observed. A factory that requests cancellation is checked again under the queue
gate before committing its value. Notifications and payload retirement occur
after releasing that gate.

The existing preclosed-factory suppression is preserved: an already closed
queue does not invoke an offer factory. The current Rust ordinary/prepared
factory bodies can invoke it before closure admission, so this ordering is an
explicit behavior difference. Mojo's typed `raises Defect` factory is supported;
Rust's panic/unwind aggregation is not a claim about recovery from Mojo aborts
or nonraising destructor traps.

The [ticket intake example](../examples/queue_intake.mojo) offers one ticket,
observes size, closes intake with Drain, and consumes the already accepted
ticket through the same R-selected queue. Focused ownership and cancellation
sources live in `tests/queue/`. This documentation describes source behavior;
the [Queue evidence index](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/queue-reconciliation/README.md)
maps the integrated bodies to those consumers. Compiler acceptance and runtime
verification are recorded separately by the parent. The native await, fallible
native await and receiver source consumers have accepted object compilations;
prepared-capacity and contextual-cancellation consumers also compile. Fresh
package and artifact-consumer checks remain pending, and no runtime execution
result is claimed here.
