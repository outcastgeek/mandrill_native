//! Fixed, exclusively owned SQL result storage.
use effect::memory::{
    Admission, BackedAdmission, Bytes, CapacityUnit, FixedVector, MemoryError, PreparedMemory,
    RegionId, SlotLease, SlotPool,
};
use std::{
    alloc::Layout,
    ops::{Deref, DerefMut},
    ptr::NonNull,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
};

/// Explicit concurrent outputs and inline rows per output.
#[derive(Clone, Copy, Debug)]
pub struct PreparedSqlRowsCapacity {
    /// Simultaneously retained builders or completed outputs.
    pub outputs: usize,
    /// Maximum number of inline rows in each output.
    pub rows_per_output: usize,
}
impl PreparedSqlRowsCapacity {
    /// Actual region slot and vector element bytes; excludes allocator overhead,
    /// alignment rounding, any caller-owned `Arc` and allocations owned by A.
    ///
    /// # Errors
    /// Returns a memory error if the row layout or combined storage byte count overflows.
    pub fn demand<A: Send + 'static>(self) -> Result<Bytes, MemoryError> {
        let layout = std::alloc::Layout::array::<A>(self.rows_per_output)
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<FixedVector<'static, A>>::storage_bytes(self.outputs)?
            .checked_add(Bytes::new(layout.size()).checked_mul(self.outputs)?)
    }

    /// Exact worst-case partition bytes (including `RegionAllocator::fresh_partition_capacity`
    /// headers and alignment slack) required to prepare this row pool inside one shared region.
    ///
    /// # Errors
    /// Returns a memory error if the row layout or combined partition byte count overflows.
    pub fn partition_demand<A: Send + 'static>(self) -> Result<Bytes, MemoryError> {
        let vector_layout = std::alloc::Layout::array::<A>(self.rows_per_output)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let slots =
            crate::demand_math::slot_pool_partition_bytes::<FixedVector<'static, A>>(self.outputs)?;
        let vectors = crate::demand_math::sequential_partition_bytes(vector_layout)?
            .checked_mul(self.outputs)?;
        slots.checked_add(vectors)
    }
}

