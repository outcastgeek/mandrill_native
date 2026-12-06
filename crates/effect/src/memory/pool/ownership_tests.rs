//! Exercise identity fencing that has no public mutation seam.
#![cfg(test)]

use super::*;
use crate::memory::{MemoryPlan, Partition};
use std::cell::Cell;

/// Region identity used by finite pool ownership fixtures.
const TEST: RegionId = RegionId::named("slot-validation");

/// Prepare finite test backing for the requested pool or allocator scenario.
fn memory() -> Result<PreparedMemory<'static>, MemoryError> {
    let bytes = Bytes::new(4096);
    let partitions = [Partition {
        id: TEST,
        capacity: bytes,
    }];
    MemoryPlan::new(bytes, &partitions)?
        .metadata(TEST)?
        .prepare()
}

#[test]
/// Verify that generation exhaustion retires instead of reviving weak aliases.
fn generation_exhaustion_retires_instead_of_reviving_weak_aliases() -> Result<(), MemoryError> {
    let memory = memory()?;
    let pool = memory.slots(TEST, 1, |_| Ok(17_u8))?;
    let initial = pool.checkout()?.share();
    let stale = initial.downgrade()?;
    let identity = initial.id();
    let mut exclusive = initial.into_last().ok_or(MemoryError::NoSlot)?;
    assert!(stale.upgrade().is_none());
    *exclusive = 29;
    let shared = exclusive.share();
    assert_eq!(*shared, 29);
    assert!(stale.upgrade().is_none());
    drop(shared);

    let newer = pool.checkout()?.share();
    assert_eq!(newer.id().index, identity.index);
    assert_ne!(newer.id().generation, identity.generation);
    assert!(stale.upgrade().is_none());
    drop(newer);

    {
        let mut gate = pool.owner.lock();
        // SAFETY: identity came from this one-slot pool. All strong value
        // leases have returned and this guard uniquely serializes metadata.
        unsafe { gate.record(identity.index) }.generation = usize::MAX;
    }
    assert!(matches!(pool.try_checkout(), Err(MemoryError::NoSlot)));
    assert_eq!(pool.retired(), 1);
    assert_eq!(pool.available()?, 0);
    assert!(stale.upgrade().is_none());
    Ok(())
}

/// Test payload invoking its callback when storage retirement destroys it.
struct OnDrop<F: Fn()> {
    /// Test callback invoked when the payload is destroyed.
    callback: F,
}
impl<F: Fn()> Drop for OnDrop<F> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        (self.callback)();
    }
}

#[test]
/// Verify that failed slot factory drops initialized payload outside memory gate.
fn failed_slot_factory_drops_initialized_payload_outside_memory_gate() -> Result<(), MemoryError> {
    let memory = memory()?;
    let drops = Cell::new(0);
    let before = memory.usage(TEST)?.active_backing;
    let failed = memory.slots(TEST, 2, |index| {
        if index == 1 {
            return Err(MemoryError::NoSlot);
        }
        Ok(OnDrop {
            callback: || {
                let nested = memory.allocate(TEST, Layout::new::<u8>());
                assert!(nested.is_ok());
                drops.set(drops.get() + 1);
            },
        })
    });
    assert!(matches!(failed, Err(MemoryError::NoSlot)));
    assert_eq!(drops.get(), 1);
    assert_eq!(memory.usage(TEST)?.active_backing, before);
    Ok(())
}

#[test]
/// Verify that checkout accounting counts physical busy and closed refusals without allocating.
fn checkout_accounting_counts_physical_busy_and_closed_refusals_without_allocating()
-> Result<(), MemoryError> {
    let (_, positive) = crate::telemetry::counted_test_allocations(|| {
        std::hint::black_box(Vec::<u8>::with_capacity(8))
    });
    assert!(positive > 0);
    let memory = memory()?;
    let before = memory.usage(TEST)?.active_payload;
    let pool = memory.slots(TEST, 1, |_| Ok(17_u8))?;
    assert_eq!(
        memory.usage(TEST)?.active_payload.get() - before.get(),
        SlotPool::<u8>::storage_bytes(1)?.get()
    );
    let (result, allocations) = crate::telemetry::counted_test_allocations(|| {
        let first = pool.checkout()?;
        let physical = pool.checkout().err();
        let at_peak = pool.usage();
        drop(first);
        let gate = pool.owner.lock();
        let busy = pool.try_checkout().err();
        drop(gate);
        let second = pool.checkout()?;
        pool.close();
        let closed = pool.try_checkout().err();
        drop(second);
        let final_usage = pool.usage();
        let saturated = AtomicUsize::new(usize::MAX);
        count_checkout(&saturated);
        Ok::<_, MemoryError>((
            physical,
            busy,
            closed,
            at_peak,
            final_usage,
            saturated.load(Ordering::Relaxed),
        ))
    });
    assert_eq!(allocations, 0);
    let (physical, busy, closed, peak, usage, saturated) = result?;
    assert_eq!(physical, Some(MemoryError::NoSlot));
    assert_eq!(busy, Some(MemoryError::Busy));
    assert_eq!(closed, Some(MemoryError::Closed));
    assert_eq!(peak.active, 1);
    assert_eq!(peak.high_water_active, 1);
    assert_eq!(usage.active, 0);
    assert_eq!(usage.high_water_active, 1);
    assert_eq!(usage.attempts, 5);
    assert_eq!(usage.refusals, 3);
    assert!(usage.closed);
    assert_eq!(saturated, usize::MAX);
    Ok(())
}
