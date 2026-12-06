# Transactional publications

`TxPubSub[T]` retains an ordered publication log in a `TxRef` belonging to its
`TransactionDomain`. `publish` returns a `Transaction`; its proposed state is
visible to subscribers only after the domain commits it. Evaluating a journal
and abandoning it publishes nothing. Several publications in one transaction
share that journal and become visible together after commit.

`T` must carry the existing immutable `TxValue` evidence. Publication payloads
use `PreparedTxValue[T]`, the owning immutable alias corresponding to the
reference implementation's shared payload. No `Copyable` requirement is imposed
on the application value. The caller supplies the domain, positive retention
capacity, overflow policy and selected snapshot memory:

```mojo
var source = TxPubSub[Int].new(
    domain, 2, TxPubSubOverflow.DropOldest, snapshots
)
var publication = source.publish(value, construction)
```

`new` uses the domain's actual `reference` path; it works with the ordinary
`TransactionDomain.new` mode and the prepared domain's admitted storage. The
existing `prepare(domain, snapshots, capacity, overflow)` spelling remains
available. All metadata, snapshots and subscriber cursors retain their selected
memory owners; there is no default allocator or separate publication scheduler.

## Retention and cursors

`Reject` returns `TxPubSubError.Full` when the channel's retained log is full.
`DropOldest` removes its oldest retained publication to admit the new one.
Reading or disposing a subscriber does not remove entries from that retained
log. A successful transaction returns `TxPublishReceipt` with its positive
sequence and whether this publication dropped the oldest entry. Results from
the low-level journal/evaluation helpers are speculative until that journal
commits; the normal atomic transaction entry point performs that commit.

`subscribe` begins after the last sequence committed when subscription is
created. `subscription_after(after, memory)` begins after the supplied cursor
and can consume still-retained entries. Independent subscriptions have
independent cursors; `try_clone` aliases the same subscription cursor and
lifecycle state.

When a cursor falls behind retention, its next operation returns
`TxPubSubError.Lagged` and the positive `first_available` sequence. The cursor
moves to immediately before that sequence, so a subsequent next operation can
resume from the retained entry. The remaining closed error cases are `Full`,
`SequenceExhausted`, `MissingCell`, `Cancelled` and `Disposed`. Physical memory
refusals remain framework refusal causes rather than a fabricated pub/sub
error case.

`dispose()` returns true for the first disposal and false thereafter. It wakes
pending reads through the existing subscription/domain waiter mechanism.
Cancellation produces the reference's typed `Cancelled` result; disposal
produces `Disposed`.

## Scoped stream

`source.stream(construction, cleanup)` returns the existing
`Stream[Tuple[UInt64, PreparedTxValue[T]], TxPubSubError, R]`. Opening it acquires a
subscription in the supplied scope. Each pull delegates to the same committed
subscription operation and returns one sequence/payload pair. Scope release
or explicit reader close disposes that subscription; the adapter adds no
scheduler or alternate transaction journal.

The permanent consumer is `tests/transactional/pub_sub.mojo`. Its source contains
ordinary-domain stream open/publish/commit/pull/close, abandoned-journal
invisibility, independent subscribers and shared aliases, reject/drop-oldest
behavior, lag recovery, cancellation, and pending-read disposal assertions.
It compiled and linked at `-O1` (final proof PASS53117). These assertions have
not been executed: test, example and emitted-binary execution remains deferred
across the whole implementation goal.
