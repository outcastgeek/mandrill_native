use super::{
    CacheCapacity, Entry, EntryLease, PreparedCacheIndex, RegionalValue, SharedStorage,
    SharedValue, SharedValueFrame, loader_layout,
};
use crate::cancellation::PreparedCancellationBank;
use crate::internal::work_list::WorkList;
use crate::memory::{
    Bytes, ErasedSharedFrame, FixedVector, FramePool, MemoryError, MetadataLock, PreparedMemory,
    RegionId, SharedSlot, SlotLease, SlotPool, WeakSlot, prepared_notification,
};
use crate::{
    CleanupFailure, CleanupFailures, Defect, DefectKind, Exit, Finalization, LibraryDefect,
    PreparedCleanupAccumulator, PreparedCleanupConfig, PreparedCleanupPool, PrimaryOutcome,
};
use std::mem::MaybeUninit;
use std::num::NonZeroUsize;
use std::ops::Deref;

/// Regional cells whose payloads are initialized only when published.
type CellPool<T> = SlotPool<'static, MaybeUninit<T>>;
/// Exclusive vacant cell reserved before cache publication.
pub(super) type CellLease<T> = SlotLease<'static, MaybeUninit<T>>;
/// Vacant cell for sharing an expected error across readers.
type ErrorLease<E> = CellLease<crate::memory::MetadataLock<E>>;
/// Fixed row of error cells reserved together for one loader outcome.
type ErrorRows<E> = FixedVector<'static, ErrorLease<E>>;
/// Retained cleanup suffix carrying shared expected errors.
pub(super) type Cleanup<E> = CleanupFailures<SharedValue<E>>;

/// Shared regional ownership of a published cache cell.
type SharedCellSlot<T> = SharedSlot<'static, MaybeUninit<T>>;
/// Shared prepared value cell whose final owner retires the initialized slot.
pub struct Cell<T: 'static>(
    /** Initialized shared generation paired with last-owner retirement. */
    std::mem::DropGuard<SharedCellSlot<T>, fn(SharedCellSlot<T>)>,
);

/// Destroy the published value on final release while retaining the lease through unwinding.
fn retire_cell<T>(slot: SharedCellSlot<T>) {
    if let Some(slot) = slot.into_last() {
        // SAFETY: only initialized published slots construct Cell; the final
        // exclusive lease alone transfers the value exactly once. The cell is
        // logically uninitialized before user destruction, and the lease retains
        // backing until destruction completes, including while unwinding.
        let value = unsafe { slot.assume_init_read() };
        let mut cleanup = crate::defect::CleanupUnwinds::new();
        cleanup.capture(|| drop(value));
        cleanup.capture(|| drop(slot));
        cleanup.finish();
    }
}

impl<T> Cell<T> {
    /// Retain the same published cell without copying its value.
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        let slot = self.slot().try_clone()?;
        // SAFETY: cloning retains this same initialized published generation.
        Ok(unsafe { Self::from_published(slot) })
    }

    /// # Safety
    /// The slot must hold a completely initialized T from this generation's
    /// exclusive publication, and no other owner may consume it independently.
    pub(super) unsafe fn from_published(slot: SharedCellSlot<T>) -> Self {
        Self(std::mem::DropGuard::new(
            slot,
            retire_cell::<T> as fn(SharedCellSlot<T>),
        ))
    }

    /// Initialize an exclusive cell before publishing shared access.
    pub(super) fn publish(mut slot: CellLease<T>, value: T) -> Self {
        slot.write(value);
        // SAFETY: exclusive publication initialized T before sharing. Empty
        // reservations and retired cells contain no logically initialized T.
        unsafe { Self::from_published(slot.share()) }
    }

    /// Test whether two handles retain the same physical cell generation.
    pub(super) fn same_cell(&self, other: &Self) -> bool {
        self.slot().same_slot(other.slot())
    }

    /// Keep a weak identity for this cell without holding its value alive.
    pub(super) fn downgrade(&self) -> Result<WeakSlot<'static, MaybeUninit<T>>, MemoryError> {
        self.slot().downgrade()
    }

    /// Check that a weak identity still names this shared generation.
    pub(super) fn matches_weak(&self, other: &WeakSlot<'static, MaybeUninit<T>>) -> bool {
        other.matches_shared(self.slot())
    }

    /// Borrow the shared backing used for ownership operations.
    fn slot(&self) -> &SharedCellSlot<T> {
        &self.0
    }

    /// Take the initialized value only after securing exclusive ownership.
    pub(super) fn try_into_inner(self) -> Result<T, Self> {
        let slot = match std::mem::DropGuard::dismiss(self.0).try_into_exclusive() {
            Ok(slot) => slot,
            // SAFETY: refusal preserves the same initialized shared owner.
            Err(slot) => return Err(unsafe { Self::from_published(slot) }),
        };
        // SAFETY: Cell proves initialization and the exclusive transfer excludes
        // every reader/weak upgrade. Consume once before returning the empty slot.
        let value = unsafe { slot.assume_init_read() };
        drop(slot);
        Ok(value)
    }
}

