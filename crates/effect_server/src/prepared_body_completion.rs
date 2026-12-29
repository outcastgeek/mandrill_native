//! Independent startup-prepared body completion records.
use crate::BodyOutcome;
use effect::memory::{
    Admission, AdmissionBundle, Bytes, CapacityUnit, FixedVector, MemoryError, MetadataLock,
    PreparedMemory, RegionAllocator, RegionId, RegionalOwner, SharedSlot, SlotPool,
};
use effect::{Cancellation, PreparedLatch, PreparedLatchWait};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicUsize, Ordering};

/// Atomic encoding for a completion record that has not settled.
const OPEN: u8 = 0;
/// Atomic encoding for successful body completion.
const COMPLETED: u8 = 1;
/// Atomic encoding for native body disconnection.
const DISCONNECTED: u8 = 2;
/// Atomic encoding for producer or output-limit failure.
const FAILED: u8 = 3;
/// Counted completion state with its cancellation capability and retained slot quota.
struct Record {
    /// Number of published and provisional owners that keep this record active.
    loans: AtomicUsize,
    /// Atomically encoded first terminal outcome.
    outcome: AtomicU8,
    /// Whether disconnection may request cancellation of the body producer.
    armed: AtomicBool,
    /// Cancellation capability installed with publication and taken by the first armed disconnection.
    cancellation: MetadataLock<Option<Cancellation>>,
    /// Admission quota returned after cancellation and regional control retirement.
    quota: MetadataLock<Option<AdmissionBundle<'static, 1>>>,
}
/// Regional control retaining the completion record and its prepared notification latch.
struct Control {
    /// Prepared notification latch opened by the first settlement.
    latch: PreparedLatch,
    /// Regional record retained for the entire lifetime of this control.
    record: SharedSlot<'static, Record>,
}
/// Regional strong reference to one prepared completion control.
type ControlRef = RegionalOwner<Control, RegionAllocator<'static>>;
/// Regional strong owner of the startup completion pool and its control registry.
pub type BodyPoolOwner = RegionalOwner<BodyPool, RegionAllocator<'static>>;
/// Per-slot nonblocking cell holding one regional completion control.
type Cell = crate::TryCell<ControlRef>;
/// Fixed completion-control registry claimed per-slot without a global lock.
type Registry = FixedVector<'static, Cell>;
/// Prepared reusable body completion controls, optional channels and admission quota.
pub struct BodyPool {
    /// Fixed registry scanned for exclusively owned reusable controls.
    registry: SharedSlot<'static, Registry>,
    /// Rotating start index for O(1) amortized free-control lookup.
    cursor: AtomicUsize,
    /// Optional prepared streaming channels reserved alongside completion records.
    channels: Option<crate::prepared_streaming_channel::BodyChannelPoolOwner>,
    /// Optional slot quota acquired before a body reservation reaches a caller.
    admission: Option<Admission<'static, 1>>,
}
/// Counted completion-record owner shared by producers and observation waiters.
pub struct BodyRef {
    /// Loan counted against the selected control record until this owner drops.
    control: ControlOwner,
}
/// Manual-drop control wrapper used to order the final loan's retirement.
struct ControlOwner(
    /// Regional owner taken once when the counted loan retires.
    std::mem::ManuallyDrop<ControlRef>,
);
impl ControlOwner {
    /// Retain the initialized regional control under explicit drop ordering.
    const fn new(control: ControlRef) -> Self {
        Self(std::mem::ManuallyDrop::new(control))
    }
}
impl std::ops::Deref for ControlOwner {
    /// Regional control retained by the ordered-loan wrapper.
    type Target = ControlRef;
    /// Borrow the regional control while the completion owner remains live.
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}
/// Field order keeps the physical waiter until before its body owner retires.
pub struct BodyWait {
    /// Physical latch wait registration released before the body owner.
    waiter: PreparedLatchWait,
    /// Record ownership retained until after the wait registration retires.
    owner: BodyRef,
}
/// Typed exit mappers and cleanup backing reserved before body work starts.
pub struct PreparedBodyExitResources<E: Send + 'static> {
    /// Three preadmitted mapper controls for typed body exits.
    pub(crate) mappers: [effect::PreparedExitMapper<E>; 3],
    /// Reserved aggregation storage for any body cleanup failures.
    pub(crate) cleanup: effect::CleanupFailures<E>,
    /// Prepared cleanup configuration shared by the selected body resources.
    pub(crate) config: effect::PreparedCleanupConfig<E>,
}
/// Unpublished reply body reservation bundling completion, channel and cleanup resources.
pub struct ReplyBodyVacancy<E: Send + 'static> {
    /// Unpublished completion record and its startup-prepared wait resources.
    completion: BodyVacancy,
    /// Streaming channel held in reserve when channels were installed.
    channel: Option<crate::prepared_streaming_channel::BodyChannelVacancy>,
    /// Typed exit and cleanup resources reserved together with a channel.
    resources: Option<PreparedBodyExitResources<E>>,
}
/// Exclusive completion reservation with its already admitted signal and waiter owners.
pub struct BodyVacancy {
    /// Initial physical latch wait admitted before publication.
    waiter: PreparedLatchWait,
    /// Initial signal owner to transfer to the producer.
    owner: BodyRef,
    /// Independent record loan to transfer with the waiter.
    wait_owner: BodyRef,
}

