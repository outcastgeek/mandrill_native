# Physical storage

`effect.memory.PreparedMemory` owns one aligned slab. Its fallible constructor
uses the pinned Mojo stdlib `_malloc` provider once; nullable refusal returns
the small `MemoryError` value. `_free` supplies the matching deallocation.
The public stdlib `alloc` aborts on null, so the fallible contract uses this
narrow internal adapter on Mojo 1.3.0.dev2026120405.
Control, slot records, alignment padding and payload cells occupy that block.
`usage().committed` is the exact allocator-requested byte count, rather than RSS
or a claim about the allocator's internal rounding. This backing provider
is selected by Mojo for the target. Host tests exercise macOS; the Windows
x86-64 path compiles to LLVM but has not been executed.

```mojo
var memory = PreparedMemory(4, slot_bytes=256, alignment=64)
var reservation = memory.reserve[Receipt]()
# Admission succeeds before receipt construction starts.
var receipt = reservation^.initialize(make_receipt())
```

`reserve[T]()` checks closure, policy, type size, alignment and actual cell
availability before publishing ownership. It performs no system allocation.
The intrusive free list makes fixed-cell admission and return constant time.
Dropping a reservation returns an uninitialized cell. `initialize` consumes its
reservation, moves T into stable storage and installs T's matching destructor.
T must implement `Movable & Deinitable`; copying T is unnecessary.

`SlotLease[T].value()` borrows the value with the lease's origin. Moving the
lease preserves the payload's address. Consuming `share()` changes it to an
immutable `SharedSlot[T]`; `try_clone()` fallibly retains the same cell.
`owner_limit` bounds slab handles, including the memory owner and reservations.
Each shared alias retains the slab. The last alias destroys T exactly once and
returns the cell. The standard library `BlockingSpinLock` serializes metadata and owner counts
across threads. Its state occupies the charged header. The returning cell stays unavailable while its destructor executes
outside that gate, allowing reentrant destruction without reusing live storage.

`close()` closes admission through every handle of the same slab. Previously
admitted reservations and live outputs remain valid. An output can survive the
producer's memory handle. `try_clone()` on PreparedMemory retains that exact
allocation authority for a service projection; `same_backing` compares live
owners. `identity()` is only meaningful during ownership and can be reused
by a later allocation after retirement.

With `bounded=False`, `seal()` rejects new raw reservations. Already admitted
reservations can still initialize. The default bounded policy also admits
runtime allocations from the existing slab. `allocate_bytes(size, alignment)`
reserves enough contiguous cells, zeroes the requested payload and returns a
`BufferLease`. `get` and `set` validate ranges; `fill` cannot grow the buffer.
Cell rounding and fragmentation consume physical capacity: a request can fail
when free cells exist but no sufficiently long contiguous span exists.

`usage()` takes a synchronized snapshot. `active` counts checked-out physical
allocations, independent of alias count; `active_payload` counts their requested
bytes. `active_backing` counts complete occupied aligned cells.
`retained_payload` and `retained_backing` count the shared subset, rather than
additional allocations. Peak values count the corresponding maximum occupancy.
`metadata` includes the slab control, every slot record and the leading padding;
it is already part of `committed`. Idle prepared values in a SlotPool remain
initialized even when checkout occupancy is zero. `attempts` counts cell-admission calls. `refusals` counts refused admissions
and owner-retention operations. `rejected(MemoryError.NoSlot)` returns a
saturating count for the selected refusal reason. Startup failure has no live
reporting owner; its typed error itself is the bounded diagnostic.

# Typed prepared pools and regions

`SlotPool[T](count, factory)` calls its factory during preparation. To use one-budget storage, consume a typed region
with `region^.prepare_pool[T](factory)`; it initializes the existing cells and
obtains no second block. Its
`try_checkout()` reuses an existing value without invoking the factory. The
exclusive `PoolLease[T]` returns that initialized value for reuse on retirement.
It offers a borrow and sharing, rather than moving T out. Closing a SlotPool
retires idle T outside its metadata gate; live values remain valid until their
final checkout returns, then retire instead of becoming reusable. Repeated close
is safe. A failed preparation
destroys completed values in reverse initialization order. Factory callbacks
can have their own storage behavior; the handle layout does not bound that
transitive demand.

`Region[Tag]` independently owns a slab and requires `RegionKey[Tag]` to select
it. A key with another tag is a compile error. This API gives typed independent
regions. For a single application budget, prepare regions through MemoryPlan
as described below.

# One application budget and preparation phases

