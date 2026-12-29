use super::*;

/// Region identifier funding this allocator fixture’s process allocations.
const REGION: RegionId = RegionId(81);
/// Prepare finite test backing for the requested pool or allocator scenario.
fn memory(policy: MemoryPolicy) -> Result<Memory<'static>, MemoryError> {
    // Only test backing reservation uses System, explicitly before activation.
    Ok(MemoryPlan::new(
        Bytes::new(64 * 1024),
        &[Partition {
            id: REGION,
            capacity: Bytes::new(64 * 1024),
        }],
    )?
    .policy(policy)
    .alignment(4096)?
    .metadata(REGION)?
    .prepare_in(std::alloc::System)?
    .seal())
}

#[test]
/// Verify that bounded activation and bootstrap provenance.
fn bounded_activation_and_bootstrap_provenance() -> Result<(), Box<dyn std::error::Error>> {
    /// Finite static backing serving allocations made before process-root activation.
    static BOOTSTRAP: StaticBootstrap<32768> = StaticBootstrap::with_alignment(256);
    /// Fixture allocator retaining bootstrap provenance after one-way process-root activation.
    static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);
    let layout = Layout::from_size_align(73, 256)?;
    let moved_layout = Layout::from_size_align(300, 256)?;
    // SAFETY: calls use matching live layouts and keep each allocator alive.
    unsafe {
        let early = GLOBAL.alloc_zeroed(layout);
        assert!(!early.is_null());
        assert_eq!(early.addr() % 256, 0);
        assert!((0..73).all(|i| *early.add(i) == 0));
        early.write_bytes(0xab, 73);
        assert_eq!(GLOBAL.usage().bootstrap.live_payload, Bytes::new(73));
        assert_eq!(GLOBAL.usage().process.live_payload, Bytes::new(0));
        assert_eq!(GLOBAL.usage().bootstrap.allocation_calls, 1);
        assert_eq!(
            GLOBAL.usage().bootstrap_reserved,
            Bytes::new(std::mem::size_of::<StaticBootstrap<32768>>())
        );
        let memory = memory(MemoryPolicy::BoundedAllocation)?;
        GLOBAL.activate(&memory, REGION)?;
        assert_eq!(
            GLOBAL.activate(&memory, REGION),
            Err(ProgramAllocatorError::AlreadyActivated)
        );
        let moved = GLOBAL.realloc(early, layout, 300);
        assert!(!moved.is_null());
        assert!(!BOOTSTRAP.contains(moved));
        let traffic = GLOBAL.usage();
        assert_eq!(traffic.bootstrap.live_payload, Bytes::new(0));
        assert_eq!(traffic.process.live_payload, Bytes::new(300));
        assert_eq!(traffic.process.allocation_calls, 1);
        assert_eq!(traffic.process_reserved, Bytes::new(64 * 1024));
        assert!((0..73).all(|i| *moved.add(i) == 0xab));
        assert_eq!(memory.usage(REGION)?.active_payload, Bytes::new(300));
        GLOBAL.dealloc(moved, moved_layout);
        assert_eq!(memory.usage(REGION)?.active_allocations, 0);
        assert_eq!(GLOBAL.usage().live_payload, Bytes::new(0));
        assert!(GLOBAL.usage().allocation_calls > 0);
        assert_eq!(GLOBAL.usage().bootstrap.live_payload, Bytes::new(0));
        assert_eq!(GLOBAL.usage().process.live_payload, Bytes::new(0));
        let late = GLOBAL.alloc(layout);
        assert!(!late.is_null());
        drop(memory);
        // The installed process owner retains backing after R is destroyed.
        late.write_bytes(0x11, layout.size());
        GLOBAL.dealloc(late, layout);
        let after_root = GLOBAL.alloc(layout);
        assert!(!after_root.is_null());
        GLOBAL.dealloc(after_root, layout);
        assert_eq!(GLOBAL.usage().live_payload, Bytes::new(0));
    }
    Ok(())
}

