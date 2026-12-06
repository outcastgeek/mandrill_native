# Explicit regional byte ownership

The reference inspected is the current `RegionAllocator`, `Allocation` and fresh
partition demand in `crates/effect/src/memory/{mod,storage}.rs` at revision
`41818eeb0383b601f06a63f1ebec79febf1f88c9`. The Mojo capability wraps existing
prepared storage rather than adding an allocator loop or changing global policy.

`PreparedMemory` already owns physical backing, serializes admission and returns
contiguous fixed cells with complete-cell accounting. `BufferLease` already
provides affine byte custody and returns those cells on destruction.
`ProgramAllocator` provides a separate unsafe raw-pointer interface with original
region provenance and replacement resize that preserves the old allocation on
refusal. Those existing facilities supplied the backing and retirement machinery;
the missing consumer boundary was a phase-specific regional capability with safe
initialized views, no-cell empty ownership and checked demand reporting.

The application supplies a selected region through R, either as retained
`RegionAllocator` or as `PreparedMemory` from which it creates that capability.
`RegionAllocator(memory)` selects execution authority: the region must be sealed
and permit bounded allocation. `RegionAllocator.preparing(memory)` selects
startup authority: the region must still be unsealed. Persistent typed pool
storage is rejected for either authority, because its idle initialized values
are not free byte cells. Capability construction retains the selected region
fallibly; `try_clone` retains the same phase and exact region. `same_owner`
compares that region, so sibling partitions do not become interchangeable merely
because they share a root.

`allocate_bytes(size, alignment)` and `allocate(MemoryLayout)` return an affine
`RegionAllocation` or the actual `MemoryError`. The common storage admission gate
rechecks phase, close, layout and alignment atomically with allocation. A startup
alias retained across seal cannot continue allocating; an execution capability
does not authorize pre-seal work. Close rejects new requests through aliases,
including empty requests. Existing allocations and their matching destruction
remain valid after seal or close; closure does not itself acknowledge settlement.
These rules apply to this regional adapter. Existing mixed-phase raw byte APIs
retain their own documented contract.

Every returned byte is initialized to zero, including reused storage. Nonempty
allocation charges complete occupied cell strides, not just visible payload
length; the region's usage includes both payload and cell occupancy. There is no
overflow to adjacent partitions or new backing. A zero-length allocation still
checks lifecycle, layout, supported alignment and owner retention, but occupies
no byte cell and adds no payload charge. It retains its region owner and uses a
non-dereferenced aligned sentinel only for an empty view. This differs from the
older raw `PreparedMemory.allocate_bytes(0)` path, which reserves one cell.

`RegionAllocation` is move-only and cannot duplicate byte ownership. `get` and
`set` check the visible range; `fill` touches only initialized bytes. `as_span`
and `mutable_span` borrow with the exact allocation's owned interior origin.
Views cannot outlive that owner, and a live view cannot be used across an
incompatible mutation, resize or move. Dropping the owner returns its actual
BufferLease exactly once. The retained region keeps its header and original
backing alive beyond the caller's environment handle; it does not manufacture
ownership for memory supplied through explicitly unsafe borrowed-backing bridges.

Every allocation already holds a strong backing owner. Consuming `retain()` is
a separate accounting operation marking caller-owned output/storage: it returns
the same affine allocation, creates no alias, and classifies its payload and
complete occupied cell charge as retained subsets of active usage. Repeated
retention does not double count. An empty retained allocation adds zero retained
payload/backing but remembers that classification for later successful resize.
The existing record-return path removes retained charges when its cells return.

`resize(size, alignment)` admits a replacement from the same region and original
phase before changing the owner. It preserves the common byte prefix, zeros any
new suffix and never weakens the previous alignment. Invalid requests and real
capacity/owner/lifecycle refusals leave the original size, bytes and backing
unchanged, including retained classification. Successful resize carries retained
classification onto the replacement; it never marks a refused replacement.
Growth and shrink both use replacement admission, so shrinking may
also refuse while the old allocation occupies capacity. Resize-to-zero releases
payload only after valid no-cell replacement admission succeeds. A preparation
allocation retained past seal still cannot allocate a replacement during resize.
The safe owner interface does not expose raw ownership reconstruction or permit
concurrent free/resize of the same allocation.

`RegionAllocationDemand(layout, slot_bytes, alignment)` derives fresh fixed-slab
demand using the actual compiler layout and selected cell geometry. `cells`
is division-rounded payload demand; `charged_bytes` is those cells times their
aligned stride; `storage_bytes` includes a standalone Header, per-cell Records,
padding and payload strides. An empty payload requires zero cells, while a
standalone empty region still has header storage. Checked arithmetic and
alignment validation precede publication. This deliberately uses Mojo's actual
fixed-cell representation, rather than Rust's free-list allocation prefix and
rounded-tail formula. It is a fresh-region estimate: fragmented existing free
cells can refuse even when their total free bytes look sufficient. `MemoryLayout`
alone does not include transitive allocations hidden behind payload handles.

The pinned package environment contains compiled `lib/mojo/std.mojoc`; no local
Mojo standard-library memory source was found during this bounded inspection.
That establishes neither absence nor suitability of an upstream allocator trait.
This implementation reuses existing Effect prepared-memory ownership and normal
Mojo views; it introduces no custom FFI and makes no claim to replace stock
container allocation or route third-party runtime internals through R.

Current evidence is source and compile-only qualification. Runtime execution,
examples and probes remain deferred by the whole-plan gate. Compiler acceptance
can check concrete APIs and intended borrow rejections, but does not establish
runtime zeroing, refusal recovery, accounting totals or allocator provenance.