/// Startup-prepared fixed vectors for owned SQL results.
pub struct PreparedSqlRowsPool<A: Send + 'static> {
    /// Prepared reusable output vector registry.
    vectors: SlotPool<'static, FixedVector<'static, A>>,
    /// Optional slot admission coupled to each checked-out output.
    admission: Option<Admission<'static, 1>>,
}
/// Exclusive construction owner. It preserves each rejected row on refusal.
pub struct PreparedSqlRowsBuilder<A: Send + 'static> {
    /// Exclusive fixed row vector retained by this builder or output.
    rows: PreparedSqlRows<A>,
}
/// Immutable owned rows retaining the actual prepared vector lease.
pub struct PreparedSqlRows<A: Send + 'static> {
    /// Actual fixed vector lease, optionally coupled to backing admission.
    vector: SqlPreparedSlot<FixedVector<'static, A>>,
}
/// A fixed backing lease, optionally coupled to slot admission for its entire lifetime.
pub enum SqlPreparedSlot<T: Send + 'static> {
    /// A checked-out backing slot without a separate work admission charge.
    Standalone(
        /// Lease on the reserved backing slot.
        SlotLease<'static, T>,
    ),
    /// Backing and its work charge return together when the owner is dropped.
    Backed(
        /// Coupled lease and work-admission permit.
        BackedAdmission<'static, 1, SlotLease<'static, T>>,
    ),
}
impl<T: Send + 'static> SqlPreparedSlot<T> {
    /// Reserve actual backing and optional admission together, rolling back on refusal.
    pub(crate) fn checkout(
        pool: &SlotPool<'static, T>,
        admission: Option<&Admission<'static, 1>>,
    ) -> Result<Self, MemoryError> {
        match admission {
            Some(admission) => Ok(Self::Backed(
                admission.reserve_backed([1], [0], || pool.checkout())?,
            )),
            None => Ok(Self::Standalone(pool.checkout()?)),
        }
    }
}
/// Require slot-denominated admission before coupling it to a physical output.
///
/// # Errors
/// Returns `UnsupportedRunContract` when the selected resource uses another capacity unit.
pub fn validate_slot_admission(admission: &Admission<'static, 1>) -> Result<(), MemoryError> {
    if admission.capacities().first().map(|capacity| capacity.unit) != Some(CapacityUnit::Slots) {
        return Err(MemoryError::UnsupportedRunContract);
    }
    Ok(())
}
impl<T: Send + 'static> Deref for SqlPreparedSlot<T> {
    type Target = T;
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Standalone(vector) => vector,
            Self::Backed(vector) => vector.owner(),
        }
    }
}
impl<T: Send + 'static> DerefMut for SqlPreparedSlot<T> {
    fn deref_mut(&mut self) -> &mut Self::Target {
        match self {
            Self::Standalone(vector) => vector,
            Self::Backed(vector) => vector.slot_value_mut(),
        }
    }
}
impl<A: Send + 'static> PreparedSqlRowsPool<A> {
    /// Requested region slot and vector bytes for `capacity` (excluding allocator overhead).
    ///
    /// # Errors
    /// Returns a memory error if the row layout or combined storage byte count overflows.
    pub fn storage_bytes(capacity: PreparedSqlRowsCapacity) -> Result<Bytes, MemoryError> {
        capacity.demand::<A>()
    }

    /// Exact worst-case partition bytes (including allocator headers and alignment slack)
    /// for preparing `capacity` in one shared region.
    ///
    /// # Errors
    /// Returns a memory error if the row layout or combined partition byte count overflows.
    pub fn partition_demand(capacity: PreparedSqlRowsCapacity) -> Result<Bytes, MemoryError> {
        capacity.partition_demand::<A>()
    }

    /// Prepare every vector in the selected region before operations begin.
    ///
    /// # Errors
    /// Returns a memory error if the requested layout is invalid or the selected region cannot prepare every vector.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedSqlRowsCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = capacity.demand::<A>()?;
        let vectors = memory.slots(region, capacity.outputs, |_| {
            FixedVector::prepare(memory.allocator(region)?, capacity.rows_per_output)
        })?;
        Ok(Self {
            vectors,
            admission: None,
        })
    }
    /// Retain the same prepared output authority without allocating a caller `Arc`
    /// or copying any live row. Both registry and optional admission are checked.
    ///
    /// # Errors
    /// Returns a retention error if the vector registry or selected admission owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            vectors: self.vectors.try_clone()?,
            admission: self
                .admission
                .as_ref()
                .map(Admission::try_clone)
                .transpose()?,
        })
    }
    /// Couple each checked-out output slot to one unit of work admission.
    /// The selected coordinator must describe one slot resource; this does not
    /// account for memory owned by a row value or its pointees.
    ///
    /// # Errors
    /// Returns `MemoryError::UnsupportedRunContract` unless the admission resource uses slot units.
    pub fn with_admission(mut self, admission: Admission<'static, 1>) -> Result<Self, MemoryError> {
        validate_slot_admission(&admission)?;
        self.admission = Some(admission);
        Ok(self)
    }
    /// Claim one actual empty output vector.
    ///
    /// # Errors
    /// Returns a memory error if no output slot or selected work admission is available.
    pub fn reserve(&self) -> Result<PreparedSqlRowsBuilder<A>, MemoryError> {
        let vector = SqlPreparedSlot::checkout(&self.vectors, self.admission.as_ref())?;
        Ok(PreparedSqlRowsBuilder {
            rows: PreparedSqlRows { vector },
        })
    }
}
/// Retire every initialized element before propagating collected drop panics.
fn drain<A>(vector: &mut FixedVector<'_, A>) {
    let mut failures = effect::__private::CleanupUnwinds::new();
    while let Some(value) = vector.pop() {
        failures.capture(move || drop(value));
    }
    failures.finish();
}
impl<A: Send + 'static> PreparedSqlRowsBuilder<A> {
    /// Reverse initialized rows in place without replacing the retained backing.
    pub(crate) fn reverse(&mut self) {
        self.rows.reverse();
    }
    /// Borrow an initialized row exclusively while retaining this output lease.
    pub(crate) fn get_mut(&mut self, index: usize) -> Option<&mut A> {
        self.rows.vector.as_mut_slice().get_mut(index)
    }
    /// Move out the final initialized row, keeping the underlying vector lease.
    pub(crate) fn pop(&mut self) -> Option<A> {
        self.rows.vector.pop()
    }
    /// Number of initialized rows.
    #[must_use]
    pub fn len(&self) -> usize {
        self.rows.vector.len()
    }
    /// Whether the builder is empty.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
    /// Physical maximum row count.
    #[must_use]
    pub fn capacity(&self) -> usize {
        self.rows.vector.capacity()
    }
    /// Available row positions.
    #[must_use]
    pub fn remaining(&self) -> usize {
        self.capacity() - self.len()
    }
    /// Push one row or return the unchanged value when full.
    ///
    /// # Errors
    /// Returns the unchanged row when the fixed vector is full.
    pub fn try_push(&mut self, value: A) -> Result<(), A> {
        self.rows.vector.push(value)
    }
    /// Check physical capacity before consuming the source through its conversion callback.
    pub(crate) fn try_push_mapped<U>(
        &mut self,
        value: U,
        convert: impl FnOnce(U) -> A,
    ) -> Result<(), U> {
        self.rows.vector.push_mapped(value, convert)
    }
    /// Transfer the same actual vector lease into an immutable result.
    #[must_use]
    pub fn finish(self) -> PreparedSqlRows<A> {
        self.rows
    }
}
impl<A: Send + 'static> PreparedSqlRows<A> {
    /// Reverse initialized rows in place without replacing the retained backing.
    pub(crate) fn reverse(&mut self) {
        self.vector.as_mut_slice().reverse();
    }
    /// Move out the final initialized row, keeping the underlying vector lease.
    pub(crate) fn pop(&mut self) -> Option<A> {
        self.vector.pop()
    }
    /// Append within fixed capacity or return the untouched rejected value.
    pub(crate) fn try_push(&mut self, value: A) -> Result<(), A> {
        self.vector.push(value)
    }
    /// Borrow an initialized row exclusively while retaining this output lease.
    pub(crate) fn get_mut(&mut self, index: usize) -> Option<&mut A> {
        self.vector.as_mut_slice().get_mut(index)
    }
    /// Borrow rows in their insertion order.
    #[must_use]
    pub fn as_slice(&self) -> &[A] {
        self.vector.as_slice()
    }
    /// Number of retained rows.
    #[must_use]
    pub fn len(&self) -> usize {
        self.vector.len()
    }
    /// Whether there are no retained rows.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.vector.is_empty()
    }
    /// Iterate borrowed rows in order.
    pub fn iter(&self) -> std::slice::Iter<'_, A> {
        self.as_slice().iter()
    }
}
impl<'a, A: Send + 'static> IntoIterator for &'a PreparedSqlRows<A> {
    type Item = &'a A;
    type IntoIter = std::slice::Iter<'a, A>;

    fn into_iter(self) -> Self::IntoIter {
        self.iter()
    }
}
impl<A: Send + 'static> Drop for PreparedSqlRows<A> {
    fn drop(&mut self) {
        drain(&mut self.vector);
    }
}

