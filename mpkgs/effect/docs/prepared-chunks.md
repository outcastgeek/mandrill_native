# Prepared batches and pool reuse

The reference is the current `crates/effect/src/stream/prepared.rs`, particularly
its prepared chunk owners, iterator source and rechunk adapter, at revision
`41818eeb0383b601f06a63f1ebec79febf1f88c9`. Mojo exposes the owning batch path under
`effect.stream.prepared_chunks` and bridges it to the existing singleton stream
protocol; it does not add a runtime or executor.

`PreparedChunkPool[A].prepare(plan, batches, items)` prepares a finite batch
inventory and every batch's fixed-capacity element backing. Both counts must be
positive. `storage_bytes(batches, items, alignment)` derives physical control
and payload storage from the compiler's A layout and checked arithmetic; it
includes the selected prepared-memory bookkeeping. It does not infer backing
owned separately by individual A values or a callback's working set. The Region
overload consumes selected pool cells and accepts separate payload storage;
its caller supplies disjoint regions. `try_clone` shares the same inventory.

Raw constructors are explicitly unsafe bridges: `unsafe_slots` must contain
empty batches with positive capacity and noncompeting prepared buffers;
`unsafe_values` transfers one exclusive positive-capacity checkout with no
competing views. Those caller promises are not compiler-validated. Normal
`prepare` and `try_checkout` establish the pool invariants without asking callers
to assemble raw storage.

`try_checkout` acquires one empty `PreparedChunkValues[A]` or raises its actual
physical `MemoryError`. Retaining a batch keeps that pool slot occupied even if
the source and original pool handle are gone. Its `capacity`, length and
`is_empty` report the admitted element inventory. `try_push(value)` transfers A
on success and returns None; when full it returns the original A in Some and
leaves initialized contents unchanged. `pop_front` transfers one item in order.

`as_span` and `mutable_span` borrow the batch's initialized elements with an
origin tied to that owner. A span does not extend its owner's lifetime or
transfer its slot. `take_items` creates an origin-bound borrowed drain: dropping
a partially consumed drain retires its unread items, while the empty batch
continues holding its physical pool slot. `into_iter` instead transfers the
batch to `PreparedChunkIntoIter`; the owned iterator retains backing through
iteration and drops unread items before returning its slot. Exhausting either
iterator does not itself drop the retaining owner. Dropping a batch clears all
initialized values before the slot becomes reusable.

`PreparedChunk[A]` distinguishes `Values(batch)` from `End`. A checked-out empty
Values batch is not End. `take_values` consumes the chunk and transfers that
same batch, returning None only for End. `PreparedBatchPull` supplies serial
`poll_chunk`, protected settlement through `poll_close`, and interruption over
the caller's RunContext. Sources retain their own selected service and storage
handles through accepted work.

`PreparedBatchIterator` checks out its destination before invoking its owned
iterator's `next`. A refused destination maps through its caller's capacity
mapper and leaves iteration unchanged for retry. It remembers exhaustion, so
later End observations require no checkout. It fills one batch up to its actual
item capacity, preserving source order.

`RechunkPreparedBatches` obtains a destination before touching upstream or a
retained remainder. If upstream is pending, that output stays admitted across
polls. A full source batch can outlive the pull that supplied it: rechunk moves
the prefix fitting the destination and retains the remainder without pulling
another upstream batch. Published output and pending input own independent
slots; holding outputs can exhaust the destination pool without advancing the
remainder. End releases an unused output. Close retires retained output and
remainder and forwards source close; the upstream source continues owning its
own accepted work until settlement.

`FlattenPreparedBatches` adapts a batch source to `PreparedStreamPull`. It retains
one batch and moves its items one at a time before requesting another chunk.
Empty Values yields pending progress rather than successful end. Interruption
and close forward to the owned batch source; close first drops unread downstream
items and their batch owner, then polls upstream settlement. It does not infer
that a transferred downstream item is still owned by the source.

This slice supplies missing batch types, physical pool capacity/reuse and the
iterator/rechunk bridge. It does not establish full prepared-map parity or close
all stream-family reconciliation. Current qualification is source and
compile-only work; runtime tests, examples and probes remain deferred by the
whole-plan gate. Compiler checks establish instantiated types and intended borrow
rejections, not runtime drop counts, retry progress or allocation routing.