impl<T> Deref for Cell<T> {
    /// Initialized value retained by the shared cell.
    type Target = T;

    /// Borrow the published generation's initialized value.
    fn deref(&self) -> &T {
        // SAFETY: publication initializes before sharing; clones and validated
        // weak upgrades retain that exact generation, preventing exclusive take
        // or retirement for the lifetime of this shared borrow.
        unsafe { self.slot().assume_init_ref() }
    }
}

/// An immutable, region-backed cache key.
/// Retain its same physical slot with [`CacheKey::try_clone`].
/// Ownership refusal returns `MemoryError`.
pub struct CacheKey<K: Send + Sync + 'static> {
    /// Shared cell retaining the immutable key.
    cell: Cell<K>,
    /// Regional identity token distinguishing keys prepared by different caches.
    origin: SharedSlot<'static, ()>,
}

impl<K: Send + Sync + 'static> CacheKey<K> {
    /// # Errors
    /// Returns checked cell ownership admission refusal; the original key remains unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            cell: self.cell.try_clone()?,
            origin: self.origin.try_clone()?,
        })
    }
}

impl<K: Send + Sync + 'static> Deref for CacheKey<K> {
    /// Immutable key available through the retained cell.
    type Target = K;

    /// Borrow the key without taking a new owner.
    fn deref(&self) -> &K {
        &self.cell
    }
}

/// Selected bounds for a cache's indexes, pending work, and retained payloads.
#[derive(Clone, Copy)]
pub struct PreparedCacheCapacity {
    /// Settled membership limit, excluding values or keys held by external owners.
    pub retention: CacheCapacity,
    /// Concurrent independent loader count.
    pub active: NonZeroUsize,
    /// Concurrent lookup snapshots.
    pub lookups: NonZeroUsize,
    /// Pending or retained unobserved finalization diagnostics.
    pub diagnostics: NonZeroUsize,
    /// Concurrent suspended observations.
    pub observers: NonZeroUsize,
    /// Live key slots across lookup recipes, loader views, and cache entries.
    pub keys: NonZeroUsize,
    /// Live cache records across membership, pending work, and external observers.
    pub entries: NonZeroUsize,
    /// Success slots, including pending producers and values held after eviction.
    pub values: NonZeroUsize,
    /// Expected error slots, including pending producers and escaped errors.
    pub errors: NonZeroUsize,
    /// Concurrent pending, published, and observed compound outcomes.
    pub cleanup_outcomes: NonZeroUsize,
    /// Concurrent maintenance outcomes and separately reserved keys for
    /// maintenance recipes. Shutdown has an independent outcome carrier.
    pub maintenance_outcomes: NonZeroUsize,
    /// Retained compound failures after the first, with a separate overflow marker.
    pub cleanup_entries: usize,
}