/// Setup failure for prepared native row backing.
#[derive(Debug)]
pub enum PreparedNativeRowsError {
    /// The selected memory region could not be opened.
    Region(
        /// Reason the selected region could not be opened.
        effect::memory::MemoryError,
    ),
    /// The row pool's requested backing could not be prepared.
    Rows(
        /// Reason the native row pool could not be prepared.
        sqlx::PreparedTursoRowMemoryError,
    ),
}
impl std::fmt::Display for PreparedNativeRowsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Region(error) => error.fmt(f),
            Self::Rows(error) => error.fmt(f),
        }
    }
}
impl std::error::Error for PreparedNativeRowsError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Region(error) => Some(error),
            Self::Rows(error) => Some(error),
        }
    }
}
/// Exact worst-case partition bytes (including allocator headers and alignment slack)
/// required to call [`prepare_native_rows`] for `capacity` in one region.
///
/// # Errors
/// Returns a driver row error if any layout or combined partition byte count overflows.
pub fn prepare_native_rows_partition_demand(
    capacity: sqlx::PreparedTursoRowsCapacity,
) -> Result<Bytes, PreparedNativeRowsError> {
    capacity
        .partition_demand::<effect::memory::RegionAllocator<'static>>(|layout| {
            crate::demand_math::sequential_partition_bytes(layout)
                .map(Bytes::get)
                .map_err(|_| sqlx::PreparedTursoRowMemoryError::ArithmeticOverflow)
        })
        .map(Bytes::new)
        .map_err(PreparedNativeRowsError::Rows)
}

/// Prepare actual retained native row backing from the selected memory region.
///
/// # Errors
/// Returns a region error when allocator selection fails, or a driver row error if native backing cannot be prepared.
pub fn prepare_native_rows(
    memory: &effect::memory::PreparedMemory<'static>,
    region: effect::memory::RegionId,
    capacity: sqlx::PreparedTursoRowsCapacity,
) -> Result<sqlx::PreparedTursoRowsPool, PreparedNativeRowsError> {
    let allocator = memory
        .allocator(region)
        .map_err(PreparedNativeRowsError::Region)?;
    sqlx::PreparedTursoRowsPool::prepare(allocator, capacity).map_err(PreparedNativeRowsError::Rows)
}

