//! Checked erasure never confuses payload types or releases the retained frame early.
#![cfg(test)]
use super::*;
use crate::memory::{MemoryPlan, Partition};
use crate::telemetry::counted_test_allocations;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

/// Test payload recording its value and number or order of destruction calls.
struct Payload {
    /// Payload ownership marker, initialized native value, or test value retained by this record.
    value: u64,
    /// Shared test counter recording payload destructor calls.
    drops: Arc<AtomicUsize>,
}
impl Drop for Payload {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        self.drops.fetch_add(1, Ordering::Relaxed);
    }
}
#[test]
/// Verify that checked erasure retains aliases and destroys the payload exactly once.
fn checked_erasure_retains_aliases_and_destroys_the_payload_exactly_once() -> Result<(), MemoryError>
{
    let region = RegionId(0);
    let bytes = Bytes::new(8192);
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )?
    .metadata(region)?
    .prepare()?;
    let frames = memory.frames(region, 1, Layout::new::<Payload>())?;
    let drops = Arc::new(AtomicUsize::new(0));
    let observed = drops.clone();
    let (result, allocations) = counted_test_allocations(|| {
        let typed = frames
            .reserve::<Payload>()?
            .initialize_shared(Payload { value: 17, drops });
        let erased = typed.into_erased();
        assert!(erased.downcast_ref::<u64>().is_none());
        assert_eq!(
            erased
                .downcast_ref::<Payload>()
                .map(|payload| payload.value),
            Some(17)
        );
        let alias = erased.try_clone()?;
        drop(erased);
        assert_eq!(observed.load(Ordering::Relaxed), 0);
        assert_eq!(
            alias.downcast_ref::<Payload>().map(|payload| payload.value),
            Some(17)
        );
        drop(alias);
        assert_eq!(observed.load(Ordering::Relaxed), 1);
        assert_eq!(frames.active(), 0);
        Ok::<_, MemoryError>(())
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}