```mojo
var plan = MemoryPlan(32768, alignment=64)
var work = plan.partition(Partition[Work](8, slot_bytes=256))
var control = plan.partition(Partition[Control](2, slot_bytes=256))
var execution = plan^.seal()
var output = work.select(RegionKey[Work]()).reserve[Receipt]().initialize(receipt^)
```

The default `MemoryPlan` initializer owns one native block of the requested
total byte size.
The budget includes root control, child control and records, alignment padding
and every payload cell. `partition` derives and checks the complete physical
layout before advancing the preparation cursor. A refusal leaves that cursor
and existing partitions intact. Every returned `Region[Tag]` is a disjoint view
inside this block. Its child header retains the root, so outputs preserve the
root after the producer and plan handles retire. Creating a partition performs
no additional system allocation.

`plan^.seal()` consumes preparation authority and returns `SealedPlan`, which
has no partition constructor. It also seals every admitted child region.
A bounded region may continue allocating from its existing physical cells;
a prepared-only region refuses fresh allocation. `Region.finish()` separately
consumes a preparing region into `SealedRegion[Tag]`. The older slab-level
`seal()` method remains available for existing consumers. `execution.close()`
closes all partitions without invalidating existing outputs.
The typed sealed constructors also consume a `MemoryPlan` or matching
`Region[Tag]` and perform the seal. The compiler rejects a raw slab as either
constructor's input.

`report()` partitions the complete root budget into `root_control`,
`partition_storage`, alignment `padding`, and `unassigned`. Those four fields
sum to `committed`. `padding` includes the alignment after the root header
and between partitions. `native_blocks` counts native backing blocks owned
by this plan. Partition storage includes
its own metadata and padding. Child `usage()` reports occupancy inside that
selected partition, so idle control capacity cannot satisfy work-region
admission. `tests/memory/memory_plan.mojo` verifies disjoint live payloads, exact budget
accounting, refused-partition rollback and outputs surviving the original root.

# Borrowed backing

`BorrowedMemory[origin]` accepts an exclusive `Pointer[UInt8, origin]`, its byte
length and the same cell layout parameters. It checks actual pointer alignment
and required backing size before modifying memory. It never frees the caller's
backing. Its reservations, leases and shared leases preserve that origin;
returning a lease beyond a local backing's scope is rejected by the compiler.
Borrowed storage currently supplies typed cells; the owned byte-allocation API
and erased recipe carriers do not erase a borrowed origin.

# Unsafe implementation boundary

The compiler does not make underscore-prefixed fields private. The raw fields
are therefore explicitly named `_unsafe_header` and `_unsafe_index`, and raw
lease construction requires keyword arguments `unsafe_header` and
`unsafe_index`. These are unsafe escape hatches, not supported consumer
constructors. A caller using them must transfer exactly one admitted owner,
retain the correct backing origin, supply a valid index and preserve the exact
initialized type. Duplicating a handle or altering its raw fields violates those
obligations. The compiler does not prove these obligations.

`ErasedLease._unsafe_data`, `unsafe_take[T]`, the initialized-reservation helper
and `SharedSlot._unsafe_mut_pointer` are implementation operations. The first
two require the constructor's exact layout and T; mutable shared access also
requires synchronization. `ErasedLease.share()` changes its ownership into
`SharedErasedLease`; checked aliases retain the exact slot generation, which
lets a native worker retain its admitted stack until settlement. The internal
`ErasedLease._unsafe_try_clone_shared` additionally requires all aliases to
remain immutable and forbids taking T while aliases exist. Recipe, scope
and completion implementations pair
those operations with their own typed constructors and retain ownership until
the raw pointer's final use.

# Standard runtime reuse

The backing adapter uses the pinned stdlib `_malloc`/`_free`, byte operations use
`unsafe_memset`/`unsafe_memset_zero`, alignment uses checked arithmetic followed
by `std.math.align_up`, and the metadata gate uses `BlockingSpinLock`.
The RAII guard only invokes that lock's acquire and release operations.

The selected runtime's actual host code initializes SpinWaiter by zeroing its
caller-owned word, destroys it with a return, and waits by incrementing that
word, applying backoff and yielding/sleeping. It has no allocation branch in
those inspected functions. The AsyncRT contention fixture exercises final-alias
competition using the supported runtime. This is pinned host evidence; it does
not establish allocation interception for the complete runtime or qualify
another platform's implementation.

## Storage for an executable's default allocator

See [Program allocation authority](program-memory.md) for the process-first
`with_process_root(total_bytes, slot_bytes=256, alignment=4096)` constructor,
R-first activation, whole-budget accounting and allocator traffic counters.
The Mojo process-first constructor is eager at the executable boundary; it
does not install a default allocator or implement Rust's lazy static hook.