/// Shared ownership of prepared driver row backing selected by the kernel.
type DriverRows = Arc<sqlx::PreparedTursoRowsPool>;
/// One independently admitted driver row pool and its exclusive checkout flag.
struct RowLane {
    /// Atomic lane checkout flag released only after cursor backing retirement.
    in_use: AtomicBool,
    /// Private prepared driver row registry serving this cursor lane.
    driver: sqlx::PreparedTursoRowsPool,
}

/// Fixed cursor lanes with one private driver row registry per lane.
pub struct PreparedSqlRowLanes {
    /// Immutable fixed lane registry retained by all checked-out lane leases.
    lanes: FixedVector<'static, RowLane>,
    /// Rotating start index spreading concurrent checkouts across lanes.
    cursor: AtomicUsize,
}

/// Startup backing for exclusive native row lanes.
#[derive(Clone, Copy, Debug)]
pub struct PreparedSqlRowLanesDemand {
    /// Requested lane control and driver vector bytes.
    pub region_bytes: Bytes,
    /// Worst-case partition bytes (including allocator headers and alignment slack) for all lanes.
    pub partition_bytes: Bytes,
    /// Additional native pool Arcs per lane; zero because descriptors are inline.
    pub lane_pool_controls: usize,
    /// Payload layout of each native pool `Arc`.
    pub lane_pool_payload: Layout,
    /// Driver layouts and startup control count for one lane.
    pub driver_per_lane: sqlx::PreparedTursoRowsDemand,
}

impl PreparedSqlRowLanes {
    /// Calculate requested storage and exact worst-case partition bytes.
    ///
    /// # Errors
    /// Returns a region or driver layout error if the requested lane demand cannot be represented.
    pub fn demand(
        lanes: usize,
        per_lane: sqlx::PreparedTursoRowsCapacity,
    ) -> Result<PreparedSqlRowLanesDemand, PreparedNativeRowsError> {
        let driver_per_lane = per_lane
            .demand::<effect::memory::RegionAllocator<'static>>()
            .map_err(PreparedNativeRowsError::Rows)?;
        let driver_partition_per_lane = prepare_native_rows_partition_demand(per_lane)?;
        let (region_bytes, partition_bytes) = (|| {
            let index = Layout::array::<RowLane>(lanes).map_err(|_| MemoryError::InvalidLayout)?;
            let per_lane_raw = Bytes::new(driver_per_lane.requested_vector_bytes);
            let region_bytes =
                Bytes::new(index.size()).checked_add(per_lane_raw.checked_mul(lanes)?)?;
            let index_partition = crate::demand_math::sequential_partition_bytes(index)?;
            let partition_bytes =
                index_partition.checked_add(driver_partition_per_lane.checked_mul(lanes)?)?;
            Ok((region_bytes, partition_bytes))
        })()
        .map_err(PreparedNativeRowsError::Region)?;
        Ok(PreparedSqlRowLanesDemand {
            region_bytes,
            partition_bytes,
            lane_pool_controls: 0,
            lane_pool_payload: Layout::new::<sqlx::PreparedTursoRowsPool>(),
            driver_per_lane,
        })
    }

    /// Exact worst-case partition bytes (including allocator headers and alignment slack)
    /// for preparing `lanes` exclusive native row lanes in one region.
    ///
    /// # Errors
    /// Returns a region or driver layout error if the requested lane demand cannot be represented.
    pub fn partition_demand(
        lanes: usize,
        per_lane: sqlx::PreparedTursoRowsCapacity,
    ) -> Result<Bytes, PreparedNativeRowsError> {
        Self::demand(lanes, per_lane).map(|demand| demand.partition_bytes)
    }