/// Cache indexes and cells prepared in the caller's memory region.
///
/// The region holds cache entries, inline keys and outcomes, observer records,
/// and the driver, context, and completion records for selected loads.
/// Pointees owned by caller values, arbitrary loader work, and native provider
/// internals retain their existing allocation domains.
pub struct PreparedCacheStorage<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Regional index and coordination storage.
    pub(super) index: PreparedCacheIndex<K, A, E>,
    /// Payload cells and admission policy paired with this index.
    pub(super) payloads: Payloads<K, A, E>,
}

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> PreparedCacheStorage<K, A, E> {
    /// Layout bytes for indexes, inline payload cells and their pool metadata.
    /// The memory report accounts separately for allocator overhead and padding.
    /// # Errors
    /// Returns layout or arithmetic overflow errors for unrepresentable cache capacities.
    pub fn storage_bytes(capacity: PreparedCacheCapacity) -> Result<Bytes, MemoryError> {
        let error_width = error_width(capacity)?;
        let rows = std::alloc::Layout::array::<ErrorLease<E>>(error_width)
            .map_err(|_| MemoryError::InvalidLayout)?;
        PreparedCacheIndex::<K, A, E>::storage_bytes(
            capacity.retention,
            capacity.active,
            capacity.lookups,
            capacity.diagnostics,
            capacity.observers,
        )?
        .checked_add(CellPool::<K>::storage_bytes(capacity.keys.get())?)?
        .checked_add(CellPool::<K>::storage_bytes(
            capacity.maintenance_outcomes.get(),
        )?)?
        .checked_add(CellPool::<Entry<K, A, E>>::storage_bytes(
            capacity.entries.get(),
        )?)?
        .checked_add(CellPool::<crate::memory::MetadataLock<A>>::storage_bytes(
            capacity.values.get(),
        )?)?
        .checked_add(CellPool::<crate::memory::MetadataLock<E>>::storage_bytes(
            capacity.errors.get(),
        )?)?
        .checked_add(PreparedCancellationBank::storage_bytes(
            capacity.entries.get(),
            capacity.observers.get(),
        )?)?
        .checked_add(FramePool::storage_bytes(
            loader_frames(capacity)?,
            loader_layout::<K, A, E>()?,
        )?)?
        .checked_add(SlotPool::<ErrorRows<E>>::storage_bytes(
            capacity.active.get(),
        )?)?
        .checked_add(Bytes::new(rows.size()).checked_mul(capacity.active.get())?)?
        .checked_add(cleanup_bytes::<E>(
            capacity.cleanup_outcomes.get(),
            capacity.cleanup_entries,
        )?)?
        .checked_add(prepared_notification::Event::storage_bytes(
            settlement_listeners(capacity)?,
        )?)?
        .checked_add(prepared_notification::Event::storage_bytes(
            close_listeners(capacity)?,
        )?)?
        .checked_add(cleanup_bytes::<E>(
            retirement_count(capacity)?,
            capacity.cleanup_entries,
        )?)?
        .checked_add(SlotPool::<()>::storage_bytes(1)?)
    }

    /// Provision the actual buffers and cells before accepting cache work.
    /// # Errors
    /// Returns invalid demand or actual regional storage, pool, cancellation, frame or cleanup preparation errors.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedCacheCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(capacity)?;
        let index = PreparedCacheIndex::prepare(
            memory,
            region,
            capacity.retention,
            capacity.active,
            capacity.lookups,
            capacity.diagnostics,
            capacity.observers,
        )?;
        let keys = memory.slots(region, capacity.keys.get(), |_| Ok(MaybeUninit::uninit()))?;
        let maintenance_keys = memory.slots(region, capacity.maintenance_outcomes.get(), |_| {
            Ok(MaybeUninit::uninit())
        })?;
        let entries = memory.slots(
            region,
            capacity.entries.get(),
            |_| Ok(MaybeUninit::uninit()),
        )?;
        let loader = memory.frames(
            region,
            loader_frames(capacity)?,
            loader_layout::<K, A, E>()?,
        )?;
        let cancellation = PreparedCancellationBank::prepare(
            memory,
            region,
            capacity.entries.get(),
            capacity.observers.get(),
        )?;
        let outcomes = PreparedOutcomePool::prepare(
            memory,
            region,
            &PreparedOutcomeCapacity {
                active: capacity.active.get(),
                values: capacity.values.get(),
                errors: capacity.errors.get(),
                cleanup: capacity.cleanup_outcomes.get(),
                retained: capacity.cleanup_entries,
            },
        )?;
        let retirement = prepare_cleanup(
            memory,
            region,
            retirement_count(capacity)?,
            capacity.cleanup_entries,
        )?;
        let changed =
            prepared_notification::Event::prepare(memory, region, settlement_listeners(capacity)?)?;
        let closed =
            prepared_notification::Event::prepare(memory, region, close_listeners(capacity)?)?;
        let origin_pool = memory.slots(region, 1, |_| Ok(()))?;
        let origin = origin_pool.checkout()?.share();
        Ok(Self {
            index,
            payloads: Payloads {
                keys,
                maintenance_keys,
                entries,
                outcomes,
                loader,
                cancellation,
                retirement,
                changed,
                closed,
                origin,
            },
        })
    }
}