`ProgramAllocator` retains a sealed, bounded `PreparedMemory` region selected
by the application. It uses the region's existing byte allocation and cell
metadata. A request can fail with `MemoryError` for capacity, alignment or a
closed region. `unsafe_resize` moves an allocation on success and preserves
the original address and bytes on refusal. Closing the region still permits
matching late frees.

Use `ProgramAllocator.with_bootstrap(bootstrap, control)` when the allocator
must handle requests before the application's execution region is selected.
The bootstrap is bounded and the supplied control region pays for the atomic
publication record. `activate(memory)` retains a sealed region from R and
publishes it exactly once. Invalid activation leaves the bootstrap selected.
The bootstrap and execution regions must have disjoint payload ranges so
pointer provenance is unambiguous.
After publication, new requests use the selected region exclusively. Free
identifies the original region by address, so bootstrap pointers remain
reclaimable and can be resized into the execution region. The allocator
retains both owners through its lifetime.

When the executable establishes its process region first, obtain its explicit
allocation authority from `ProgramAllocator.active_region()` and prepare R
within that budget using `MemoryPlan(total_bytes, backing=process_region)`.
The getter retains the same region and returns None during bootstrap.
The nested plan claims
one contiguous byte lease from the same region available to `ProgramAllocator`
and reports zero new native blocks. The process region accounts for the lease
once. The plan reports how it divides those bytes. Keep the usual typed
partitions for R. The backing lease returns to the process region after the
plan, its partitions and their last live outputs retire.

The executable's callbacks must keep the allocator at a stable address until
they have returned every outstanding pointer. `owns_address` identifies the
region by physical range for free dispatch. `unsafe_deallocate` additionally
requires the exact start of a live raw allocation. The caller retains the
obligation to stop all pointer use before freeing it or resizing it, and to
avoid stale frees after address reuse.

For a process-wide hook that may outlive the application's plan handles,
`allocator^.unsafe_install_process(control, install)` pins the allocator in a
control cell from the same memory plan. The installer receives its stable
address. A refused reservation leaves the installer uncalled. If installation
raises without publishing the address or retaining allocations, the control
cell returns to the region. A successful installation permanently charges
that cell to the plan until process exit. Bootstrap activation through a pinned
allocator must select a region in that same plan. The executable chooses the
native hook and supplies backing that remains valid through process teardown.

An executable can prepare its plan in writable static storage using the
`unsafe_static_backing` initializer. The input must carry a mutable static
origin, and the caller must give the plan exclusive use of the block until its
last owner retires. The block's full capacity appears in `committed` and the
report shows zero native backing allocations. The executable retains ownership
of the static block. Both its bootstrap and execution regions can come from
that plan.

`ProgramAllocator` can back executable-owned allocator callbacks. Importing
the package leaves runtime allocator selection unchanged. Use stdlib and MAX
facilities first, and direct R allocation where supported. Callback installation
is optional and uses an actual executable-supported route; there is no claim
of automatic interception or invented private third-party hooks.
The earlier [executable-route evidence](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/native-task-allocation/README.md)
records the static-plan/bootstrap route separately from the current source and
compilation milestone.

# Evidence and remaining work

`tests/memory/memory.mojo` exercises real occupied-cell refusal, return/retry, output
retention, variable-size capacity and zeroing, fragmentation, owner exhaustion,
prepared-only sealing and reverse partial-initialization rollback.
`tests/memory/memory_threads.mojo` retires final aliases through independent Mojo AsyncRT
and host execution and
checks exactly one destructor and successful cell reuse.
`tests/memory/memory_borrowed.mojo` uses caller-owned backing;
`tests/negative/memory_borrow_escape.mojo` rejects an escaping borrowed output.
`tests/negative/memory_region_mismatch.mojo` rejects a wrong typed region key.
`tests/negative/memory_sealed_partition.mojo` rejects partition creation after
the preparation phase is consumed. `tests/memory/memory_backing.mojo` checks real
4096-byte alignment and typed native allocation refusal.
`test-memory-plan` also exercises raw allocation refusal, one-way bootstrap
activation, moving resize with preserved contents, failed resize rollback,
pointer validation and late deallocation after activation or closure.

Borrowed-root partition planning, Windows runtime qualification, a public shared
byte-buffer view API and whole-program interception of transitive external
allocations remain open. The pinned stdlib allocation adapter is qualified through the supported Mojo
runtime and compiled Effect consumers. Internal compiler-runtime symbols are
not an Effect-provided ABI contract.
Passing these storage fixtures does not establish whole-program allocation
coverage or the remaining M2 acceptance cases.