    /// Build independent driver row registries before the memory region is sealed.
    ///
    /// # Errors
    /// Returns a region or driver row error if the lane descriptors or native backing cannot be prepared.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        lanes: usize,
        per_lane: sqlx::PreparedTursoRowsCapacity,
    ) -> Result<Self, PreparedNativeRowsError> {
        Self::demand(lanes, per_lane)?;
        let region_error = PreparedNativeRowsError::Region;
        let allocator = memory.allocator(region).map_err(region_error)?;
        let mut prepared = FixedVector::prepare(allocator, lanes).map_err(region_error)?;
        for _ in 0..lanes {
            let lane = RowLane {
                in_use: AtomicBool::new(false),
                driver: prepare_native_rows(memory, region, per_lane)?,
            };
            prepared
                .push(lane)
                .map_err(|_| region_error(MemoryError::NoSlot))?;
        }
        Ok(Self {
            lanes: prepared,
            cursor: AtomicUsize::new(0),
        })
    }

    #[expect(
        clippy::result_large_err,
        reason = "preserves the owned SQL error representation"
    )]
    /// Claim an idle lane and reserve its driver cursor, preserving typed admission failures.
    fn reserve(self: &Arc<Self>) -> Result<ReservedNativeRows, crate::SqlError> {
        let lanes = self.lanes.as_slice();
        if lanes.is_empty() {
            return Err(crate::SqlError::Memory(MemoryError::NoSlot));
        }
        let start = self.cursor.fetch_add(1, Ordering::Relaxed) % lanes.len();
        let (head, tail) = lanes.split_at_checked(start).unwrap_or((&[], lanes));
        let mut backing_exhausted = false;
        for lane in tail.iter().chain(head) {
            if lane.in_use.load(Ordering::Relaxed) {
                continue;
            }
            if lane
                .in_use
                .compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed)
                .is_err()
            {
                continue;
            }
            let lease = RowLaneLease {
                _owner: self.clone(),
                in_use: NonNull::from(&lane.in_use),
            };
            match lane.driver.reserve_cursor() {
                Ok(permit) => {
                    return Ok(ReservedNativeRows {
                        permit,
                        lane: Some(lease),
                    });
                }
                Err(sqlx::PreparedTursoRowMemoryError::NoSlot) => backing_exhausted = true,
                Err(error) => return Err(crate::SqlError::PreparedRow(error)),
            }
        }
        if backing_exhausted {
            Err(crate::SqlError::PreparedRow(
                sqlx::PreparedTursoRowMemoryError::NoSlot,
            ))
        } else {
            Err(crate::SqlError::Memory(MemoryError::NoSlot))
        }
    }
}

#[derive(Clone)]
/// Select shared driver backing or independently admitted prepared row lanes.
pub enum NativeRows {
    /// All cursors reserve from the same prepared driver registry.
    Shared(
        /// Backing shared by cursors through the driver registry.
        DriverRows,
    ),
    /// Each admitted cursor holds an exclusive lane and that lane's backing.
    Lanes(
        /// Owner of the independently admitted row lanes.
        Arc<PreparedSqlRowLanes>,
    ),
}
impl NativeRows {
    #[expect(
        clippy::result_large_err,
        reason = "preserves the owned SQL error representation"
    )]
    /// Reserve a cursor's unopened backing and retain any lane until cursor retirement.
    pub(crate) fn reserve(&self) -> Result<ReservedNativeRows, crate::SqlError> {
        match self {
            Self::Shared(pool) => {
                let permit = pool
                    .reserve_cursor()
                    .map_err(crate::SqlError::PreparedRow)?;
                Ok(ReservedNativeRows { permit, lane: None })
            }
            Self::Lanes(lanes) => lanes.reserve(),
        }
    }
}

/// Exclusive lane ownership retaining the immutable lane registry through release.
/// The drop path makes the lane available only after its cursor backing has retired.
pub struct RowLaneLease {
    /// Retained lane registry keeping the projected checkout flag alive.
    _owner: Arc<PreparedSqlRowLanes>,
    /// Atomic lane checkout flag released only after cursor backing retirement.
    in_use: NonNull<AtomicBool>,
}
// SAFETY: reserve projects the acquired lane's atomic flag from the same fixed
// vector retained by _owner. The vector is immutable after preparation, so its
// entries cannot move or be destroyed while this owner survives. Transferring
// the lease only transfers its release operation on that thread-safe atomic;
// the retained Arc must itself remain Send + Sync.
unsafe impl Send for RowLaneLease where Arc<PreparedSqlRowLanes>: Send + Sync {}
// SAFETY: sharing the lease exposes no flag mutation except the atomic store
// on unique drop. The same retained owner and stable projection remain live,
// and the Arc's own thread-safety bounds are preserved.
unsafe impl Sync for RowLaneLease where Arc<PreparedSqlRowLanes>: Send + Sync {}
impl Drop for RowLaneLease {
    fn drop(&mut self) {
        // SAFETY: this pointer is the flag of the successfully acquired lane;
        // _owner retains its immutable fixed backing until after this release.
        unsafe { self.in_use.as_ref() }.store(false, Ordering::Release);
    }
}

/// Unopened cursor backing together with optional lane ownership.
/// Field drop order returns the native reservation before publishing the lane as free.
pub struct ReservedNativeRows {
    // Unopened backing returns to its registry before the lane becomes available.
    /// Reserved unopened cursor backing returned before lane release.
    pub(crate) permit: sqlx::PreparedTursoCursorReservation,
    /// Optional exclusive lane retained for the cursor backing lifetime.
    pub(crate) lane: Option<RowLaneLease>,
}