/// Count listeners for request observers and retirement settlement.
fn settlement_listeners(capacity: PreparedCacheCapacity) -> Result<usize, MemoryError> {
    // Shutdown owns a preheld registration for its separate snapshot.
    capacity
        .observers
        .get()
        .checked_add(retirement_count(capacity)?)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Count close observers plus the separate shutdown observer.
fn close_listeners(capacity: PreparedCacheCapacity) -> Result<usize, MemoryError> {
    capacity
        .observers
        .get()
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Runtime frames per concurrent loader:
/// 1 driver + 1 completion notice + 1 parallel context + 2 interpreter frames.
const LOADER_DRIVER_FRAMES: usize = 1;
/// Completion notice frame per concurrent loader.
const LOADER_COMPLETION_NOTICE_FRAMES: usize = 1;
/// Parallel context frame per concurrent loader.
const LOADER_PARALLEL_CONTEXT_FRAMES: usize = 1;
/// Interpreter frames per concurrent loader.
const LOADER_INTERPRETER_FRAMES: usize = 2;
/// Total runtime frames required per concurrent loader.
const LOADER_FRAMES_PER_ACTIVE: usize = LOADER_DRIVER_FRAMES
    + LOADER_COMPLETION_NOTICE_FRAMES
    + LOADER_PARALLEL_CONTEXT_FRAMES
    + LOADER_INTERPRETER_FRAMES;
/// Fixed error cells required per outcome before secondary cleanup entries:
/// 1 primary error + 1 first cleanup failure.
const FIXED_OUTCOME_ERROR_CELLS: usize = 2;

/// Budget runtime frames for each concurrent loader.
fn loader_frames(capacity: PreparedCacheCapacity) -> Result<usize, MemoryError> {
    capacity
        .active
        .get()
        .checked_mul(LOADER_FRAMES_PER_ACTIVE)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Budget retirement records for maintenance and final shutdown.
fn retirement_count(capacity: PreparedCacheCapacity) -> Result<usize, MemoryError> {
    capacity
        .maintenance_outcomes
        .get()
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Size cleanup entries and their corresponding frames together.
fn cleanup_bytes<E: Send + 'static>(count: usize, retained: usize) -> Result<Bytes, MemoryError> {
    PreparedCleanupPool::<SharedValue<E>>::storage_bytes(count, retained)?.checked_add(
        FramePool::storage_bytes(count, PreparedCleanupPool::<SharedValue<E>>::frame_layout())?,
    )
}

/// Prepare both cleanup ledger backing and frames in the selected region.
fn prepare_cleanup<E: Send + 'static>(
    memory: &PreparedMemory<'static>,
    region: RegionId,
    count: usize,
    retained: usize,
) -> Result<PreparedCleanupConfig<SharedValue<E>>, MemoryError> {
    Ok(PreparedCleanupConfig::new(
        PreparedCleanupPool::prepare(memory, region, count, retained)?,
        memory.frames(
            region,
            count,
            PreparedCleanupPool::<SharedValue<E>>::frame_layout(),
        )?,
    ))
}

/// Derive the error row width from the selected cleanup retention bound.
fn error_width(capacity: PreparedCacheCapacity) -> Result<usize, MemoryError> {
    outcome_error_width(capacity.cleanup_entries, capacity.errors.get())
}

/// Ensure each row can hold the primary error, first cleanup error, and retained suffix.
fn outcome_error_width(retained: usize, error_cells: usize) -> Result<usize, MemoryError> {
    let width = retained
        .checked_add(FIXED_OUTCOME_ERROR_CELLS)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    if width > error_cells {
        return Err(MemoryError::NoSlot);
    }
    Ok(width)
}

/// Region-backed publication shared by cache and reactive query outcomes.
pub struct PreparedOutcomePool<A: Send + 'static, E: Send + 'static> {
    /// Vacant cells used to publish successful values.
    values: CellPool<crate::memory::MetadataLock<A>>,
    /// Vacant cells used to retain expected errors and cleanup errors.
    errors: CellPool<crate::memory::MetadataLock<E>>,
    /// Fixed rows that hold the preadmitted error cells for one outcome.
    error_rows: SlotPool<'static, ErrorRows<E>>,
    /// Prepared cleanup suffix backing for published outcomes.
    cleanup: PreparedCleanupConfig<SharedValue<E>>,
    /// Number of error cells reserved together for each admitted outcome.
    width: usize,
    /// Maximum retained secondary cleanup failures.
    retained: usize,
}

/// Selected limits for active outcome publication and retained value and error owners.
pub struct PreparedOutcomeCapacity {
    /// Maximum concurrent outcome reservations.
    pub(crate) active: usize,
    /// Number of physical value cells in the pool.
    pub(crate) values: usize,
    /// Number of physical error cells in the pool.
    pub(crate) errors: usize,
    /// Number of cleanup ledgers available.
    pub(crate) cleanup: usize,
    /// Secondary cleanup entries retained per ledger.
    pub(crate) retained: usize,
}

impl<A: Send + 'static, E: Send + 'static> PreparedOutcomePool<A, E> {
    /// Checked regional storage demand for `PreparedOutcomePool::prepare`, excluding allocator headers and alignment padding.
    ///
    /// # Errors
    /// Returns a memory error if the value/error cell pools, error rows, or cleanup ledgers overflow or cannot fit.
    pub fn storage_bytes(limits: &PreparedOutcomeCapacity) -> Result<Bytes, MemoryError> {
        let width = outcome_error_width(limits.retained, limits.errors)?;
        SlotPool::<MaybeUninit<crate::memory::MetadataLock<A>>>::storage_bytes(limits.values)?
            .checked_add(
                SlotPool::<MaybeUninit<crate::memory::MetadataLock<E>>>::storage_bytes(
                    limits.errors,
                )?,
            )?
            .checked_add(SlotPool::<ErrorRows<E>>::storage_bytes(limits.active)?)?
            .checked_add(
                FixedVector::<'_, SlotLease<'static, MaybeUninit<crate::memory::MetadataLock<E>>>>::storage_bytes(
                    width,
                )?
                .checked_mul(limits.active)?,
            )?
            .checked_add(cleanup_bytes::<E>(limits.cleanup, limits.retained)?)
    }

    /// Prepare reusable value, error, and cleanup backing for loader completion.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        limits: &PreparedOutcomeCapacity,
    ) -> Result<Self, MemoryError> {
        let width = outcome_error_width(limits.retained, limits.errors)?;
        Ok(Self {
            values: memory.slots(region, limits.values, |_| Ok(MaybeUninit::uninit()))?,
            errors: memory.slots(region, limits.errors, |_| Ok(MaybeUninit::uninit()))?,
            error_rows: memory.slots(region, limits.active, |_| {
                FixedVector::prepare(memory.allocator(region)?, width)
            })?,
            cleanup: prepare_cleanup(memory, region, limits.cleanup, limits.retained)?,
            width,
            retained: limits.retained,
        })
    }

    /// Admit a value cell, a complete error row, and its cleanup suffix.
    pub(crate) fn reserve(&self) -> Result<PreparedOutcome<A, E>, MemoryError> {
        let value = self.values.checkout()?;
        let rest = self.cleanup.reserve_failures()?;
        let mut errors = WorkList::checkout(&self.error_rows)?;
        for _ in 0..self.width {
            errors.push_reserved(self.errors.checkout()?);
        }
        Ok(PreparedOutcome {
            value,
            errors,
            rest,
            retained: self.retained,
        })
    }
}

/// Selected regional payload pools and notifications for a prepared cache.
pub(super) struct Payloads<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Cells used to publish lookup and insertion keys.
    keys: CellPool<K>,
    /// Separate key cells reserved for maintenance and retirement work.
    maintenance_keys: CellPool<K>,
    /// Cells holding complete initialized cache entries.
    entries: CellPool<Entry<K, A, E>>,
    /// Prepared success, error, and cleanup backing for loader outcomes.
    outcomes: PreparedOutcomePool<A, E>,
    /// Runtime frames reserved for loader dispatch and evaluation.
    pub(super) loader: FramePool<'static>,
    /// Prepared cancellation tokens retained by active loading entries.
    pub(super) cancellation: PreparedCancellationBank,
    /// Cleanup ledgers used for retirement, separately from ordinary outcome publication.
    retirement: PreparedCleanupConfig<SharedValue<E>>,
    /// Prepared notification raised when entry state changes.
    pub(super) changed: prepared_notification::Event,
    /// Prepared notification raised on cache closure.
    pub(super) closed: prepared_notification::Event,
    /// Regional identity token shared with keys published by this cache.
    origin: SharedSlot<'static, ()>,
}