#[test]
/// Verify that failed reallocation preserves original and never uses bootstrap.
fn failed_reallocation_preserves_original_and_never_uses_bootstrap()
-> Result<(), Box<dyn std::error::Error>> {
    /// Finite static backing serving allocations made before process-root activation.
    static BOOTSTRAP: StaticBootstrap<32768> = StaticBootstrap::with_alignment(256);
    /// Fixture allocator retaining bootstrap provenance after one-way process-root activation.
    static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);
    let memory = memory(MemoryPolicy::BoundedAllocation)?;
    GLOBAL.activate(&memory, REGION)?;
    let layout = Layout::from_size_align(32, 16)?;
    let over_aligned = Layout::from_size_align(8, 8192)?;
    // SAFETY: blocks remain live across failed realloc, then matching free.
    unsafe {
        let original = GLOBAL.alloc(layout);
        assert!(!original.is_null());
        original.write_bytes(0xc3, 32);
        assert!(GLOBAL.realloc(original, layout, usize::MAX).is_null());
        assert!(GLOBAL.realloc(original, layout, 65536).is_null());
        assert!((0..32).all(|i| *original.add(i) == 0xc3));
        assert!(GLOBAL.alloc(over_aligned).is_null());
        memory.close();
        assert!(GLOBAL.alloc(layout).is_null());
        assert_eq!(GLOBAL.usage().process.refused_calls, 3);
        assert_eq!(GLOBAL.usage().bootstrap.allocation_calls, 0);
        assert!((0..32).all(|i| *original.add(i) == 0xc3));
        GLOBAL.dealloc(original, layout);
        assert_eq!(memory.usage(REGION)?.active_allocations, 0);
        assert_eq!(GLOBAL.usage().live_payload, Bytes::new(0));
        assert!(GLOBAL.usage().allocation_calls > 0);
        assert_eq!(GLOBAL.usage().bootstrap.live_payload, Bytes::new(0));
        assert_eq!(GLOBAL.usage().process.live_payload, Bytes::new(0));
    }
    Ok(())
}

#[test]
/// Verify that activation respects prepared reuse policy.
fn activation_respects_prepared_reuse_policy() -> Result<(), Box<dyn std::error::Error>> {
    /// Fixture allocator retaining bootstrap provenance after one-way process-root activation.
    static GLOBAL: ProgramAllocator = ProgramAllocator::new();
    let memory = memory(MemoryPolicy::PreparedReuse)?;
    assert_eq!(
        GLOBAL.activate(&memory, REGION),
        Err(ProgramAllocatorError::Memory(MemoryError::PreparedOnly))
    );
    // SAFETY: layout is valid, null allocation is never deallocated.
    assert!(unsafe { GLOBAL.alloc(Layout::new::<u64>()) }.is_null());
    Ok(())
}

/// Raw pointer wrapper whose private protocol establishes transfer ownership across test threads.
struct SendPointer(
    #[doc = "Typed value retained by this memory capability or diagnostic."] *mut u8,
);
// SAFETY: tests transfer unique ownership, never dereference across threads.
unsafe impl Send for SendPointer {}
impl SendPointer {
    /// Release a retained slot reference or queue the native block for phased retirement.
    ///
    /// # Safety
    /// The pointer must identify the exact live native Block installed by its private allocation constructor and be released only once.
    unsafe fn release(self, allocator: &ProgramAllocator, layout: Layout) {
        // SAFETY: caller passes the matching live allocation/layout.
        unsafe { allocator.dealloc(self.0, layout) };
    }
}
#[test]
/// Verify that concurrent activation and cross thread frees.
fn concurrent_activation_and_cross_thread_frees() -> Result<(), Box<dyn std::error::Error>> {
    /// Finite static backing serving allocations made before process-root activation.
    static BOOTSTRAP: StaticBootstrap<32768> = StaticBootstrap::with_alignment(256);
    /// Fixture allocator retaining bootstrap provenance after one-way process-root activation.
    static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);
    let layout = Layout::from_size_align(41, 64)?;
    // SAFETY: valid nonzero layout; transfer unique allocation to freeing worker.
    let early = SendPointer(unsafe { GLOBAL.alloc(layout) });
    assert!(!early.0.is_null());
    let memory = memory(MemoryPolicy::BoundedAllocation)?;
    std::thread::scope(|scope| -> Result<(), Box<dyn std::error::Error>> {
        let first = scope.spawn(|| GLOBAL.activate(&memory, REGION));
        let second = scope.spawn(|| GLOBAL.activate(&memory, REGION));
        let first = first.join().map_err(|_| "first activation thread panicked")?;
        let second = second.join().map_err(|_| "second activation thread panicked")?;
        assert_eq!(usize::from(first.is_ok()) + usize::from(second.is_ok()), 1);
        scope
            .spawn(move || unsafe { early.release(&GLOBAL, layout) })
            .join()
            .map_err(|_| "early release thread panicked")?;
        let pointer = scope
            .spawn(|| {
                // SAFETY: same static adapter owns the returned live allocation.
                SendPointer(unsafe { GLOBAL.alloc(layout) })
            })
            .join()
            .map_err(|_| "allocation thread panicked")?;
        assert!(!pointer.0.is_null());
        // SAFETY: original layout, unique ownership transferred by join.
        unsafe { pointer.release(&GLOBAL, layout) };
        Ok(())
    })?;
    assert_eq!(memory.usage(REGION)?.active_allocations, 0);
    Ok(())
}

