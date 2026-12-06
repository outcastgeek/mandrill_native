# Prepared queue capacity

`PreparedQueue[T].prepare(plan, logical, capacity)` carves queue storage from the
application's existing `MemoryPlan`. Import `PreparedQueueCapacity` from
`effect.concurrent.queue.capacity` to load the preparation extension. Preparation
returns `MemoryError` on actual layout, partition or owner refusal; it creates no
replacement allocator, runtime or native backing block.

`PreparedQueueCapacity(payloads, producers, takers)` accepts nonnegative counts,
including zero. Payloads include items that escaped the queue and still own
their prepared cells. Producer and taker admissions have independent physical
regions. A native receiver retains one taker cell across successful pulls.
Logical unbounded capacity still obeys the physical payload region; bounded
capacity limits buffered items; rendezvous buffers no items.

`PreparedQueue[T].demand(logical, capacity)` derives actual state, payload,
producer/taker, notification and context-control partition charges. It excludes
the enclosing plan's root metadata, initial alignment padding, and allocations
owned by T. Intrusive payload/waiter links replace separate Rust buffer/waiting
indexes. Each producer/taker has one `_Waiting` cell. The notification region has
`2 × (producers + takers + 1)` cells sized for the larger of the actual notice
and native wake record: one notice and one readiness owner per operation, plus
one transient/retirement margin. Shared owner metadata is included by the normal
physical partition layout.

The selected context-control region has `3 × (producers + takers + 1)` cells
sized for canonical cancellation state and forwarding records. The bound comes
from current `RunContext.try_capture`: at most one new cancellation state and
two forwarding registrations per snapshot; other execution authorities are
retained. A source context may itself retain a newly published cancellation
token after its queue operation ends. Such still-live owners continue charging
the real selected control region, and further capture can refuse normally.

Native admission methods select the retained producer/taker capability. Existing
explicit-memory methods on a prepared queue require matching selected backing;
spare memory elsewhere cannot bypass its physical limits. Legacy low-level
constructors still accept explicit operation storage.

The demand also reports Rust's offer/take/shutdown diagnostic margins and two
shutdown cleanup carriers. These describe the reference cleanup bounds. They
are not phantom Mojo panic-array allocations: the current nonraising
notification/destruction representation retires detached owning notice/payload
chains outside the gate, requiring no separate shutdown scratch allocation.
Rust panic-unwind collection and Mojo's nonraising roles remain distinct;
represented byte demand measures only the actual selected Mojo records.

Validate and derive demand before preparing the rest of the application. As
with existing `MemoryPlan` users, late preparation failure does not undo already
carved partition charges. Seal the plan after successful preparation.

`tests/queue/prepared_capacity.mojo` is source coverage for exact carved demand,
escaped-item refusal/retry, independent producer/taker limits, zero/invalid and
overflow inputs, retained queue ownership and unused sibling capacity. It has
not been compiled or executed in this workstream. Native wake progress,
shutdown cleanup qualification and upstream runtime allocations remain separate
verification boundaries under the existing execution gate.