/// Admitted key cell paired with its cache-origin identity handle.
pub(super) struct ReservedKey<K> {
    /// Exclusive vacant key cell from the cache's key inventory.
    cell: CellLease<K>,
    /// Retained regional origin identity token.
    origin: SharedSlot<'static, ()>,
}

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> Payloads<K, A, E> {
    /// Check out an uninitialized cell from the ordinary key inventory.
    pub(super) fn reserve_key(&self) -> Result<ReservedKey<K>, MemoryError> {
        Ok(ReservedKey {
            cell: self.keys.checkout()?,
            origin: self.origin.try_clone()?,
        })
    }

    /// Check out a key cell from the maintenance-only inventory.
    pub(super) fn reserve_maintenance_key(&self) -> Result<ReservedKey<K>, MemoryError> {
        Ok(ReservedKey {
            cell: self.maintenance_keys.checkout()?,
            origin: self.origin.try_clone()?,
        })
    }

    /// Check out a regional cell for sharing an expected error.
    pub(super) fn reserve_error(
        &self,
    ) -> Result<CellLease<crate::memory::MetadataLock<E>>, MemoryError> {
        self.outcomes.errors.checkout()
    }

    /// Reserve exclusive backing for one cache entry before publication.
    pub(super) fn reserve_entry(&self) -> Result<EntryLease<K, A, E>, MemoryError> {
        self.entries.checkout()
    }

    /// Publish the key in its prepared cell and attach this cache's identity.
    pub(super) fn publish_key(reserved: ReservedKey<K>, key: K) -> CacheKey<K> {
        CacheKey {
            cell: Cell::publish(reserved.cell, key),
            origin: reserved.origin,
        }
    }

    /// Check the key's origin token against this cache.
    pub(super) fn owns_key(&self, key: &CacheKey<K>) -> bool {
        self.origin.same_slot(&key.origin)
    }

    /// Admit the complete prepared loader outcome backing.
    pub(super) fn reserve_outcome(&self) -> Result<OutcomeStorage<A, E>, MemoryError> {
        self.outcomes.reserve().map(OutcomeStorage::Prepared)
    }

    /// Admit success and cleanup backing when no expected error needs a cell.
    pub(super) fn reserve_success(&self) -> Result<OutcomeStorage<A, E>, MemoryError> {
        Ok(OutcomeStorage::Prepared(PreparedOutcome {
            value: self.outcomes.values.checkout()?,
            errors: WorkList::default(),
            rest: self.reserve_cleanup()?,
            retained: self.outcomes.retained,
        }))
    }

    /// Reserve the cleanup suffix backing associated with an outcome.
    pub(super) fn reserve_cleanup(&self) -> Result<Cleanup<E>, MemoryError> {
        self.outcomes.cleanup.reserve_failures()
    }

    /// Reserve a retirement ledger from the separate maintenance pool.
    pub(super) fn reserve_retirement(&self) -> Result<Cleanup<E>, MemoryError> {
        self.retirement.reserve_failures()
    }
}

