//! Explicit pre-business construction sites. The registry stores actual typed
//! region owners, not authority inferred from keys or an unpublished R value.
use super::{
    Bytes, Deref, FramePool, Layout, MemoryError, Mutex, Ordering, PhantomData, PreparedMemory,
    PreparedRunContext, PreparedRunDemand, RegionId, SlotPool, retention,
};
use crate::memory::{FixedVector, RetainedFrameValue, SharedRuntimeFrame, SlotLease};
use std::any::TypeId;

/// Prepared construction location with a concrete backing requirement.
pub(super) struct Site {
    /// Identity used to look up or validate this record.
    key: u64,
    /// Kind of operation represented by this record.
    kind: TypeId,
    /// Whether a consumer has already claimed this value.
    claimed: bool,
    /// Ownership handle keeping the referenced backing alive.
    owner: SharedRuntimeFrame,
    /// Operation bound to its selected environment or scope.
    bound: fn(&SharedRuntimeFrame) -> bool,
}
/// Ownership of one checked-out execution or construction lane.
pub(super) struct Lane {
    /// Provisioned backing slots for this operation.
    slots: SlotLease<'static, FixedVector<'static, Option<Site>>>,
}
impl Deref for Lane {
    /// Value reached through the retained owner.
    type Target = FixedVector<'static, Option<Site>>;
    /// Borrow the value through this retained owner.
    fn deref(&self) -> &Self::Target {
        &self.slots
    }
}
impl std::ops::DerefMut for Lane {
    /// Borrow the exclusively owned value for mutation.
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.slots
    }
}
/// Borrows the still-owned lane storage. Iterator advancement and `Option::take`
/// both happen before user destruction, so one unwind resumes at the NEXT empty-
/// safe slot. Array length/capacity are unchanged and no allocation is needed.
struct LaneDrain<'a> {
    /// Number of remaining records or phases to process.
    remaining: std::slice::IterMut<'a, Option<Site>>,
}
impl LaneDrain<'_> {
    /// Process the queued work and retire entries as they complete.
    fn drain(&mut self) {
        for slot in self.remaining.by_ref() {
            let site = slot.take();
            drop(site);
        }
    }
}
impl Drop for LaneDrain<'_> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        // Continue after one payload panic; a second panic during this unwind
        // retains ordinary Rust double-panic behavior. Do not catch or swallow.
        self.drain();
    }
}
impl Drop for Lane {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        // This local guard is destroyed before Lane's SlotLease field, including
        // on unwind. Every remaining site is taken before the reusable lease can
        // return. Callers have already detached the lane from metadata gates.
        let mut drain = LaneDrain {
            remaining: self.slots.as_mut_slice().iter_mut(),
        };
        drain.drain();
    }
}
/// Startup-provisioned per-invocation construction registry. Site count/capacity
/// is explicitly supplied; no ambient registry or post-seal growth exists.
pub struct PreparedConstructionPool {
    /// Provisioned lanes available to the runtime owner.
    lanes: SlotPool<'static, FixedVector<'static, Option<Site>>>,
}
impl PreparedConstructionPool {
    ///
    /// # Errors
    ///
    /// Propagates selected-region allocation, layout and lane/site storage
    /// construction failures.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        runs: usize,
        sites: usize,
    ) -> Result<Self, MemoryError> {
        let lanes = memory.slots(region, runs, |_| {
            let mut slots = FixedVector::prepare(memory.allocator(region)?, sites)?;
            for _ in 0..sites {
                slots.push_reserved(None);
            }
            Ok(slots)
        })?;
        Ok(Self { lanes })
    }
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout for unrepresentable run
    /// and site capacities.
    pub fn storage_bytes(runs: usize, sites: usize) -> Result<Bytes, MemoryError> {
        SlotPool::<FixedVector<'static, Option<Site>>>::storage_bytes(runs)?.checked_add(
            Bytes::new(
                std::alloc::Layout::array::<Option<Site>>(sites)
                    .map_err(|_| MemoryError::InvalidLayout)?
                    .size(),
            )
            .checked_mul(runs)?,
        )
    }
    /// Acquire one entry from the provisioned backing.
    pub(super) fn checkout(&self) -> Result<Lane, MemoryError> {
        Ok(Lane {
            slots: self.lanes.try_checkout()?,
        })
    }
}
/// Callback checking the supplied input against the selected contract.
type Validator<T> = fn(&T) -> Result<(), MemoryError>;
/// Tracks the backing and lifecycle of a prepared construction lane.
struct ConstructionCell<T> {
    /// Owned value or retained view used by this state.
    value: Option<T>,
    /// Callback that validates the selected input.
    validator: Option<Validator<T>>,
}
/// Owned backing retained for this execution step.
type Record<T, A, E> = RetainedFrameValue<Mutex<ConstructionCell<T>>, PreparedRunContext<A, E>>;
/// Access the typed cell while the lane retains its backing.
fn cell<T: Send + 'static, A: Send + 'static, E: Send + 'static>(
    owner: &SharedRuntimeFrame,
) -> &Mutex<ConstructionCell<T>> {
    // SAFETY: constructors pair exact Record type with this accessor. Registry
    // lookup checks T, and each registry belongs to one actual typed root A/E.
    unsafe { Record::<T, A, E>::value_pointer(owner.pointer().cast()).as_ref() }
}
/// Check whether this lane has a bound construction value.
fn bound<T: Send + 'static, A: Send + 'static, E: Send + 'static>(
    owner: &SharedRuntimeFrame,
) -> bool {
    cell::<T, A, E>(owner)
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .value
        .is_some()
}
/// Linear vacancy for actual foreign construction. Capacity and node/consumer
/// owners exist before constructing T. Install does not perform another checkout.
pub struct ConstructionVacancy<T: Send + 'static, A: Send + 'static, E: Send + 'static> {
    /// Ownership handle keeping the referenced backing alive.
    owner: SharedRuntimeFrame,
    /// Execution context retained across this operation.
    context: PreparedRunContext<A, E>,
    /// Counted consumer retained to keep the invocation alive.
    _consumer: retention::OutputLease<A, E>,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> T>,
}
impl<T: Send + 'static, A: Send + 'static, E: Send + 'static> ConstructionVacancy<T, A, E> {
    ///
    /// # Errors
    ///
    /// Returns the refusal with the original value if the run is closed, this
    /// vacancy is already bound, or its installed validator rejects the value.
    /// The value is published only after these checks succeed.
    pub fn install(self, value: T) -> Result<(), (MemoryError, T)> {
        if self.context.root.closed.load(Ordering::Acquire) {
            return Err((MemoryError::Closed, value));
        }
        let mut slot = cell::<T, A, E>(&self.owner)
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if slot.value.is_some() {
            return Err((MemoryError::ConstructionAlreadyBound, value));
        }
        if let Some(validate) = slot.validator
            && let Err(error) = validate(&value)
        {
            return Err((error, value));
        }
        slot.value = Some(value);
        drop(slot);
        Ok(())
    }
}
/// Typed handle to a pre-reserved construction cell owned by the invocation.
pub struct ConstructionValue<T: Send + 'static> {
    /// Ownership handle keeping the referenced backing alive.
    owner: SharedRuntimeFrame,
    /// Storage cell retained by this owner.
    cell: for<'a> fn(&'a SharedRuntimeFrame) -> &'a Mutex<ConstructionCell<T>>,
}
impl<T: Send + 'static> ConstructionValue<T> {
    /// Compute the layout required by the retained concrete state.
    pub(crate) const fn layout<A: Send + 'static, E: Send + 'static>() -> Layout {
        Layout::new::<Record<T, A, E>>()
    }
    /// Expose the native handle paired with this construction value.
    pub(crate) fn native<A: Send + 'static, E: Send + 'static>(
        frames: &FramePool<'static>,
        context: &PreparedRunContext<A, E>,
        factory: impl FnOnce() -> Result<T, MemoryError>,
    ) -> Result<Self, MemoryError> {
        let frame = frames.reserve::<Record<T, A, E>>()?;
        let context = context.try_clone()?;
        let value = factory()?;
        Ok(Self {
            owner: frame.share_parts(
                Mutex::new(ConstructionCell {
                    value: Some(value),
                    validator: None,
                }),
                context,
            ),
            cell: cell::<T, A, E>,
        })
    }
    /// Validate backing against the selected construction authority.
    pub(crate) fn validate_with(
        &self,
        validator: fn(&T) -> Result<(), MemoryError>,
    ) -> Result<(), MemoryError> {
        let mut slot = (self.cell)(&self.owner)
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(value) = &slot.value {
            validator(value)?;
        }
        if slot.validator.is_some() {
            return Err(MemoryError::UnsupportedRunContract);
        }
        slot.validator = Some(validator);
        drop(slot);
        Ok(())
    }
    /// Transfer the stored value out of its owner.
    pub(crate) fn take(self) -> Result<T, MemoryError> {
        let value = (self.cell)(&self.owner)
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .value
            .take();
        value.ok_or(MemoryError::ConstructionUnbound)
    }
}
/// Type-level site declaration; tuples form finite native construction shapes.
pub struct ConstructionSite<T, const KEY: u64>(
    /// Tracks the type of payload admitted at this construction site.
    PhantomData<fn() -> T>,
);
/// Describe one typed construction location in a closed root construction shape.
#[must_use]
pub fn construction_site<T, const KEY: u64>() -> ConstructionSite<T, KEY> {
    ConstructionSite(PhantomData)
}
/// Sealing traits for the concrete descriptions accepted by this module.
mod sealed {
    /// Private implementation boundary preventing external implementations of this contract.
    pub trait Sealed {}
}
/// Closed construction layout describing typed vacancies reserved before application work.
pub trait ConstructionShape: sealed::Sealed + Send + Sync + 'static {
    /// Typed construction vacancies reserved for this root output and error type.
    type Vacancies<A: Send + 'static, E: Send + 'static>;
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow if the shape's construction-site count
    /// cannot be represented.
    fn sites() -> Result<usize, MemoryError>;
    ///
    /// # Errors
    ///
    /// Returns layout or arithmetic errors if the shape's typed construction
    /// demand cannot be represented.
    fn demand<A: Send + 'static, E: Send + 'static>() -> Result<PreparedRunDemand, MemoryError>;
    ///
    /// # Errors
    ///
    /// Propagates context, frame and construction-site admission refusals before
    /// foreign values are installed.
    fn reserve<A: Send + 'static, E: Send + 'static>(
        context: &PreparedRunContext<A, E>,
        frames: &FramePool<'static>,
    ) -> Result<Self::Vacancies<A, E>, MemoryError>;
}
impl<T: Send + 'static, const KEY: u64> sealed::Sealed for ConstructionSite<T, KEY> {}
impl<T: Send + 'static, const KEY: u64> ConstructionShape for ConstructionSite<T, KEY> {
    /// Prepared slots retained before publishing the operation.
    type Vacancies<A: Send + 'static, E: Send + 'static> = ConstructionVacancy<T, A, E>;
    /// Compute the reservation sites needed by the concrete description.
    fn sites() -> Result<usize, MemoryError> {
        Ok(1)
    }
    /// Compute the prepared backing demand for the selected operation.
    fn demand<A: Send + 'static, E: Send + 'static>() -> Result<PreparedRunDemand, MemoryError> {
        Ok(PreparedRunDemand {
            frame_layout: Layout::new::<Record<T, A, E>>(),
            frames_per_run: 1,
            record_payload: Bytes::new(0),
            panic_sites: 0,
        })
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<A: Send + 'static, E: Send + 'static>(
        context: &PreparedRunContext<A, E>,
        frames: &FramePool<'static>,
    ) -> Result<Self::Vacancies<A, E>, MemoryError> {
        let record = frames.reserve::<Record<T, A, E>>()?;
        let context = context.try_clone()?;
        let consumer = retention::OutputLease::acquire(context.root.try_clone()?)?;
        let owner = record.share_parts(
            Mutex::new(ConstructionCell {
                value: None,
                validator: None,
            }),
            context.try_clone()?,
        );
        let bank_owner = owner.try_clone()?;
        {
            let mut registry = context
                .root
                .construction
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let lane = registry
                .as_mut()
                .ok_or(MemoryError::MissingRuntimeStorage)?;
            if lane.as_slice().iter().flatten().any(|site| site.key == KEY) {
                return Err(MemoryError::ConstructionDuplicateKey(KEY));
            }
            let slot = lane
                .as_mut_slice()
                .iter_mut()
                .find(|site| site.is_none())
                .ok_or(MemoryError::NoSlot)?;
            *slot = Some(Site {
                key: KEY,
                kind: TypeId::of::<T>(),
                claimed: false,
                owner: bank_owner,
                bound: bound::<T, A, E>,
            });
            drop(registry);
        }
        Ok(ConstructionVacancy {
            owner,
            context,
            _consumer: consumer,
            marker: PhantomData,
        })
    }
}
impl sealed::Sealed for () {}
impl ConstructionShape for () {
    /// Prepared slots retained before publishing the operation.
    type Vacancies<A: Send + 'static, E: Send + 'static> = ();
    /// Compute the reservation sites needed by the concrete description.
    fn sites() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Compute the prepared backing demand for the selected operation.
    fn demand<A: Send + 'static, E: Send + 'static>() -> Result<PreparedRunDemand, MemoryError> {
        Ok(PreparedRunDemand {
            frame_layout: Layout::new::<()>(),
            frames_per_run: 0,
            record_payload: Bytes::new(0),
            panic_sites: 0,
        })
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<A: Send + 'static, E: Send + 'static>(
        _context: &PreparedRunContext<A, E>,
        _frames: &FramePool<'static>,
    ) -> Result<(), MemoryError> {
        Ok(())
    }
}
impl<L: ConstructionShape, R: ConstructionShape> sealed::Sealed for (L, R) {}
impl<L: ConstructionShape, R: ConstructionShape> ConstructionShape for (L, R) {
    /// Prepared slots retained before publishing the operation.
    type Vacancies<A: Send + 'static, E: Send + 'static> = (L::Vacancies<A, E>, R::Vacancies<A, E>);
    /// Compute the reservation sites needed by the concrete description.
    fn sites() -> Result<usize, MemoryError> {
        L::sites()?
            .checked_add(R::sites()?)
            .ok_or(MemoryError::ArithmeticOverflow)
    }
    /// Compute the prepared backing demand for the selected operation.
    fn demand<A: Send + 'static, E: Send + 'static>() -> Result<PreparedRunDemand, MemoryError> {
        let left = L::demand::<A, E>()?;
        let right = R::demand::<A, E>()?;
        Ok(PreparedRunDemand {
            frame_layout: Layout::from_size_align(
                left.frame_layout.size().max(right.frame_layout.size()),
                left.frame_layout.align().max(right.frame_layout.align()),
            )
            .map_err(|_| MemoryError::InvalidLayout)?
            .pad_to_align(),
            frames_per_run: left
                .frames_per_run
                .checked_add(right.frames_per_run)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            record_payload: left.record_payload.checked_add(right.record_payload)?,
            panic_sites: left
                .panic_sites
                .checked_add(right.panic_sites)
                .ok_or(MemoryError::ArithmeticOverflow)?,
        })
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<A: Send + 'static, E: Send + 'static>(
        context: &PreparedRunContext<A, E>,
        frames: &FramePool<'static>,
    ) -> Result<Self::Vacancies<A, E>, MemoryError> {
        Ok((L::reserve(context, frames)?, R::reserve(context, frames)?))
    }
}
impl<A: Send + 'static, E: Send + 'static> PreparedRunContext<A, E> {
    /// Reserve and initialize the concrete construction value.
    pub(crate) fn construction_value<T: Send + 'static>(
        &self,
        key: u64,
    ) -> Result<ConstructionValue<T>, MemoryError> {
        let mut registry = self
            .root
            .construction
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let lane = registry
            .as_mut()
            .ok_or(MemoryError::MissingRuntimeStorage)?;
        let site = lane
            .as_mut_slice()
            .iter_mut()
            .flatten()
            .find(|site| site.key == key)
            .ok_or(MemoryError::ConstructionMissingKey(key))?;
        if site.kind != TypeId::of::<T>() {
            return Err(MemoryError::ConstructionTypeMismatch(key));
        }
        if site.claimed {
            return Err(MemoryError::ConstructionAlreadyClaimed(key));
        }
        let owner = site.owner.try_clone()?;
        site.claimed = true;
        drop(registry);
        Ok(ConstructionValue {
            owner,
            cell: cell::<T, A, E>,
        })
    }
    /// Install the checked construction value and return its ready description.
    pub(super) fn construction_ready(&self) -> Result<(), MemoryError> {
        let registry = self
            .root
            .construction
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let lane = registry
            .as_ref()
            .ok_or(MemoryError::MissingRuntimeStorage)?;
        for site in lane.as_slice().iter().flatten() {
            if !(site.bound)(&site.owner) {
                return Err(MemoryError::ConstructionUnbound);
            }
        }
        drop(registry);
        Ok(())
    }
}