#[test]
/// Verify that undersized bootstrap refuses without initialization recursion.
fn undersized_bootstrap_refuses_without_initialization_recursion() {
    /// Finite static backing serving allocations made before process-root activation.
    static BOOTSTRAP: StaticBootstrap<1> = StaticBootstrap::new();
    /// Fixture allocator retaining bootstrap provenance after one-way process-root activation.
    static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);
    // SAFETY: valid nonzero layout; failed pointers are not freed.
    unsafe {
        assert!(GLOBAL.alloc(Layout::new::<u64>()).is_null());
        assert!(GLOBAL.alloc(Layout::new::<u64>()).is_null());
    }
}

#[test]
/// Verify that allocation and free race with one way activation.
fn allocation_and_free_race_with_one_way_activation() -> Result<(), Box<dyn std::error::Error>> {
    /// Finite static backing serving allocations made before process-root activation.
    static BOOTSTRAP: StaticBootstrap<32768> = StaticBootstrap::with_alignment(256);
    /// Fixture allocator retaining bootstrap provenance after one-way process-root activation.
    static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);
    let memory = memory(MemoryPolicy::BoundedAllocation)?;
    let barrier = std::sync::Barrier::new(5);
    let layout = Layout::from_size_align(127, 128)?;
    std::thread::scope(|scope| -> Result<(), Box<dyn std::error::Error>> {
        for _ in 0..4 {
            let barrier = &barrier;
            scope.spawn(move || {
                barrier.wait();
                for _ in 0..100 {
                    // SAFETY: each worker owns its fresh disjoint live block;
                    // phase transitions do not change its deallocation owner.
                    unsafe {
                        let pointer = GLOBAL.alloc_zeroed(layout);
                        assert!(!pointer.is_null());
                        assert_eq!(pointer.addr() % 128, 0);
                        assert!((0..127).all(|i| *pointer.add(i) == 0));
                        pointer.write_bytes(0x5d, 127);
                        GLOBAL.dealloc(pointer, layout);
                    }
                }
            });
        }
        barrier.wait();
        GLOBAL.activate(&memory, REGION)?;
        Ok(())
    })?;
    assert_eq!(GLOBAL.usage().live_payload, Bytes::new(0));
    assert_eq!(GLOBAL.usage().allocation_calls, 400);
    assert_eq!(GLOBAL.usage().deallocation_calls, 400);
    assert_eq!(GLOBAL.usage().refused_calls, 0);
    assert_eq!(memory.usage(REGION)?.active_allocations, 0);
    Ok(())
}