/// Ownership policy for the success value, expected errors, and cleanup suffix.
pub(super) enum OutcomeStorage<A: Send + 'static, E: Send + 'static> {
    /// Publish using ordinary shared value ownership.
    Ordinary,
    /// Publish using cells admitted from a prepared cache outcome pool.
    Prepared(/** Complete prepared reservation for one loader outcome. */ PreparedOutcome<A, E>),
    /// Publish using regional frames reserved for this invocation.
    Regional {
        /// Reserved frame for sharing a successful value.
        value: SharedValueFrame<A>,
        /// Optional frame owning cells for expected errors.
        errors: Option<ErasedSharedFrame>,
        /// Optional prepared cleanup suffix and its retention limit.
        cleanup: Option<(Cleanup<E>, usize)>,
    },
}

impl<A: Send + 'static, E: Send + 'static> OutcomeStorage<A, E> {
    /// Admit frame-backed success and error publication with optional cleanup retention.
    pub(super) fn reserve_regional(
        frames: &FramePool<'static>,
        cleanup: Option<&PreparedCleanupConfig<SharedValue<E>>>,
    ) -> Result<Self, MemoryError> {
        let value = frames.reserve()?;
        let (cleanup, width) = match cleanup {
            Some(config) => {
                let retained = config.retained_entries();
                let width = outcome_error_width(retained, usize::MAX)?;
                (Some((config.reserve_failures()?, retained)), width)
            }
            None => (None, 1),
        };
        let mut errors = None;
        for _ in 0..width {
            let frame =
                frames
                    .reserve()?
                    .initialize_shared(MetadataLock::new(RegionalValue::<E> {
                        payload: None,
                        next: errors,
                    }));
            errors = Some(frame.into_erased());
        }
        Ok(Self::Regional {
            value,
            errors,
            cleanup,
        })
    }