impl BodyPool {
    /// Return the maximum regional alignment needed by a completion control or pool owner.
    pub(crate) fn control_alignment() -> usize {
        ControlRef::layout()
            .align()
            .max(BodyPoolOwner::layout().align())
    }
    /// Compute exact fresh-partition bytes, alignment, and allocation count for preparing
    /// a `BodyPoolOwner` (including every record, registry, latch, and regional control).
    pub(crate) fn partition_demand(
        records: usize,
        listeners: usize,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        use crate::partition_demand::{
            fixed_vector_demand, prepared_latch_demand, regional_owner_demand, slot_pool_demand,
        };
        let _ = Self::storage_bytes(records, listeners)?;
        let per_record =
            prepared_latch_demand(listeners)?.checked_add(regional_owner_demand::<Control>()?)?;
        slot_pool_demand::<Record>(records)?
            .checked_add(fixed_vector_demand::<Cell>(records)?)?
            .checked_add(slot_pool_demand::<Registry>(1)?)?
            .checked_add(per_record.checked_mul(records)?)?
            .checked_add(regional_owner_demand::<Self>()?)
    }
    /// Compute record, registry, latch-listener and regional strong-control payload demand.
    pub(crate) fn storage_bytes(records: usize, listeners: usize) -> Result<Bytes, MemoryError> {
        let vector =
            std::alloc::Layout::array::<Cell>(records).map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<Record>::storage_bytes(records)?
            .checked_add(SlotPool::<Registry>::storage_bytes(1)?)?
            .checked_add(Bytes::new(vector.size()))?
            .checked_add(PreparedLatch::storage_bytes(listeners)?.checked_mul(records)?)?
            .checked_add(ControlRef::storage_bytes().checked_mul(records)?)
    }
    /// Complete regional control/header layout, excluding allocator rounding.
    pub(crate) const fn control_payload_layout() -> std::alloc::Layout {
        ControlRef::layout()
    }
    /// Return the complete regional pool-owner layout used for startup demand.
    pub(crate) const fn pool_payload_layout() -> std::alloc::Layout {
        BodyPoolOwner::layout()
    }
    /// Prepare reusable completion controls and latches with no active cancellation or quota.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        records: usize,
        listeners: usize,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(records, listeners)?;
        let slots = memory.slots(region, records, |_| {
            Ok(Record {
                loans: AtomicUsize::new(0),
                outcome: AtomicU8::new(OPEN),
                armed: AtomicBool::new(false),
                cancellation: MetadataLock::new(None),
                quota: MetadataLock::new(None),
            })
        })?;
        let mut controls = FixedVector::prepare(memory.allocator(region)?, records)?;
        for _ in 0..records {
            let control = RegionalOwner::try_new_in(
                Control {
                    latch: PreparedLatch::prepare(memory, region, listeners)?,
                    record: slots.checkout()?.share(),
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
            channels: None,
            admission: None,
        })
    }
    /// Select slot-denominated quota accounting for subsequent body admission.
    pub(crate) fn install_admission(
        &mut self,
        admission: Admission<'static, 1>,
    ) -> Result<(), MemoryError> {
        if admission.capacities()[0].unit != CapacityUnit::Slots {
            return Err(MemoryError::UnsupportedRunContract);
        }
        self.admission = Some(admission);
        Ok(())
    }
    /// Attach the selected prepared native-byte backing to this pool's channels.
    pub(crate) fn install_bytes_pool(
        &mut self,
        pool: crate::PreparedNativeBytesPool,
    ) -> Result<(), MemoryError> {
        let channels = self
            .channels
            .as_mut()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        RegionalOwner::get_mut(channels)
            .ok_or(MemoryError::Busy)?
            .install_bytes_pool(pool)
    }
    /// Attach the selected prepared JSON writer capacity to this pool's channels.
    pub(crate) fn install_json_writers(
        &mut self,
        pool: Arc<effect::PreparedJsonWriterPool>,
    ) -> Result<(), MemoryError> {
        let channels = self
            .channels
            .as_mut()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        RegionalOwner::get_mut(channels)
            .ok_or(MemoryError::Busy)?
            .install_json_writers(pool)
    }
    /// Report whether startup installed streaming channel storage for admitted bodies.
    pub(crate) const fn channels_configured(&self) -> bool {
        self.channels.is_some()
    }
    /// Move the next retained raw channel failure out for typed host aggregation.
    pub(crate) fn take_channel_failure(
        &self,
    ) -> Option<(
        crate::prepared_streaming_channel::FailurePhase,
        crate::prepared_streaming_channel::BodyChannelFailure,
    )> {
        self.channels.as_ref()?.take_failure()
    }
    /// Attach already prepared streaming channels once; replacement is refused as Busy.
    pub(crate) fn install_channels(
        &mut self,
        channels: crate::prepared_streaming_channel::BodyChannelPoolOwner,
    ) -> Result<(), MemoryError> {
        if self.channels.is_some() {
            return Err(MemoryError::Busy);
        }
        self.channels = Some(channels);
        Ok(())
    }
    /// Reserve completion, channel and typed exit resources before reply body work begins.
    pub(crate) fn reserve_reply<E: Send + 'static>(
        &self,
        config: &effect::PreparedCleanupConfig<E>,
    ) -> Result<ReplyBodyVacancy<E>, MemoryError> {
        let completion = self.reserve()?;
        let channel = self
            .channels
            .as_ref()
            .map(|pool| pool.reserve())
            .transpose()?;
        let resources = if channel.is_some() {
            Some(PreparedBodyExitResources {
                mappers: [
                    effect::effect_future! { exit_mapper_admit; cleanup: config, }?,
                    effect::effect_future! { exit_mapper_admit; cleanup: config, }?,
                    effect::effect_future! { exit_mapper_admit; cleanup: config, }?,
                ],
                cleanup: config.reserve_failures()?,
                config: config.try_clone()?,
            })
        } else {
            None
        };
        Ok(ReplyBodyVacancy {
            completion,
            channel,
            resources,
        })
    }
    /// Reserve both a body record and its first physical wait before callbacks.
    pub(crate) fn reserve(&self) -> Result<BodyVacancy, MemoryError> {
        let owner = {
            let slice = self.registry.as_slice();
            if slice.is_empty() {
                return Err(MemoryError::NoSlot);
            }
            let start = self.cursor.fetch_add(1, Ordering::Relaxed) % slice.len();
            let mut busy = false;
            let mut owner = None;
            if let Some((head, tail)) = slice.split_at_checked(start) {
                for slot in tail.iter().chain(head.iter()) {
                    let Some(mut cell) = slot.try_lock() else {
                        busy = true;
                        continue;
                    };
                    let Some(unique) = RegionalOwner::get_mut(&mut *cell) else {
                        continue;
                    };
                    unique.latch.reset()?;
                    unique.record.outcome.store(OPEN, Ordering::Release);
                    unique.record.armed.store(false, Ordering::Release);
                    unique.record.loans.store(1, Ordering::Release);
                    owner = Some(BodyRef {
                        control: ControlOwner::new(cell.try_clone()?),
                    });
                    break;
                }
            }
            owner.ok_or(if busy {
                MemoryError::Busy
            } else {
                MemoryError::NoSlot
            })?
        };
        let wait_owner = owner.try_clone()?;
        let waiter = owner.control.latch.wait()?;
        if let Some(admission) = &self.admission {
            let quota = admission.reserve([1], [0])?;
            owner.control.record.quota.with(|slot| *slot = Some(quota));
        }
        Ok(BodyVacancy {
            waiter,
            owner,
            wait_owner,
        })
    }
}
impl<E: Send + 'static> ReplyBodyVacancy<E> {
    /// Publishes body cancellation and transfers every previously admitted body resource.
    pub(crate) fn publish(self, cancellation: Cancellation) -> crate::body::BodyAdmission<E> {
        let (completion, wait) = self.completion.publish(cancellation);
        crate::body::BodyAdmission {
            completion,
            wait,
            channel: self.channel,
            resources: self.resources,
        }
    }
}
impl BodyVacancy {
    /// Claim a further physical waiter before the body is published. The
    /// eventual publication supplies cancellation; this waiter is not polled here.
    pub(crate) fn admit_wait(&self) -> Result<BodyWait, MemoryError> {
        self.owner.admit_wait()
    }
    /// Installs cancellation and returns separate producer and waiter owners.
    pub(crate) fn publish(self, cancellation: Cancellation) -> (BodyRef, BodyWait) {
        let Self {
            waiter,
            owner,
            wait_owner,
        } = self;
        owner
            .control
            .record
            .cancellation
            .with(|slot| *slot = Some(cancellation));
        (
            owner,
            BodyWait {
                waiter,
                owner: wait_owner,
            },
        )
    }
}
impl BodyRef {
    /// Retains the record and admits a fresh prepared latch listener.
    pub(crate) fn admit_wait(&self) -> Result<BodyWait, MemoryError> {
        let owner = self.try_clone()?;
        let waiter = self.control.latch.wait()?;
        Ok(BodyWait { waiter, owner })
    }
    /// Allows the first native disconnection to request producer cancellation.
    pub(crate) fn arm(&self) {
        self.control.record.armed.store(true, Ordering::Release);
    }
    /// Observes the current completion outcome with acquire ordering.
    pub(crate) fn outcome(&self) -> BodyOutcome {
        match self.control.record.outcome.load(Ordering::Acquire) {
            COMPLETED => BodyOutcome::Completed,
            DISCONNECTED => BodyOutcome::Disconnected,
            FAILED | crate::OutputLimit::MIN_CODE..=crate::OutputLimit::MAX_CODE => {
                BodyOutcome::Failed
            }
            _ => BodyOutcome::Open,
        }
    }
    /// Returns the output limit that won settlement, when one was recorded.
    pub(crate) fn output_limit(&self) -> Option<crate::OutputLimit> {
        crate::OutputLimit::from_code(self.control.record.outcome.load(Ordering::Acquire))
    }
    /// Records the first output-limit failure and opens the completion latch.
    pub(crate) fn fail_limit(&self, limit: crate::OutputLimit) {
        if self
            .control
            .record
            .outcome
            .compare_exchange(OPEN, limit.code(), Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
        {
            let _ = self.control.latch.open_now();
        }
    }
    /// Records the first terminal outcome and requests cancellation for an armed disconnect.
    pub(crate) fn settle(&self, outcome: BodyOutcome) {
        let next = match outcome {
            BodyOutcome::Open => return,
            BodyOutcome::Completed => COMPLETED,
            BodyOutcome::Disconnected => DISCONNECTED,
            BodyOutcome::Failed => FAILED,
        };
        if self
            .control
            .record
            .outcome
            .compare_exchange(OPEN, next, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return;
        }
        let _ = self.control.latch.open_now();
        if next == DISCONNECTED && self.control.record.armed.load(Ordering::Acquire) {
            let cancellation = self.control.record.cancellation.with(Option::take);
            if let Some(cancellation) = cancellation {
                let _ = cancellation.request();
            }
        }
    }
}
impl BodyRef {
    /// Retains the same record and records a further active body loan.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        let control = self.control.try_clone()?;
        control.record.loans.fetch_add(1, Ordering::Relaxed);
        Ok(Self {
            control: ControlOwner::new(control),
        })
    }
}
impl Drop for ControlOwner {
    /// Retires the last loan in cancellation, regional control, and quota order.
    fn drop(&mut self) {
        // Strong control ownership excludes reuse through cancellation destruction;
        // quota is declared first so it drops last even on unwind.
        let quota;
        // SAFETY: this mandatory owner is initialized once by new and taken
        // only here. ManuallyDrop prevents a second retirement during unwind.
        let control = unsafe { std::mem::ManuallyDrop::take(&mut self.0) };
        if control.record.loans.fetch_sub(1, Ordering::AcqRel) != 1 {
            drop(control);
            return;
        }
        quota = control.record.quota.with(Option::take);
        let cancellation = control.record.cancellation.with(Option::take);
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(|| drop(cancellation));
        failures.capture(|| drop(control));
        failures.capture(|| drop(quota));
        failures.finish();
    }
}
impl std::future::Future for BodyWait {
    /// Settled body outcome read from the retained record.
    type Output = BodyOutcome;
    /// Polls the prepared latch and reads the settled outcome once signaled.
    fn poll(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        let this = self.get_mut();
        match std::pin::Pin::new(&mut this.waiter).poll(cx) {
            std::task::Poll::Ready(()) => std::task::Poll::Ready(this.owner.outcome()),
            std::task::Poll::Pending => std::task::Poll::Pending,
        }
    }
}
impl BodyWait {
    /// Retains a signal owner for the record observed by this waiter.
    pub(crate) fn signal(&self) -> Result<BodyRef, MemoryError> {
        self.owner.try_clone()
    }
}