#[test]
/// Verify that shared region accounts direct clients and never spills to adjacent partition.
fn shared_region_accounts_direct_clients_and_never_spills_to_adjacent_partition()
-> Result<(), Box<dyn std::error::Error>> {
    /// Fixture allocator retaining bootstrap provenance after one-way process-root activation.
    static GLOBAL: ProgramAllocator = ProgramAllocator::new();
    /// Separate region used to prove process allocation never spills beyond its selected partition.
    const ADJACENT: RegionId = RegionId(82);
    /// Region supplying root control and partition descriptor storage.
    const METADATA: RegionId = RegionId(83);
    let memory = MemoryPlan::new(
        Bytes::new(128 * 1024),
        &[
            Partition {
                id: REGION,
                capacity: Bytes::new(32 * 1024),
            },
            Partition {
                id: ADJACENT,
                capacity: Bytes::new(32 * 1024),
            },
            Partition {
                id: METADATA,
                capacity: Bytes::new(64 * 1024),
            },
        ],
    )?
    .policy(MemoryPolicy::BoundedAllocation)
    .alignment(4096)?
    .metadata(METADATA)?
    .prepare_in(std::alloc::System)?
    .seal();
    GLOBAL.activate(&memory, REGION)?;
    let direct = memory.allocate(REGION, Layout::new::<[u8; 64]>())?;
    assert_eq!(GLOBAL.usage().allocation_calls, 0);
    assert_eq!(GLOBAL.usage().process.live_payload, Bytes::new(0));
    assert_eq!(GLOBAL.usage().process_reserved, memory.usage(REGION)?.reserved);
    let layout = Layout::from_size_align(1024, 16)?;
    let mut pointers = [ptr::null_mut(); 64];
    let mut count = 0;
    for slot in &mut pointers {
        // SAFETY: nonzero valid layout; each successful block is retained below.
        let pointer = unsafe { GLOBAL.alloc(layout) };
        if pointer.is_null() {
            break;
        }
        *slot = pointer;
        count += 1;
    }
    assert!(count > 0 && count < pointers.len());
    assert_eq!(GLOBAL.usage().process.refused_calls, 1);
    assert_eq!(
        GLOBAL.usage().process.live_payload,
        Bytes::new(count * 1024)
    );
    assert_eq!(
        memory.usage(REGION)?.active_payload,
        Bytes::new(count * 1024 + 64)
    );
    assert_eq!(memory.usage(ADJACENT)?.active_allocations, 0);
    // Capacity refusal leaves the neighboring partition available to R.
    let adjacent = memory.allocate(ADJACENT, Layout::new::<[u8; 16384]>())?;
    assert_eq!(
        GLOBAL.usage().process.live_payload,
        Bytes::new(count * 1024)
    );
    for pointer in pointers.into_iter().take(count) {
        // SAFETY: unique matching allocation and original layout from this adapter.
        unsafe { GLOBAL.dealloc(pointer, layout) };
    }
    assert_eq!(GLOBAL.usage().live_payload, Bytes::new(0));
    assert_eq!(memory.usage(REGION)?.active_payload, Bytes::new(64));
    drop(direct);
    drop(adjacent);
    assert_eq!(memory.usage(REGION)?.active_allocations, 0);
    assert_eq!(memory.usage(ADJACENT)?.active_allocations, 0);
    Ok(())
}

#[test]
/// Verify explicit consumer alignment on `StaticBootstrap` and `activate_process_root_aligned`.
fn explicit_alignment_is_honored_and_rejects_larger_alignment()
-> Result<(), Box<dyn std::error::Error>> {
    static BOOTSTRAP: StaticBootstrap<16384> = StaticBootstrap::with_alignment(128);
    static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);
    let ok_layout = Layout::from_size_align(64, 128)?;
    let too_aligned = Layout::from_size_align(64, 256)?;
    let aligned_512 = Layout::from_size_align(32, 512)?;
    let aligned_1024 = Layout::from_size_align(32, 1024)?;
    // SAFETY: layouts are valid; only non-null pointers are freed with matching layout.
    unsafe {
        let early = GLOBAL.alloc(ok_layout);
        assert!(!early.is_null());
        assert_eq!(early.addr() % 128, 0);
        assert!(GLOBAL.alloc(too_aligned).is_null());
        GLOBAL.dealloc(early, ok_layout);
    }
    let root = GLOBAL.activate_process_root_aligned(Bytes::new(128 * 1024), 512)?;
    assert_eq!(GLOBAL.active_alignment(), Some(512));
    // SAFETY: layouts are valid; only non-null pointers are freed with matching layout.
    unsafe {
        let aligned = GLOBAL.alloc(aligned_512);
        assert!(!aligned.is_null());
        assert_eq!(aligned.addr() % 512, 0);
        assert!(GLOBAL.alloc(aligned_1024).is_null());
        GLOBAL.dealloc(aligned, aligned_512);
    }
    drop(root);
    Ok(())
}