    /// Publish under the selected ownership policy and retain a late defect.
    pub(super) fn publish(
        self,
        outcome: Exit<A, E>,
        ttl_failure: Option<Defect>,
    ) -> Exit<SharedValue<A>, SharedValue<E>> {
        match self {
            Self::Ordinary => {
                let outcome = if let Some(defect) = ttl_failure {
                    crate::internal::outcome::append_cleanup(outcome, Exit::Die(defect))
                } else {
                    outcome
                };
                super::share(outcome)
            }
            Self::Prepared(prepared) => prepared.publish(outcome, ttl_failure),
            Self::Regional {
                value,
                mut errors,
                cleanup,
            } => {
                let mut share_error = |payload| {
                    let frame = errors
                        .take()
                        .and_then(ErasedSharedFrame::into_typed::<MetadataLock<RegionalValue<E>>>);
                    let Some(frame) = frame else {
                        return Err(payload);
                    };
                    {
                        let mut cell = frame.value().lock();
                        errors = cell.next.take();
                        cell.payload = Some(payload);
                    }
                    Ok(SharedValue {
                        value: SharedStorage::Regional(frame),
                    })
                };
                let mut share_error =
                    |payload| share_error(payload).map_err(retire_unpublishable_error);
                if let Some((rest, retained)) = cleanup {
                    return publish_prepared(
                        outcome,
                        ttl_failure,
                        rest,
                        retained,
                        |payload| SharedValue::from_frame(value, payload),
                        share_error,
                    );
                }
                let outcome = publish_regional(
                    outcome,
                    |payload| SharedValue::from_frame(value, payload),
                    &mut share_error,
                );
                if let Some(defect) = ttl_failure {
                    crate::internal::outcome::append_cleanup(outcome, Exit::Die(defect))
                } else {
                    outcome
                }
            }
        }
    }
}

/// Admitted value and cleanup storage consumed when publishing one cache or query outcome.
pub struct PreparedOutcome<A: Send + 'static, E: Send + 'static> {
    /// Reserved cell for publishing the successful value.
    value: CellLease<crate::memory::MetadataLock<A>>,
    /// Ordered cells reserved to share expected errors.
    errors: WorkList<ErrorLease<E>>,
    /// Prepared suffix for cleanup failures.
    rest: Cleanup<E>,
    /// Maximum number of secondary cleanup failures kept in the suffix.
    retained: usize,
}

impl<A: Send + 'static, E: Send + 'static> PreparedOutcome<A, E> {
    /// Publish without requesting any additional cells after loader execution.
    pub(crate) fn publish(
        self,
        outcome: Exit<A, E>,
        ttl_failure: Option<Defect>,
    ) -> Exit<SharedValue<A>, SharedValue<E>> {
        let Self {
            value,
            mut errors,
            rest,
            retained,
        } = self;
        let mut slots = errors.drain();
        let share_error = |error| match slots.next() {
            Some(slot) => Ok(SharedValue::from_reserved(slot, error)),
            None => Err(retire_unpublishable_error(error)),
        };
        publish_prepared(
            outcome,
            ttl_failure,
            rest,
            retained,
            |payload| SharedValue::from_reserved(value, payload),
            share_error,
        )
    }
}

/// Turn missing error backing into a defect while safely retiring the unpublished error.
fn retire_unpublishable_error<E>(error: E) -> Defect {
    let defect = MemoryError::UnsupportedRunContract.into();
    if let Err(payload) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(error))) {
        crate::defect::retire_panic_payload(payload);
    }
    defect
}