#[cfg(test)]
/// Checks publication, cancellation, and reuse of regional completion controls.
mod tests {
    use super::*;
    use effect::memory::{MemoryPlan, Partition, ResourceCapacity};
    use std::future::Future;
    use std::pin::pin;
    use std::task::{Context, Poll, Waker};
    #[test]
    /// Verifies that cold body admission and reuse stay within prepared storage.
    fn cold_body_control_publication_wait_cancel_and_reuse_are_region_funded()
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
        let cancellation =
            effect::PreparedCancellationPool::prepare(&memory, region, 1, 0)?.reserve()?;
        let witness = cancellation.try_clone()?;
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
            let mut pool = BodyPool::prepare(&memory, region, 1, 3)?;
            pool.install_admission(admission.try_clone()?)?;
            RegionalOwner::try_new_in(pool, memory.allocator(region)?)
        });
        let pool = pool?;
        assert_eq!(allocations, 0);
        assert!(BodyPool::control_alignment() <= 64);
        let _memory = memory.seal();
        let (result, allocations) = crate::prepared_native_bytes::tests::counted(|| {
            {
                let vacancy = pool.reserve()?;
                let extra = vacancy.admit_wait()?;
                let (completion, wait) = vacancy.publish(cancellation);
                let alias = completion.try_clone()?;
                completion.arm();
                alias.settle(BodyOutcome::Disconnected);
                assert!(witness.is_requested());
                assert!(matches!(pool.reserve(), Err(MemoryError::NoSlot)));
                assert_eq!(admission.usage().available_work, [0]);
                let mut wait = pin!(wait);
                let mut extra = pin!(extra);
                assert!(matches!(
                    wait.as_mut().poll(&mut Context::from_waker(Waker::noop())),
                    Poll::Ready(BodyOutcome::Disconnected)
                ));
                assert!(matches!(
                    extra.as_mut().poll(&mut Context::from_waker(Waker::noop())),
                    Poll::Ready(BodyOutcome::Disconnected)
                ));
                drop(alias);
                drop(completion);
            }
            assert_eq!(admission.usage().available_work, [1]);
            drop(pool.reserve()?);
            assert_eq!(admission.usage().available_work, [1]);
            Ok::<_, MemoryError>(())
        });
        result?;
        assert_eq!(allocations, 0);
        Ok(())
    }
}
