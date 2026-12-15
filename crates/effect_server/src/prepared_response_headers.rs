//! Explicit startup controls for the existing public response-header handle.
use crate::partition_demand::{PartitionDemand, fixed_vector_demand, slot_pool_demand};
use effect::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool,
};
use http::HeaderMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

type Cell = crate::TryCell<Arc<Mutex<HeaderMap>>>;
type Registry = FixedVector<'static, Cell>;

/// Physical registry and startup native control demand, excluding Arc headers,
/// allocator rounding, and mutable `HeaderMap` buckets or values.
pub struct PreparedResponseHeadersDemand {
    /// Region-backed registry and fixed index payload.
    pub region_bytes: Bytes,
    /// Startup Arc controls owned by the registry.
    pub startup_controls: usize,
    /// Mutex and empty `HeaderMap` payload bytes, excluding Arc headers.
    pub startup_payload_bytes: Bytes,
    /// Additional caller-owned pool Arc required by `PreparedServer` selection.
    pub caller_pool_arc_controls: usize,
    /// Pool value payload within that Arc, excluding its control header.
    pub caller_pool_arc_payload_bytes: Bytes,
}

/// Finite registry of response-header controls, explicitly selected at startup.
///
/// The registry keeps a strong Arc owner while it lives. Consequently public
/// Arc uniqueness and `try_unwrap` observe that owner, and old Weak handles
/// remain upgradeable and prevent reuse. No mutable `HeaderMap` growth is bounded.
pub struct PreparedResponseHeadersPool {
    registry: SharedSlot<'static, Registry>,
    cursor: AtomicUsize,
}
impl PreparedResponseHeadersPool {
    /// Calculate actual region/index and startup native payload demand.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout when the selected registry
    /// and native-control demand cannot be represented.
    pub fn demand(controls: usize) -> Result<PreparedResponseHeadersDemand, MemoryError> {
        let index =
            std::alloc::Layout::array::<Cell>(controls).map_err(|_| MemoryError::InvalidLayout)?;
        Ok(PreparedResponseHeadersDemand {
            region_bytes: SlotPool::<Registry>::storage_bytes(1)?
                .checked_add(Bytes::new(index.size()))?,
            startup_controls: controls,
            startup_payload_bytes: Bytes::new(std::mem::size_of::<Mutex<HeaderMap>>())
                .checked_mul(controls)?,
            caller_pool_arc_controls: 1,
            caller_pool_arc_payload_bytes: Bytes::new(std::mem::size_of::<Self>()),
        })
    }

    /// Exact fresh-partition demand (including allocator headers & alignment) for preparing
    /// this response-header registry inside a `RegionAllocator` partition.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout when the selected registry
    /// capacity cannot be represented.
    pub fn partition_demand(controls: usize) -> Result<PartitionDemand, MemoryError> {
        let _ = Self::demand(controls)?;
        fixed_vector_demand::<Cell>(controls)?.checked_add(slot_pool_demand::<Registry>(1)?)
    }

    /// Prepare the fixed region registry and its startup native Arc controls.
    ///
    /// # Errors
    ///
    /// Propagates selected-region allocation, layout and registry construction
    /// failures. Native HTTP header growth retains its separate allocation contract.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        controls: usize,
    ) -> Result<Self, MemoryError> {
        let _ = Self::demand(controls)?;
        let mut cells = FixedVector::prepare(memory.allocator(region)?, controls)?;
        for _ in 0..controls {
            cells
                .push(crate::TryCell::new(Arc::new(Mutex::new(HeaderMap::new()))))
                .map_err(|_| MemoryError::NoSlot)?;
        }
        let mut cells = Some(cells);
        let registry = memory.slots(region, 1, |_| cells.take().ok_or(MemoryError::NoSlot))?;
        Ok(Self {
            registry: registry.checkout()?.share(),
            cursor: AtomicUsize::new(0),
        })
    }

    /// Claim a control only after all previous strong and Weak aliases retire.
    pub(crate) fn reserve(&self) -> Result<crate::ResponseHeaders, MemoryError> {
        let control = {
            let slice = self.registry.as_slice();
            if slice.is_empty() {
                return Err(MemoryError::NoSlot);
            }
            let start = self.cursor.fetch_add(1, Ordering::Relaxed) % slice.len();
            let mut busy = false;
            let mut selected = None;
            if let Some((head, tail)) = slice.split_at_checked(start) {
                for slot in tail.iter().chain(head.iter()) {
                    let Some(mut cell) = slot.try_lock() else {
                        busy = true;
                        continue;
                    };
                    if Arc::get_mut(&mut *cell).is_some() {
                        selected = Some(Arc::clone(&*cell));
                        break;
                    }
                }
            }
            selected.ok_or(if busy {
                MemoryError::Busy
            } else {
                MemoryError::NoSlot
            })?
        };
        let previous = {
            let mut map = control
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            (!map.is_empty()).then(|| std::mem::take(&mut *map))
        };
        let Some(previous) = previous else {
            return Ok(crate::ResponseHeaders(control));
        };
        // Keep the claim live while arbitrary old values retire. If a value's
        // destructor unwinds, restore the still-owned map before the claim drops.
        let mut restore = std::mem::DropGuard::new((control, previous), |(control, map)| {
            let displaced = {
                let mut target = control
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                std::mem::replace(&mut *target, map)
            };
            drop(displaced);
        });
        restore.1.clear();
        let (control, map) = std::mem::DropGuard::dismiss(restore);
        let displaced = {
            let mut target = control
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            std::mem::replace(&mut *target, map)
        };
        drop(displaced);
        Ok(crate::ResponseHeaders(control))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use effect::memory::{MemoryPlan, Partition};
    use http::HeaderValue;

    #[test]
    fn response_header_scan_preserves_busy_and_last_weak_owner() -> Result<(), MemoryError> {
        let region = RegionId::named("response-header-registry");
        let bytes = Bytes::new(64 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .prepare()?;
        let pool = PreparedResponseHeadersPool::prepare(&memory, region, 1)?;
        let _sealed = memory.seal();

        let scanning = pool
            .registry
            .as_slice()
            .first()
            .ok_or(MemoryError::NoSlot)?
            .try_lock()
            .ok_or(MemoryError::Busy)?;
        assert!(matches!(pool.reserve(), Err(MemoryError::Busy)));
        drop(scanning);
        let headers = pool.reserve()?.0;
        headers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert("x-fixed", HeaderValue::from_static("previous"));
        let weak = Arc::downgrade(&headers);
        drop(headers);

        assert!(weak.upgrade().is_some());
        assert!(matches!(pool.reserve(), Err(MemoryError::NoSlot)));
        drop(weak);
        let reused = pool.reserve()?.0;
        assert!(
            reused
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .is_empty()
        );
        Ok(())
    }
}
