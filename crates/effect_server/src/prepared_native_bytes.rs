//! Caller-selected native byte backing for prepared streaming copies.
use crate::partition_demand::{PartitionDemand, fixed_vector_demand, slot_pool_demand};
use bytes::{Bytes, BytesMut};
use effect::memory::{
    Bytes as MemoryBytes, FixedVector, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool,
};
use futures_util::lock::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};

/// Explicit count and maximum visible length of native backing buffers.
#[derive(Clone, Copy, Debug)]
pub struct PreparedNativeBytesCapacity {
    /// Number of independently reusable native backings.
    pub buffers: usize,
    /// Maximum visible copied fragment; actual allocator capacity may be larger.
    pub bytes_per_buffer: usize,
}
/// Startup region metadata and separately classified native allocations.
#[derive(Clone, Copy, Debug)]
pub struct PreparedNativeBytesDemand {
    /// Region-backed index and metadata, excluding region allocator overhead.
    pub region_bytes: MemoryBytes,
    /// Number of native backing buffers and separately allocated Bytes shared controls.
    pub native_buffers: usize,
    /// Requested native backing bytes; actual capacity is reported by the pool.
    pub requested_native_bytes: MemoryBytes,
    /// Zero: pool metadata and checked aliases use the caller-selected region.
    pub startup_system_arc_controls: usize,
    /// Zero: the pool does not allocate a separate System Arc payload.
    pub startup_system_arc_payload_bytes: MemoryBytes,
}
// Only try_lock is used on these private cells: no async waiter is registered,
// so the native waiter mutex inside futures_util is never initialized.
struct State {
    cells: FixedVector<'static, Mutex<BytesMut>>,
    cursor: AtomicUsize,
    actual_bytes: usize,
}
/// A finite native backing pool. Retained `Bytes` clones prevent overlapping reuse.
/// This does not provide a last-alias notification or bound foreign transport copies.
pub struct PreparedNativeBytesPool {
    state: SharedSlot<'static, State>,
    capacity: PreparedNativeBytesCapacity,
}
/// One DATA frame that owns a fragment of the prepared native backing.
pub struct PreparedNativeFrame(Bytes);
impl PreparedNativeFrame {
    pub(crate) fn into_bytes(self) -> Bytes {
        self.0
    }
}
impl PreparedNativeBytesCapacity {
    /// Compute selected-region metadata and separately requested native storage.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout if the selected metadata
    /// or native-buffer demand cannot be represented.
    pub fn demand(self) -> Result<PreparedNativeBytesDemand, MemoryError> {
        let cells = std::alloc::Layout::array::<Mutex<BytesMut>>(self.buffers)
            .map_err(|_| MemoryError::InvalidLayout)?;
        Ok(PreparedNativeBytesDemand {
            region_bytes: SlotPool::<State>::storage_bytes(1)?
                .checked_add(MemoryBytes::new(cells.size()))?,
            native_buffers: if self.bytes_per_buffer == 0 {
                0
            } else {
                self.buffers
            },
            requested_native_bytes: MemoryBytes::new(self.bytes_per_buffer)
                .checked_mul(self.buffers)?,
            startup_system_arc_controls: 0,
            startup_system_arc_payload_bytes: MemoryBytes::new(0),
        })
    }
    /// Exact fresh-partition demand (including allocator headers & alignment) for preparing
    /// this native-bytes metadata pool inside a `RegionAllocator` partition.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout if the selected capacity cannot be represented.
    pub fn partition_demand(self) -> Result<PartitionDemand, MemoryError> {
        let _ = self.demand()?;
        fixed_vector_demand::<Mutex<BytesMut>>(self.buffers)?
            .checked_add(slot_pool_demand::<State>(1)?)
    }
}
impl PreparedNativeBytesPool {
    /// Retain the pool through its existing region-owned metadata.
    ///
    /// # Errors
    ///
    /// Returns the regional metadata ownership refusal. The original pool and
    /// retained byte views remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            state: self.state.try_clone()?,
            capacity: self.capacity,
        })
    }
    /// Prepare metadata before backing. Native Vec reservation is fallible; upstream Bytes
    /// shared-control promotion remains an infallible native allocation.
    ///
    /// # Errors
    ///
    /// Propagates region allocation, layout, slot and native backing reservation
    /// failures, or an unsupported native backing conversion.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedNativeBytesCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = capacity.demand()?;
        let cells = FixedVector::prepare(memory.allocator(region)?, capacity.buffers)?;
        let mut cells = Some(cells);
        let slots = memory.slots(region, 1, |_| {
            Ok(State {
                cells: cells.take().ok_or(MemoryError::NoSlot)?,
                cursor: AtomicUsize::new(0),
                actual_bytes: 0,
            })
        })?;
        let mut state = slots.checkout()?;
        for _ in 0..capacity.buffers {
            let mut value = if capacity.bytes_per_buffer == 0 {
                BytesMut::new()
            } else {
                let mut native = Vec::new();
                native
                    .try_reserve_exact(capacity.bytes_per_buffer)
                    .map_err(|_| MemoryError::BackingAllocationFailed)?;
                let actual = native.capacity();
                native.resize(actual, 0);
                let mut value = Bytes::from(native)
                    .try_into_mut()
                    .map_err(|_| MemoryError::UnsupportedRunContract)?;
                value.clear();
                drop(value.split_to(0));
                value
            };
            state.actual_bytes = state
                .actual_bytes
                .checked_add(value.capacity())
                .ok_or(MemoryError::ArithmeticOverflow)?;
            value.clear();
            state
                .cells
                .push(Mutex::new(value))
                .map_err(|_| MemoryError::NoSlot)?;
        }
        Ok(Self {
            state: state.share(),
            capacity,
        })
    }
    /// Sum of actual native vector capacities; control headers and allocator rounding are excluded.
    #[must_use]
    pub fn actual_native_bytes(&self) -> MemoryBytes {
        MemoryBytes::new(self.state.actual_bytes)
    }
    /// Copy into available disjoint tail or uniquely reclaimed backing; never waits or grows.
    ///
    /// # Errors
    ///
    /// Returns `ValueTooLarge` if input exceeds the selected buffer bound,
    /// `Busy` if candidate metadata is locked, or `NoSlot` if retained views
    /// prevent enough backing from being reclaimed.
    pub fn try_copy(&self, input: &[u8]) -> Result<Bytes, MemoryError> {
        let len = input.len();
        if len > self.capacity.bytes_per_buffer {
            return Err(MemoryError::ValueTooLarge {
                requested: MemoryBytes::new(len),
                capacity: MemoryBytes::new(self.capacity.bytes_per_buffer),
            });
        }
        if len == 0 {
            return Ok(Bytes::new());
        }
        let cells = self.state.cells.as_slice();
        if cells.is_empty() {
            return Err(MemoryError::NoSlot);
        }
        let start = self.state.cursor.fetch_add(1, Ordering::Relaxed) % cells.len();
        let mut busy = false;
        for candidate in cells.iter().cycle().skip(start).take(cells.len()) {
            let Some(mut cell) = candidate.try_lock() else {
                busy = true;
                continue;
            };
            if cell.try_reclaim(len) {
                cell.extend_from_slice(input);
                return Ok(cell.split_to(len).freeze());
            }
        }
        Err(if busy {
            MemoryError::Busy
        } else {
            MemoryError::NoSlot
        })
    }
    /// Copy into prepared backing and retain that backing in a typed DATA frame.
    ///
    /// # Errors
    ///
    /// Returns the same selected-buffer admission refusal as [`Self::try_copy`].
    pub fn try_copy_frame(&self, input: &[u8]) -> Result<PreparedNativeFrame, MemoryError> {
        self.try_copy(input).map(PreparedNativeFrame)
    }
    /// Admit the requested length before generating a DATA frame in prepared backing.
    /// The writer runs synchronously while the backing is held and is skipped
    /// for zero-length frames and when admission fails.
    ///
    /// # Errors
    ///
    /// Returns selected-buffer admission refusal before invoking `fill`, or
    /// propagates the writer's error. Failed writes clear the unpublished portion
    /// before releasing its exclusive backing.
    pub fn try_fill_frame(
        &self,
        len: usize,
        fill: impl FnOnce(&mut [u8]) -> Result<(), MemoryError>,
    ) -> Result<PreparedNativeFrame, MemoryError> {
        self.try_fill(len, fill).map(PreparedNativeFrame)
    }
    // Only internal, deterministic encoders may use this admitted slice.
    pub(crate) fn try_fill(
        &self,
        len: usize,
        fill: impl FnOnce(&mut [u8]) -> Result<(), MemoryError>,
    ) -> Result<Bytes, MemoryError> {
        if len > self.capacity.bytes_per_buffer {
            return Err(MemoryError::ValueTooLarge {
                requested: MemoryBytes::new(len),
                capacity: MemoryBytes::new(self.capacity.bytes_per_buffer),
            });
        }
        if len == 0 {
            return Ok(Bytes::new());
        }
        let cells = self.state.cells.as_slice();
        if cells.is_empty() {
            return Err(MemoryError::NoSlot);
        }
        let start = self.state.cursor.fetch_add(1, Ordering::Relaxed) % cells.len();
        let mut busy = false;
        for candidate in cells.iter().cycle().skip(start).take(cells.len()) {
            let Some(mut cell) = candidate.try_lock() else {
                busy = true;
                continue;
            };
            if cell.try_reclaim(len) {
                struct Clear<'a>(&'a mut BytesMut);
                impl Drop for Clear<'_> {
                    fn drop(&mut self) {
                        self.0.clear();
                    }
                }
                let reset = Clear(&mut cell);
                reset.0.resize(len, 0);
                fill(reset.0.as_mut())?;
                return Ok(reset.0.split_to(len).freeze());
            }
        }
        Err(if busy {
            MemoryError::Busy
        } else {
            MemoryError::NoSlot
        })
    }
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use effect::memory::{MemoryPlan, Partition};

    #[test]
    fn dropped_pool_alias_does_not_reclaim_live_native_bytes() -> Result<(), MemoryError> {
        let region = RegionId(0);
        let capacity = MemoryBytes::new(4096);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .prepare_in(
            PROCESS_ALLOCATOR
                .active_region_allocator()
                .ok_or(MemoryError::MissingRuntimeStorage)?,
        )?;
        let pool = PreparedNativeBytesPool::prepare(
            &memory,
            region,
            PreparedNativeBytesCapacity {
                buffers: 1,
                bytes_per_buffer: 4,
            },
        )?;
        let alias = pool.try_clone()?;
        let first = alias.try_copy(b"abcd")?;
        drop(alias);
        assert_eq!(&first[..], b"abcd");
        assert!(matches!(pool.try_copy(b"x"), Err(MemoryError::NoSlot)));
        drop(first);
        assert_eq!(&pool.try_copy(b"wxyz")?[..], b"wxyz");
        Ok(())
    }
    #[test]
    fn demand_separates_region_metadata_from_native_backing_and_controls() -> Result<(), MemoryError>
    {
        let selected = PreparedNativeBytesCapacity {
            buffers: 2,
            bytes_per_buffer: 4,
        };
        let demand = selected.demand()?;
        assert_eq!(demand.native_buffers, 2);
        assert_eq!(demand.requested_native_bytes, MemoryBytes::new(8));
        assert_eq!(demand.startup_system_arc_controls, 0);
        assert_eq!(demand.startup_system_arc_payload_bytes, MemoryBytes::new(0));
        assert!(demand.region_bytes.get() > 0);
        let empty = PreparedNativeBytesCapacity {
            buffers: 2,
            bytes_per_buffer: 0,
        }
        .demand()?;
        assert_eq!(empty.native_buffers, 0);
        assert_eq!(empty.requested_native_bytes, MemoryBytes::new(0));
        Ok(())
    }

    thread_local! {
        static ALLOCATIONS: std::cell::Cell<Option<usize>> = const { std::cell::Cell::new(None) };
    }
    struct LocalCounter;
    fn allocation() {
        let _ = ALLOCATIONS.try_with(|counter| {
            if let Some(count) = counter.get() {
                counter.set(Some(count.saturating_add(1)));
            }
        });
    }
    static PROCESS_ALLOCATOR: effect::memory::ProgramAllocator =
        effect::memory::ProgramAllocator::with_process_root(effect::memory::Bytes::new(
            64 * 1024 * 1024,
        ));

    // SAFETY: every operation forwards the caller's exact allocator contract to
    // the process region. Counting uses const-initialized thread-local storage.
    unsafe impl std::alloc::GlobalAlloc for LocalCounter {
        unsafe fn alloc(&self, layout: std::alloc::Layout) -> *mut u8 {
            allocation();
            // SAFETY: forwards the valid incoming layout unchanged.
            unsafe { PROCESS_ALLOCATOR.alloc(layout) }
        }
        unsafe fn alloc_zeroed(&self, layout: std::alloc::Layout) -> *mut u8 {
            allocation();
            // SAFETY: forwards the valid incoming layout unchanged.
            unsafe { PROCESS_ALLOCATOR.alloc_zeroed(layout) }
        }
        unsafe fn realloc(
            &self,
            pointer: *mut u8,
            layout: std::alloc::Layout,
            size: usize,
        ) -> *mut u8 {
            allocation();
            // SAFETY: forwards the live pointer, original layout, and new size.
            unsafe { PROCESS_ALLOCATOR.realloc(pointer, layout, size) }
        }
        unsafe fn dealloc(&self, pointer: *mut u8, layout: std::alloc::Layout) {
            // SAFETY: forwards the live allocation and its exact layout.
            unsafe { PROCESS_ALLOCATOR.dealloc(pointer, layout) }
        }
    }
    #[global_allocator]
    static ALLOCATOR: LocalCounter = LocalCounter;

    pub fn counted<T>(run: impl FnOnce() -> T) -> (T, usize) {
        ALLOCATIONS.with(|counter| counter.set(Some(0)));
        let result = run();
        let allocations = ALLOCATIONS
            .with(|counter| counter.replace(None))
            .unwrap_or(0);
        (result, allocations)
    }

    pub fn allocation_count() -> usize {
        ALLOCATIONS.with(|counter| counter.get().unwrap_or(0))
    }

    #[test]
    fn startup_native_allocations_are_separate_and_runtime_aliasing_does_not_allocate()
    -> Result<(), MemoryError> {
        let region = RegionId(0);
        let capacity = MemoryBytes::new(8192);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .prepare_in(
            PROCESS_ALLOCATOR
                .active_region_allocator()
                .ok_or(MemoryError::MissingRuntimeStorage)?,
        )?;
        ALLOCATIONS.with(|counter| counter.set(Some(0)));
        let result = PreparedNativeBytesPool::prepare(
            &memory,
            region,
            PreparedNativeBytesCapacity {
                buffers: 2,
                bytes_per_buffer: 4,
            },
        );
        let startup = ALLOCATIONS.with(|counter| counter.replace(None));
        let pool = result?;
        // bytes 1.12.1 creates one Vec backing and one promoted shared control
        // per nonempty buffer. The regional pool metadata creates no System Arc.
        assert_eq!(startup, Some(4));
        assert_eq!(pool.actual_native_bytes(), MemoryBytes::new(8));
        ALLOCATIONS.with(|counter| counter.set(Some(0)));
        let result = (|| {
            let alias = pool.try_clone()?;
            let first = alias.try_copy(b"abcd")?;
            let retained = first.clone();
            drop(alias);
            drop(first);
            assert_eq!(&retained[..], b"abcd");
            drop(retained);
            drop(pool.try_copy(b"wxyz")?);
            Ok::<_, MemoryError>(())
        })();
        let runtime = ALLOCATIONS.with(|counter| counter.replace(None));
        result?;
        assert_eq!(runtime, Some(0));
        Ok(())
    }
    fn single_buffer() -> Result<PreparedNativeBytesPool, MemoryError> {
        let region = RegionId(0);
        let capacity = MemoryBytes::new(4096);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .prepare_in(
            PROCESS_ALLOCATOR
                .active_region_allocator()
                .ok_or(MemoryError::MissingRuntimeStorage)?,
        )?;
        PreparedNativeBytesPool::prepare(
            &memory,
            region,
            PreparedNativeBytesCapacity {
                buffers: 1,
                bytes_per_buffer: 4,
            },
        )
    }

    #[test]
    fn held_cell_reports_busy_and_releases_without_waiter_storage() -> Result<(), MemoryError> {
        let pool = single_buffer()?;
        let cell = pool
            .state
            .cells
            .as_slice()
            .first()
            .ok_or(MemoryError::NoSlot)?;
        let held = cell.try_lock().ok_or(MemoryError::Busy)?;
        ALLOCATIONS.with(|counter| counter.set(Some(0)));
        let result = pool.try_copy(b"busy");
        let allocations = ALLOCATIONS.with(|counter| counter.replace(None));
        assert!(matches!(result, Err(MemoryError::Busy)));
        assert_eq!(allocations, Some(0));
        drop(held);
        assert_eq!(&pool.try_copy(b"free")?[..], b"free");
        Ok(())
    }

    #[test]
    fn encoder_error_and_unwind_release_the_cell_and_clear_partial_output()
    -> Result<(), MemoryError> {
        let pool = single_buffer()?;
        assert!(matches!(
            pool.try_fill(4, |output| {
                output.copy_from_slice(b"fail");
                Err(MemoryError::ArithmeticOverflow)
            }),
            Err(MemoryError::ArithmeticOverflow)
        ));
        let unwound = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _ = pool.try_fill(4, |output| {
                output.copy_from_slice(b"lost");
                std::panic::resume_unwind(Box::new("encoder unwind"));
            });
        }));
        assert!(unwound.is_err());
        assert_eq!(&pool.try_copy(b"safe")?[..], b"safe");
        Ok(())
    }
}
