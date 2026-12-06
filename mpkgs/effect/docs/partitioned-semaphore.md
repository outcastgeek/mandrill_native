# Partitioned semaphores

`PartitionedSemaphore[K, less]` provides a growing sorted key index and cold
Effect recipes; import it from `effect.concurrent.partitioned_effect`.
`PreparedPartitionedSemaphore[K, less]` also supports a fixed caller-provisioned
index; import it from `effect.concurrent.partitioned_semaphore`. The references are
[ordinary Rust](../../../crates/effect/src/partitioned_semaphore.rs) and
[prepared Rust](../../../crates/effect/src/prepared_partitioned_semaphore.rs).

Each key selects an independent weighted FIFO semaphore. Requests sharing a key
share its queue; another key can progress independently. `K` may be move-only.
The `less: def(K, K) thin -> Bool` witness borrows both arguments and must define
a strict total order. Lookup, insertion and comparison run under the index gate.
Equivalent keys select the existing entry; the unused candidate is destroyed
after unlocking. No key cloning, hashing, TTL or background eviction is required.

`PartitionedSemaphore.new(memory, capacity)` starts with an empty index and
retains the application's selected memory authority. It has no upfront key or
waiter quota. Each absent key creates `Semaphore.full(memory, capacity)` and
admits index storage through the same root. Ordinary waiter records also use
that root. Index growth admits both replacement entries and matching retirement
scratch before moving any indexed key. Physical allocation or owner-retention
refusal preserves the existing entries and returns the candidate key.

For fixed prepared storage, prepare `SemaphoreMemory` with the selected positive per-partition capacity,
instance count and waiter count per instance. Then call
`PreparedPartitionedSemaphore[K, less].prepare(state_memory, index_memory,
inventory^, capacity, partitions)`. State, entries, retirement scratch and each
partition's waiter inventory use application-selected prepared storage. The
inventory capacity must match `capacity`; its physical instance supply can
refuse checkout even while an index position remains available.

`state_layout()` describes the shared index cell. Provision `index_memory` for
two allocations of `index_storage_bytes(partitions)` at `index_alignment()`:
one holds live entries and one holds the retirement batch. `storage_bytes`
checks the combined state, two entry buffers and semaphore inventory demand.
Buffer lease rounding follows the selected allocator's policy; include that
policy when provisioning physical storage. Prepared insertion never grows the
buffers, and neither mode allocates during retirement. Prepared per-partition
waiter storage is independent, and an immediate permit
grant needs no queued waiter slot.

`partition(key^)` returns `Outcome[Semaphore, PartitionRefusal[K]]`.
On refusal, `.error` retains the semaphore error and original physical memory
reason where applicable; consuming `.take_key()` returns the original key.
Insertion moves the key only after instance checkout and owner retention
succeed. `try_clone()` shares the index; `capacity()` reports per-partition
permit capacity and `partition_count()` reports currently indexed entries.

Use `PartitionedSemaphore.from_prepared(engine)` to retain an existing prepared
index. `make[R](capacity, construction)` creates a reusable cold Effect that
constructs a fresh ordinary index through `R.memory()` on each execution.
An explicit `make[R, provision]` callback can instead select prepared storage.
That callback receives capacity and `mut R`, returning an
`Outcome[PreparedPartitionedSemaphore[K, less], SemaphoreError]`; it selects
fresh storage through the executing environment. `construction` owns recipe
captures, while the provision callback selects the index and waiter storage.

`acquire[R](key^, count, construction)` moves a key into a physically admitted
shared cell. The first started valid request consumes it; later starts of the
same recipe report `SemaphoreError.PartitionKeyConsumed`. Consumption happens
before partition selection, so a closed index or refused partition still
consumes that request's key. `acquire_with[R, factory](count, construction)`
instead invokes `factory(mut R) -> Outcome[K, SemaphoreError]` for a fresh key
on every started valid request. Both return an
`Effect[SemaphorePermit, SemaphoreError, R]`.

`PositiveWeight` validates positivity when created. A request above the
partition capacity fails lazily at execution, before taking the once key,
calling the factory or changing the index. Queued acquisition, cancellation,
permit release and native wake delivery use the shared semaphore engine
described in [semaphore.md](semaphore.md).

`prune_idle_now()` removes a sorted snapshot only when the indexed semaphore is
its sole state owner, all permits are available and no waiter remains. A
separately retained semaphore, semaphore recipe, acquisition or issued permit
prevents retirement. Releasing every such owner allows a later explicit prune
to reclaim ordinary partition storage or return a prepared instance to its
pool. Retaining the partitioned index alone
does not pin each individual partition.

`close_now()` marks the index closed and detaches its sorted snapshot. It closes
each detached semaphore and wakes queued requests to observe `Closed`. Issued
permits remain valid and refund once on release or destruction. The first close
returns true; subsequent closes return false. Ordinary `prune_idle[R]` and
`close[R]` wrap these operations as cold Effects using construction storage.

Prune and close share one previously admitted retirement batch. Prepared
construction supplies it; ordinary index growth replaces it alongside the live
entry buffer. They check
that it is available, empty and large enough before changing the index; an
active drain reports `MemoryError.Busy`; ordinary growth also refuses while
that batch is unavailable. Empty prune returns zero and an
already-closed index returns false without acquiring the batch. Snapshot moves
occur under the gate; key destruction, semaphore closure and wakes occur after
unlocking. The empty batch is restored with the same physical backing. Mojo
destructors and `Semaphore.close_now` are nonraising, so this path does not
reserve Rust unwind diagnostics or introduce a recoverable destructor-error
channel.