/// Publish a regional outcome without falling back to global-heap `Arc` on error-cell exhaustion.
fn publish_regional<A: Send + 'static, E: Send + 'static>(
    outcome: Exit<A, E>,
    share_value: impl FnOnce(A) -> SharedValue<A>,
    share_error: &mut impl FnMut(E) -> Result<SharedValue<E>, Defect>,
) -> Exit<SharedValue<A>, SharedValue<E>> {
    match outcome {
        Exit::Success(payload) => Exit::Success(share_value(payload)),
        Exit::Fail(error) => match share_error(error) {
            Ok(error) => Exit::Fail(error),
            Err(defect) => Exit::Die(defect),
        },
        Exit::Die(defect) => Exit::Die(defect),
        Exit::Interrupted => Exit::Interrupted,
        Exit::FinalizationFailed(details) => {
            let primary = match details.primary {
                PrimaryOutcome::Succeeded => PrimaryOutcome::Succeeded,
                PrimaryOutcome::Failed(error) => match share_error(error) {
                    Ok(error) => PrimaryOutcome::Failed(error),
                    Err(defect) => PrimaryOutcome::Defected(defect),
                },
                PrimaryOutcome::Defected(defect) => PrimaryOutcome::Defected(defect),
                PrimaryOutcome::WasInterrupted => PrimaryOutcome::WasInterrupted,
            };
            let first = map_failure(details.first, share_error);
            let mut rest = crate::CleanupFailures::default();
            for failure in details.rest {
                rest.push(map_failure(failure, share_error));
            }
            Exit::FinalizationFailed(Finalization {
                primary,
                first,
                rest,
            })
        }
    }
}

/// Publish shared values and map cleanup errors within the retained suffix bound.
fn publish_prepared<A: Send + 'static, E: Send + 'static>(
    outcome: Exit<A, E>,
    ttl_failure: Option<Defect>,
    mut rest: Cleanup<E>,
    retained: usize,
    share_value: impl FnOnce(A) -> SharedValue<A>,
    mut share_error: impl FnMut(E) -> Result<SharedValue<E>, Defect>,
) -> Exit<SharedValue<A>, SharedValue<E>> {
    let outcome = match outcome {
        Exit::Success(payload) => Exit::Success(share_value(payload)),
        Exit::Fail(error) => match share_error(error) {
            Ok(error) => Exit::Fail(error),
            Err(defect) => Exit::Die(defect),
        },
        Exit::Die(defect) => Exit::Die(defect),
        Exit::Interrupted => Exit::Interrupted,
        Exit::FinalizationFailed(details) => {
            let primary = match details.primary {
                PrimaryOutcome::Succeeded => PrimaryOutcome::Succeeded,
                PrimaryOutcome::Failed(error) => match share_error(error) {
                    Ok(error) => PrimaryOutcome::Failed(error),
                    Err(defect) => PrimaryOutcome::Defected(defect),
                },
                PrimaryOutcome::Defected(defect) => PrimaryOutcome::Defected(defect),
                PrimaryOutcome::WasInterrupted => PrimaryOutcome::WasInterrupted,
            };
            let first = map_failure(details.first, &mut share_error);
            let mut retained_count = 0;
            for failure in details.rest {
                let is_summary = matches!(&failure, CleanupFailure::ReleaseDefect(defect)
                    if matches!(defect.kind(), DefectKind::Library(LibraryDefect::CleanupOverflow { .. })));
                if is_summary || retained_count < retained {
                    rest.push(map_failure(failure, &mut share_error));
                    retained_count += usize::from(!is_summary);
                } else {
                    rest.push(CleanupFailure::ReleaseDefect(Defect::library(
                        LibraryDefect::CleanupOverflow {
                            omitted: 1,
                            saturated: false,
                        },
                    )));
                    drop(failure);
                }
            }
            return Exit::FinalizationFailed(Finalization {
                primary,
                first,
                rest,
            });
        }
    };
    if let Some(defect) = ttl_failure {
        let mut failed = PreparedCleanupAccumulator::from_reserved(outcome, rest);
        failed.append_cleanup(Exit::Die(defect));
        return failed.finish();
    }
    outcome
}

/// Map an expected cleanup error into shared ownership and preserve other failure kinds.
fn map_failure<E: Send + 'static>(
    failure: CleanupFailure<E>,
    share_error: &mut impl FnMut(E) -> Result<SharedValue<E>, Defect>,
) -> CleanupFailure<SharedValue<E>> {
    match failure {
        CleanupFailure::ReleaseFailure(error) => match share_error(error) {
            Ok(error) => CleanupFailure::ReleaseFailure(error),
            Err(defect) => CleanupFailure::ReleaseDefect(defect),
        },
        CleanupFailure::ReleaseDefect(defect) => CleanupFailure::ReleaseDefect(defect),
        CleanupFailure::ReleaseInterrupted => CleanupFailure::ReleaseInterrupted,
    }
}
