//! Startup-prepared request base and immutable metadata snapshot owners.
use crate::input::{RequestBase, RequestState};
use crate::partition_demand::{
    PartitionDemand, fixed_vector_demand, regional_owner_demand, slot_pool_demand,
};
use effect::memory::{
    Admission, AdmissionBundle, Bytes, CapacityUnit, FixedVector, MemoryError, PreparedMemory,
    RegionAllocator, RegionId, RegionalOwner, SharedSlot, SlotPool,
};
use std::cell::UnsafeCell;
use std::ops::Deref;
#[cfg(test)]
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

/// Immutable published request data and its quota, retired by the final counted loan.
struct Payload<T> {
    loans: AtomicUsize,
    quota: UnsafeCell<Option<AdmissionBundle<'static, 1>>>,
    value: UnsafeCell<Option<T>>,
}
// SAFETY: publication belongs to one affine vacancy; removal/quota retirement
// belong to the final atomic loan. A shared reference
// is available only through a live loan, so the last-loan removal cannot race
// with a borrow. RegionalOwner::get_mut synchronizes retirement before the next checkout.
unsafe impl<T: Send + Sync> Sync for Payload<T> {}
/// Regional strong-control payload retaining one prepared request-data slot.
struct Control<T> {
    payload: SharedSlot<'static, Payload<T>>,
}
/// Per-slot nonblocking cell holding one regional control owner.
type Cell<T> = crate::TryCell<RegionalOwner<Control<T>, RegionAllocator<'static>>>;
/// Fixed regional control registry scanned per-slot without a global lock.
type Registry<T> = FixedVector<'static, Cell<T>>;
/// Reusable prepared immutable-value storage with separately retained regional controls.
pub struct Pool<T: Send + Sync + 'static> {
    registry: SharedSlot<'static, Registry<T>>,
    cursor: AtomicUsize,
}
/// Affine reservation holding exclusive publication authority and any selected quota.
pub struct Vacancy<T: Send + Sync + 'static> {
    control: RegionalOwner<Control<T>, RegionAllocator<'static>>,
    quota: Option<AdmissionBundle<'static, 1>>,
}
/// Counted immutable payload loan that retains its control through value destruction.
pub struct Loan<T: Send + Sync + 'static> {
    control: std::mem::ManuallyDrop<RegionalOwner<Control<T>, RegionAllocator<'static>>>,
}
impl<T: Send + Sync + 'static> Pool<T> {
    /// Compute payload, registry and complete regional-control backing with checked arithmetic.
    pub(crate) fn storage_bytes(count: usize) -> Result<Bytes, MemoryError> {
        let vector =
            std::alloc::Layout::array::<Cell<T>>(count).map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<Payload<T>>::storage_bytes(count)?
            .checked_add(SlotPool::<Registry<T>>::storage_bytes(1)?)?
            .checked_add(Bytes::new(vector.size()))?
            .checked_add(
                RegionalOwner::<Control<T>, RegionAllocator<'static>>::storage_bytes()
                    .checked_mul(count)?,
            )
    }
    /// Exact fresh-partition demand (including allocator headers & alignment) for this pool.
    pub(crate) fn partition_demand(count: usize) -> Result<PartitionDemand, MemoryError> {
        slot_pool_demand::<Payload<T>>(count)?
            .checked_add(fixed_vector_demand::<Cell<T>>(count)?)?
            .checked_add(regional_owner_demand::<Control<T>>()?.checked_mul(count)?)?
            .checked_add(slot_pool_demand::<Registry<T>>(1)?)
    }
    /// Prepare empty immutable-value slots and their regional control registry at startup.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        count: usize,
    ) -> Result<Self, MemoryError> {
        let payloads = memory.slots(region, count, |_| {
            Ok(Payload {
                loans: AtomicUsize::new(0),
                quota: UnsafeCell::new(None),
                value: UnsafeCell::new(None),
            })
        })?;
        let mut controls = FixedVector::prepare(memory.allocator(region)?, count)?;
        for _ in 0..count {
            let control = RegionalOwner::try_new_in(
                Control {
                    payload: payloads.checkout()?.share(),
                },
                memory.allocator(region)?,
            )?;
            if let Err(cell) = controls.push(crate::TryCell::new(control)) {
                drop(cell);
                return Err(MemoryError::NoSlot);
            }
        }
        let mut controls = Some(controls);
        let registry = memory.slots(region, 1, |_| controls.take().ok_or(MemoryError::NoSlot))?;
        Ok(Self {
            registry: registry.checkout()?.share(),
            cursor: AtomicUsize::new(0),
        })
    }
    /// Reserve a control with no external owner and then its optional slot quota.
    /// Skips concurrently scanned slots without blocking; refuses on exhaustion or quota failure.
    pub(crate) fn reserve(
        &self,
        admission: Option<&Admission<'static, 1>>,
    ) -> Result<Vacancy<T>, MemoryError> {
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
                    if RegionalOwner::get_mut(&mut *cell).is_some() {
                        selected = Some(cell.try_clone()?);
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
        let quota = admission
            .map(|admission| admission.reserve([1], [0]))
            .transpose()?;
        Ok(Vacancy { control, quota })
    }
}
impl<T: Send + Sync + 'static> Vacancy<T> {
    #[allow(clippy::result_large_err)] // Preserve the original payload on invariant refusal.
    /// Publish this value and quota under the exclusive vacancy.
    /// An occupied or already loaned slot returns the original owned value.
    pub(crate) fn publish(mut self, value: T) -> Result<Loan<T>, T> {
        // SAFETY: the affine vacancy owns the sole external strong control.
        // No loan or slot borrow exists until the returned Loan is published.
        let slot = unsafe { &mut *self.control.payload.value.get() };
        if slot.is_some() || self.control.payload.loans.load(Ordering::Acquire) != 0 {
            return Err(value);
        }
        *slot = Some(value);
        unsafe {
            *self.control.payload.quota.get() = self.quota.take();
        }
        self.control.payload.loans.store(1, Ordering::Release);
        Ok(Loan {
            control: std::mem::ManuallyDrop::new(self.control),
        })
    }
}
impl<T: Send + Sync + 'static> Loan<T> {
    /// Retain the strong control before adding another immutable payload loan.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        let control = self.control.try_clone()?;
        // Retain the strong control before publishing its corresponding loan.
        control.payload.loans.fetch_add(1, Ordering::Relaxed);
        Ok(Self {
            control: std::mem::ManuallyDrop::new(control),
        })
    }
}
impl<T: Send + Sync + 'static> Deref for Loan<T> {
    type Target = T;
    /// Borrow immutable data whose publication precedes every live loan.
    fn deref(&self) -> &T {
        // SAFETY: publication precedes the first loan and the payload remains
        // immutable until the last live loan has retired; this borrow holds one.
        let control = &self.control;
        unsafe { (&*control.payload.value.get()).as_ref().unwrap_unchecked() }
    }
}
impl<T: Send + Sync + 'static> Drop for Loan<T> {
    /// On the last loan, retire value and control before releasing quota.
    /// Cleanup captures unwinds so all three owners are given their retirement path.
    fn drop(&mut self) {
        // Quota is declared first so control and value retire before it on unwind.
        let quota;
        // SAFETY: every Loan initializes this mandatory control once; only
        // Drop takes it, and ManuallyDrop prevents automatic second retirement.
        let control = unsafe { std::mem::ManuallyDrop::take(&mut self.control) };
        if control.payload.loans.fetch_sub(1, Ordering::AcqRel) != 1 {
            drop(control);
            return;
        }
        // SAFETY: final loan exclusively removes both values. The strong control
        // stays live through payload Drop, excluding registry reuse even on panic.
        quota = unsafe { (&mut *control.payload.quota.get()).take() };
        let value = unsafe { (&mut *control.payload.value.get()).take() };
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(|| drop(value));
        failures.capture(|| drop(control));
        failures.capture(|| drop(quota));
        failures.finish();
    }
}
/// Caller-selected simultaneously retained base requests and metadata snapshots.
#[derive(Clone, Copy, Debug)]
pub struct PreparedRequestStorageCapacity {
    /// Simultaneously retained request bodies and extension sets.
    pub requests: usize,
    /// Simultaneously retained immutable metadata snapshots.
    pub snapshots: usize,
}
impl PreparedRequestStorageCapacity {
    /// Minimum builtin metadata slots for these concurrent routing flows.
    /// Additional callback-retained snapshots require additional capacity.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow if four builtin snapshots per request cannot
    /// be represented.
    pub fn builtin_snapshots_for(requests: usize) -> Result<usize, MemoryError> {
        requests
            .checked_mul(4)
            .ok_or(MemoryError::ArithmeticOverflow)
    }
}
/// Complete region payload for inner and outer strong controls. Legacy Arc
/// demand fields are zero. Region allocator rounding, HTTP-native metadata and
/// arbitrary pointees are separate.
pub struct PreparedRequestStorageDemand {
    /// Complete regional request-base, snapshot, registry and control payload demand.
    pub region_bytes: Bytes,
    /// Required alignment of the region-owned inner strong-control headers.
    pub control_alignment: usize,
    /// Legacy startup Arc control demand; regional ownership reports zero here.
    pub startup_arc_controls: usize,
    /// Legacy startup Arc payload demand; regional ownership reports zero bytes here.
    pub startup_arc_payload_bytes: Bytes,
}
/// Strong pool capability whose allocator and complete control live in the selected region.
/// Clone retains the same immutable startup descriptor without another allocation.
pub struct PreparedRequestStorageOwner(
    RegionalOwner<PreparedRequestStoragePool, RegionAllocator<'static>>,
);
impl PreparedRequestStorageOwner {
    ///
    /// # Errors
    ///
    /// Returns the regional ownership refusal if this storage owner cannot be
    /// retained. The original storage owner remains unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(self.0.try_clone()?))
    }
}
impl Deref for PreparedRequestStorageOwner {
    type Target = PreparedRequestStoragePool;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

/// Finite request storage; native HTTP containers and cancellation are separate.
pub struct PreparedRequestStoragePool {
    roots: Pool<RequestBase>,
    snapshots: Pool<RequestState>,
    capacity: PreparedRequestStorageCapacity,
    admission: Option<Admission<'static, 1>>,
}
impl PreparedRequestStoragePool {
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout for unrepresentable
    /// request/snapshot payload and control capacities.
    pub fn demand(
        capacity: PreparedRequestStorageCapacity,
    ) -> Result<PreparedRequestStorageDemand, MemoryError> {
        Ok(PreparedRequestStorageDemand {
            region_bytes: Pool::<RequestBase>::storage_bytes(capacity.requests)?
                .checked_add(Pool::<RequestState>::storage_bytes(capacity.snapshots)?)?
                .checked_add(RegionalOwner::<Self, RegionAllocator<'static>>::storage_bytes())?,
            control_alignment:
                RegionalOwner::<Control<RequestBase>, RegionAllocator<'static>>::layout()
                    .align()
                    .max(
                        RegionalOwner::<Control<RequestState>, RegionAllocator<'static>>::layout()
                            .align(),
                    )
                    .max(RegionalOwner::<Self, RegionAllocator<'static>>::layout().align()),
            startup_arc_controls: 0,
            startup_arc_payload_bytes: Bytes::new(0),
        })
    }
    /// Exact fresh-partition demand for preparing this request-storage pool inside a
    /// `RegionAllocator` partition (including every sub-allocation header and alignment).
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout for unrepresentable capacities.
    pub fn partition_demand(
        capacity: PreparedRequestStorageCapacity,
    ) -> Result<PartitionDemand, MemoryError> {
        Pool::<RequestBase>::partition_demand(capacity.requests)?
            .checked_add(Pool::<RequestState>::partition_demand(capacity.snapshots)?)?
            .checked_add(regional_owner_demand::<Self>()?)
    }
    ///
    /// # Errors
    ///
    /// Propagates selected-region layout, allocation and control-pool setup
    /// failures. No storage owner is returned on partial preparation.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedRequestStorageCapacity,
    ) -> Result<PreparedRequestStorageOwner, MemoryError> {
        let _ = Self::demand(capacity)?;
        let roots = Pool::prepare(memory, region, capacity.requests)?;
        let snapshots = Pool::prepare(memory, region, capacity.snapshots)?;
        RegionalOwner::try_new_in(
            Self {
                roots,
                snapshots,
                capacity,
                admission: None,
            },
            memory.allocator(region)?,
        )
        .map(PreparedRequestStorageOwner)
    }
    /// Selected physical capacities; no implicit request/snapshot limit is added.
    #[must_use]
    pub const fn capacity(&self) -> PreparedRequestStorageCapacity {
        self.capacity
    }
    pub(crate) fn reserve_base(&self) -> Result<BaseVacancy, MemoryError> {
        self.roots.reserve(self.admission.as_ref()).map(BaseVacancy)
    }
    pub(crate) fn reserve_snapshot(&self) -> Result<SnapshotVacancy, MemoryError> {
        self.snapshots
            .reserve(self.admission.as_ref())
            .map(SnapshotVacancy)
    }
}
impl PreparedRequestStorageOwner {
    /// Couple each selected root or snapshot control to one Slots work unit.
    /// HTTP containers and their native or caller-owned payloads are separate.
    ///
    /// # Errors
    ///
    /// Returns `UnsupportedRunContract` if the admission unit is not Slots, or
    /// `Busy` if another strong owner prevents exclusive configuration.
    pub fn with_admission(mut self, admission: Admission<'static, 1>) -> Result<Self, MemoryError> {
        if admission.capacities()[0].unit != CapacityUnit::Slots {
            return Err(MemoryError::UnsupportedRunContract);
        }
        self.0.get_mut().ok_or(MemoryError::Busy)?.admission = Some(admission);
        Ok(self)
    }
}
/// Reserved storage for one request body and its shared extension owner.
pub struct BaseVacancy(Vacancy<RequestBase>);
/// Reserved storage for one immutable request metadata snapshot.
pub struct SnapshotVacancy(Vacancy<RequestState>);
/// Immutable loan retaining the original request base owner.
pub type BaseLoan = Loan<RequestBase>;
/// Immutable loan retaining one request metadata snapshot.
pub type SnapshotLoan = Loan<RequestState>;
impl BaseVacancy {
    #[allow(clippy::result_large_err)] // Preserve the actual initialized base on refusal.
    /// Move a request base into its reserved slot or return the same base on refusal.
    pub(crate) fn publish(self, value: RequestBase) -> Result<BaseLoan, RequestBase> {
        self.0.publish(value)
    }
}
impl SnapshotVacancy {
    #[allow(clippy::result_large_err)] // Preserve the actual initialized snapshot on refusal.
    /// Move a metadata snapshot into its reserved slot or return it on refusal.
    pub(crate) fn publish(self, value: RequestState) -> Result<SnapshotLoan, RequestState> {
        self.0.publish(value)
    }
}
/// One actual base and metadata snapshot reserved before native request work.
pub struct PreparedRequestStorageReservation {
    pub(crate) base: BaseVacancy,
    pub(crate) snapshot: SnapshotVacancy,
    pub(crate) pool: PreparedRequestStorageOwner,
}
impl PreparedRequestStorageOwner {
    /// Reserve the complete initial request backing without invoking a factory.
    pub(crate) fn reserve_request(&self) -> Result<PreparedRequestStorageReservation, MemoryError> {
        let base = self.reserve_base()?;
        let snapshot = self.reserve_snapshot()?;
        Ok(PreparedRequestStorageReservation {
            base,
            snapshot,
            pool: self.try_clone()?,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use effect::memory::{MemoryPlan, Partition, ResourceCapacity};
    use std::sync::atomic::AtomicBool;
    #[test]
    fn complete_public_pool_control_demand_is_regional_and_sharing_is_checked()
    -> Result<(), MemoryError> {
        let region = RegionId(0);
        let bytes = Bytes::new(256 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let capacity = PreparedRequestStorageCapacity {
            requests: 1,
            snapshots: 2,
        };
        let demand = PreparedRequestStoragePool::demand(capacity)?;
        let before = memory.usage(region)?.active_payload;
        let (owner, allocations) = crate::prepared_native_bytes::tests::counted(|| {
            PreparedRequestStoragePool::prepare(&memory, region, capacity)
        });
        let owner = owner?;
        assert_eq!(allocations, 0);
        assert_eq!(
            Bytes::new(memory.usage(region)?.active_payload.get() - before.get()),
            demand.region_bytes
        );
        assert_eq!(demand.startup_arc_controls, 0);
        assert_eq!(demand.startup_arc_payload_bytes, Bytes::new(0));
        assert!(demand.control_alignment <= 64);
        let admission = Admission::prepare(
            &memory,
            region,
            [ResourceCapacity {
                unit: CapacityUnit::Slots,
                work: 3,
                control: 0,
            }],
        )?;
        let alias = owner.try_clone()?;
        assert!(matches!(
            owner.with_admission(admission.try_clone()?),
            Err(MemoryError::Busy)
        ));
        let owner = alias.with_admission(admission)?;
        assert_eq!(owner.capacity().requests, 1);
        let _memory = memory.seal();
        let reservation = owner.reserve_request()?;
        drop(owner);
        drop(reservation);
        Ok(())
    }
    struct Value {
        entered: Arc<AtomicBool>,
        release: Arc<AtomicBool>,
        saw_held_quota: Arc<AtomicBool>,
        admission: Admission<'static, 1>,
        panic: bool,
    }
    impl Drop for Value {
        fn drop(&mut self) {
            self.saw_held_quota.store(
                self.admission.usage().available_work == [0],
                Ordering::Release,
            );
            self.entered.store(true, Ordering::Release);
            if self.panic {
                std::panic::resume_unwind(Box::new("request loan destructor test"));
            }
            while !self.release.load(Ordering::Acquire) {
                std::thread::yield_now();
            }
        }
    }
    #[test]
    fn cold_inner_controls_hold_quota_and_exclude_reuse_through_payload_drop()
    -> Result<(), MemoryError> {
        let region = RegionId(0);
        let bytes = Bytes::new(256 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let admission = Admission::prepare(
            &memory,
            region,
            [ResourceCapacity {
                unit: CapacityUnit::Slots,
                work: 1,
                control: 0,
            }],
        )?;
        let (pool, allocations) = crate::prepared_native_bytes::tests::counted(|| {
            Pool::<Value>::prepare(&memory, region, 1)
        });
        let pool = pool?;
        assert_eq!(allocations, 0);
        let _memory = memory.seal();
        let entered = Arc::new(AtomicBool::new(false));
        let release = Arc::new(AtomicBool::new(false));
        let held = Arc::new(AtomicBool::new(false));
        let value = Value {
            entered: entered.clone(),
            release: release.clone(),
            saw_held_quota: held.clone(),
            admission: admission.try_clone()?,
            panic: false,
        };
        let (loan, allocations) = crate::prepared_native_bytes::tests::counted(|| {
            let loan = pool
                .reserve(Some(&admission))?
                .publish(value)
                .map_err(|_| MemoryError::InvalidLayout)?;
            let alias = loan.try_clone()?;
            drop(alias);
            Ok::<_, MemoryError>(loan)
        });
        let loan = loan?;
        assert_eq!(allocations, 0);
        let child = std::thread::spawn(move || {
            crate::prepared_native_bytes::tests::counted(|| drop(loan)).1
        });
        let release_on_failure = std::mem::DropGuard::new(release.clone(), |release| {
            release.store(true, Ordering::Release);
        });
        let mut observed = false;
        for _ in 0..1_000_000 {
            if entered.load(Ordering::Acquire) {
                observed = true;
                break;
            }
            std::thread::yield_now();
        }
        assert!(observed, "payload destructor never started");
        assert!(held.load(Ordering::Acquire));
        assert_eq!(admission.usage().available_work, [0]);
        assert!(
            matches!(pool.reserve(None), Err(MemoryError::NoSlot)),
            "zero loans incorrectly allowed reuse during payload destruction"
        );
        release.store(true, Ordering::Release);
        drop(release_on_failure);
        assert_eq!(child.join().map_err(|_| MemoryError::InvalidLayout)?, 0);
        assert_eq!(admission.usage().available_work, [1]);
        drop(pool.reserve(Some(&admission))?);

        let value = Value {
            entered: Arc::new(AtomicBool::new(false)),
            release,
            saw_held_quota: held.clone(),
            admission: admission.try_clone()?,
            panic: true,
        };
        let loan = pool
            .reserve(Some(&admission))?
            .publish(value)
            .map_err(|_| MemoryError::InvalidLayout)?;
        assert!(std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(loan))).is_err());
        assert!(held.load(Ordering::Acquire));
        assert_eq!(admission.usage().available_work, [1]);
        drop(pool.reserve(Some(&admission))?);
        Ok(())
    }
}