Pool preparation validates the region before transferring it into the pool's
owning field. Validation releases its gate before constructor cleanup can return
the region. Closing either a pool or its parent plan destroys idle prepared
values immediately. Checked-out values stay live until their final return,
including return through `SharedSlot.into_inner()`, which returns None for a
persistent pool. Destructors run outside allocation gates.

`MemoryUsage` copies fixed inline rejection counters; observing usage does not
allocate a diagnostics list. Snapshots keep their own counter values.
`ProgramAllocator.unsafe_resize` claims the original record while admitting and
copying its replacement. A competing free or resize receives `MemoryError.Busy`
while that claim is held. A refused replacement restores the original record
and data; a successful replacement returns the original storage once. These
checks do not permit client payload access during resize or stale pointer use
after a successful resize or free.

The environment capability `HasMemory` has one definition in `effect.memory.storage`
and is re-exported by `effect`, `effect.core`, and `effect.memory`. An environment
implementing any of those imports can be used with the public `Effect` API.

`effect.memory.PhysicalPoolLease[T]` borrows an initialized fixed storage cell.
Its existing `effect.memory.PoolLease[T]` spelling remains available.
`effect.pool.PoolLease[T,E]`, also exported by `effect`, represents a scoped
resource checkout with shared invalidation and typed release. These handles have
different lifetimes and operations. Use the qualified import for the lease needed
by the consumer.


`SharedSlot.downgrade()` retains only backing and a checked generation.
`WeakSlot.upgrade()` holds the same storage gate as last-owner retirement and
slot reuse: it returns None once retirement begins or the slot is reused, and
a refused retain preserves both the weak handle and existing strong values.
`WeakSlot.into_shared()` consumes the weak handle and transfers its already
retained backing into a strong handle when that generation is still live. It
needs no new allocation or backing retain, so it can succeed when `upgrade()`
would refuse another owner. A retired generation returns None and releases the
consumed backing after unlocking.
Weak owners do not keep payloads alive. Pool roots have a distinct strong-root
count, so dropping one checked pool clone leaves other pool handles open; the
last pool root closes admission even while active leases or weak headers remain.
The threaded fixture blocks a real destructor and observes weak upgrade refusal
and occupied-slot refusal until that destructor completes.

`SharedSlot.try_unwrap()` consumes its alias and returns `(value, None)` only
when it atomically owns the last ordinary record reference. Otherwise it returns
`(None, original_alias)` without decrementing ownership. Persistent pool cells
remain persistent and return their original alias. The weak-upgrade race uses
the same gate as this unique claim.

`SharedSlot.into_last()` atomically consumes a nonlast alias or transfers the
last initialized owner into an exclusive `SlotLease`. It also supports persistent
pool values, so generation-specific teardown can finish before reuse. The last
claim excludes weak revival; the nonlast path decrements under the same gate
and releases its backing retain after unlocking.

Accepted empty storage can move through `Reservation.erase_uninitialized()` or
`BufferLease.into_uninitialized()`. `UninitializedSlot` checks exclusive empty
ownership and the physical byte/alignment fit before a later typed reservation;
an accepted reservation remains valid after admission closes. The internal graph
step-frame adapter consumes these preheld result/evaluator cells before ordinary
R admission. Its scoped context pointer is restored after each poll. This covers
the accepted cells supplied by the caller; additional composite graph scratch
still follows its ordinary admission policy.

`MemoryError` retains the original numeric codes and exposes all current Rust
memory-error variant names. Requested/available quantities remain inline;
capacity diagnostics additionally carry resource/control, construction errors
carry a UInt64 key, and regional errors carry a UInt64 region identity. The
rejection-counter array has a fixed `MemoryError.ReasonCount` size and still
allocates no diagnostics collection. The additional names do not imply every
runtime adapter already emits every corresponding Rust case.

## Nonblocking prepared checkout

`SlotPool.try_checkout_nonblocking()` attempts the existing standard lock once.
Contention returns `MemoryError.Busy` without waiting or changing pool contents.
After admission, it uses the same reservation logic as `try_checkout`, including
closed admission, physical exhaustion, owner limits and return for reuse. Busy
does not update the statistics protected by the contended lock. The pinned
standard lock exposes its atomic state but has no `try_lock`; the adapter uses
that state with the stock acquire/release protocol. [Pinned stock lock](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/utils/lock.mojo)



`SharedSlot.try_into_unique()` transfers a sole strong owner into a typed
`SlotLease` without moving or dropping T. If another strong owner exists, it
returns the original SharedSlot unchanged. Weak upgrades are excluded while
the exclusive lease exists; resharing the same live value permits upgrades
again. Retained-payload counters follow the ownership transition under the
same storage gate. Lazy resource pools use this transfer to retain idle values
through backing closure and to wait for independent inspection owners before
checkout or configured disposal.
