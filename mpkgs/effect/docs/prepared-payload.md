# Prepared immutable payload ownership

The reference is the current public payload types, `Owner` retirement and
`PublishedLinks` in `crates/effect/src/prepared_payload.rs` at revision
`41818eeb0383b601f06a63f1ebec79febf1f88c9`. Mojo exposes the reusable ownership
boundary through `effect.memory.payload`, using the existing SlotPool/SharedSlot
machinery rather than another fanout allocator.

`PreparedPayloadPool[T].prepare(plan,count)` prepares a finite inventory of empty
inline cells. The Region overload consumes caller-selected preparing storage.
Zero count represents an empty inventory. `layout` derives the actual cell's
publication flag and optional T layout. `storage_bytes(count,alignment)` includes
the typed pool partition's metadata, aligned cells and padding; surrounding plan
storage and memory separately owned by T are additional. The byte size of an
owning T handle is not its transitive allocation demand. `try_clone` retains the
same pool and `usage` reports that physical inventory.

`reserve()` checks out a physical cell and returns one affine
`PreparedPayloadReservation[T]` before the application constructs its candidate.
Its `try_link()` preclaims an actual counted `PreparedPayloadLink[T]`. Prepare all
required fanout owners before constructing or committing the candidate: each
retain can refuse with MemoryError without changing the original writer/link.
The link has no payload-reading method while unpublished.

`reservation.publish(value)` consumes the sole writer. It initializes inline T
and Release-publishes readiness before returning `PreparedPayloadView[T]`.
Successful publication transfers the writer's existing owner directly into that
view, with no extra retain or allocation after candidate construction. An
already-published invariant failure returns `(reservation, original_value)` in
the Outcome failure arm; it does not overwrite the stored value or discard the
candidate. The safe affine path cannot publish the same reservation twice.

`link.into_view()` uses Acquire publication and transfers that same owner into a
readable view. If unpublished, its Outcome returns the unchanged link so the
caller can retain it for later publication or rollback. `view.value()` borrows
T immutably with the exact view owner's origin. `try_clone` retains that cell
fallibly; `same_payload` compares pool header, cell index and live generation.
There is no mutable payload view or extraction API. Capture audits recursively
check T and the retained closed owner representation; explicitly unsafe raw
bridges must preserve the writer/publication invariant and exact typed owner.
They do not convert fabricated pointers or incorrect ownership claims into safe
payloads.

The final logical payload owner atomically converts its shared slot into an
exclusive lease using existing `SharedSlot.into_last`. It clears publication
before moving T out. User destruction then runs outside metadata gates while
the exclusive lease still pins the physical cell. Only after destruction
finishes can that cell return to the pool. Thus reentrant allocation from T's
destructor cannot reuse the cell being retired. Other releases decrement their
own counted reference without destroying a payload still retained by a view,
link or writer. An unpublished reservation/link set likewise returns an empty
cell only after its final owner retires.

`validate_payload_links(view,links,count)` checks the complete requested prefix
of `PreparedValues[PreparedPayloadLink[T]]` before changing any links. Invalid
range or a different payload/generation raises UnsupportedRunContract and leaves
the vector unchanged. On success, `PublishedLinks[T,origin]` exclusively borrows
that exact vector. Each `next()` removes one checked link in order and transfers
its existing owner into a view, without a subsequent retain or allocation. Its
length reports the remaining checked prefix. Dropping the proof leaves unread
links in the original vector; returned views retain their cells independently.
The exclusive origin prevents replacing checked links while that proof is live.

This is a distinct generic prepared payload facility. The existing PubSub
`PayloadView` is not treated as a substitute merely because its name or shape is
similar; nominal API reconciliation and the remaining crate surface stay under
RV16/RV20.

Current qualification is source and compile-only work. Runtime tests, examples
and probes remain deferred by the whole-plan gate. Compiler checks can establish
concrete generic consumers and intended borrow/API rejections, but cannot prove
runtime publication ordering, exact destruction counts, reentrant cell reuse,
owner-limit recovery or allocator provenance.
