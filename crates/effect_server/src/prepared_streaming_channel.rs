//! Independent startup-backed streaming channels. Native pull is not transport settlement.
use bytes::Bytes;
use effect::memory::{
    Bytes as MemoryBytes, FixedVector, MemoryError, PreparedMemory, RegionAllocator, RegionId,
    RegionalOwner, SharedSlot, SlotPool,
};
use effect::{
    Exit, PreparedCleanupAccumulator, PreparedCleanupConfig, PreparedLatch, PreparedLatchWait,
    PreparedOneshotPool, PreparedPanicPool, PreparedPanicReservation, PreparedQueue,
    PreparedQueueCapacity, PreparedQueueOfferReservation, PreparedQueueReceiver, PreparedReceiver,
    PreparedSender, QueueCapacity, QueueError, QueueShutdown,
};
use http_body::Frame;
use std::alloc::{Allocator, Layout};
use std::future::Future;
use std::mem::ManuallyDrop;
use std::pin::Pin;
use std::ptr::NonNull;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering, fence};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll, RawWaker, RawWakerVTable, Waker};

/// Explicit physical streaming-channel and per-channel operation capacities.
#[derive(Clone, Copy, Debug)]
pub struct PreparedBodyChannelCapacity {
    /// Total reusable channels in this host.
    pub channels: usize,
    /// Actual inline pending frame cells per channel.
    pub payloads_per_channel: usize,
    /// Simultaneous accepted writer/acknowledgement records per channel.
    pub writers_per_channel: usize,
    /// Simultaneous blocking codec sinks per channel.
    pub blocking_sinks_per_channel: usize,
}
/// Region payload and separately classified startup System Arc controls.
#[derive(Clone, Copy, Debug)]
pub struct PreparedBodyChannelDemand {
    /// Region payload and pool metadata; allocator overhead and frame backing are separate.
    pub region_bytes: MemoryBytes,
    /// Record controls plus the host-owned pool control.
    pub startup_system_arc_controls: usize,
    /// Requested Arc payload bytes, excluding headers, padding and allocator rounding.
    pub startup_system_arc_payload_bytes: MemoryBytes,
    /// Independently held queue cleanup carriers per channel before data operations.
    pub shutdown_cleanup_buffers_per_channel: usize,
    /// Independently held queue panic diagnostics per channel before data operations.
    pub shutdown_diagnostics_per_channel: usize,
    /// Queue, native poll, receiver-retirement and frame-retirement diagnostics.
    pub receiver_diagnostics_per_channel: usize,
    /// Additional receiver acknowledgement cleanup carrier.
    pub receiver_cleanup_buffers_per_channel: usize,
    /// E-side carriers preadmitted per reply channel: three failure mappers and one aggregate.
    pub application_cleanup_buffers_per_channel: usize,
    /// Queue diagnostics needed by each simultaneously admitted writer.
    pub diagnostics_per_writer: usize,
    /// Queue cleanup carrier needed by each simultaneously admitted writer.
    pub cleanup_buffers_per_writer: usize,
    /// E cleanup carriers per admitted blocking sink (mapper plus aggregate).
    pub application_cleanup_buffers_per_blocking_sink: usize,
}
impl PreparedBodyChannelCapacity {
    /// Derive selected-region storage and separately supplied control authorities.
    ///
    /// # Errors
    ///
    /// Returns layout, arithmetic or selected body-policy validation failures
    /// when channel backing and control demand cannot be represented.
    pub fn demand(
        self,
        policy: crate::BodyPolicy,
    ) -> Result<PreparedBodyChannelDemand, MemoryError> {
        BodyChannelPool::demand(policy, self)
    }

    /// Compute exact fresh-partition bytes, alignment, and allocation count (including
    /// region allocator headers and rounding) for preparing this body-channel pool.
    ///
    /// # Errors
    ///
    /// Returns layout, arithmetic, or body-policy validation failures when the
    /// selected partition demand cannot be represented.
    pub fn partition_demand(
        self,
        policy: crate::BodyPolicy,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        BodyChannelPool::partition_demand(policy, self)
    }
}
/// Queue payload pairing one native frame with its pull acknowledgment.
struct Delivery {
    /// Native HTTP body frame owned until the receiver pulls or discards it.
    frame: Frame<Bytes>,
    /// One-shot sender signaled only when the native consumer pulls this frame.
    accepted: PreparedSender<()>,
}
/// Tracks completed shutdown stages and exclusive ownership of current shutdown work.
struct ShutdownProgress {
    /// Whether a close worker has claimed the next queue shutdown step.
    executing: bool,
    /// Whether draining has completed.
    drain_done: bool,
    /// Whether discarding has completed.
    discard_done: bool,
}
/// Tracks native receiver ownership and temporary withdrawal of its recorded failure.
struct ReceiverStatus {
    /// Whether receiver retirement owns the failure outside the state lock.
    failure_in_flight: bool,
    /// Whether the native receiver still retains the channel.
    live: bool,
}
/// State shared by writers, receiver, and the close driver.
struct State {
    /// Whether the queue is still at its initial startup state.
    first: bool,
    /// Whether new frame writes can be admitted.
    open: bool,
    /// Number of admitted writes whose native future or permit has not retired.
    active: usize,
    /// Requested queue transition, with discard taking precedence over drain.
    desired: Option<QueueShutdown>,
    /// Progress of queue shutdown.
    shutdown: ShutdownProgress,
    /// Status of receiver ownership and terminal failure publication.
    receiver: ReceiverStatus,
    /// One ordered failure slot for each of drain, discard, and native consumption.
    failures: [Option<(u8, BodyChannelFailure)>; 3],
    /// Next failure sequence used to restore observation order across phases.
    next_failure: u8,
}
/// Regional wake cell backing a `RawWakerVTable` without global-heap `Arc` allocation.
struct BlockingWakeCell {
    /// Counted owners retaining this wake cell (pool slot + active blocking sink + live wakers).
    references: AtomicUsize,
    /// Original regional allocator retained for final deallocation.
    allocator: RegionAllocator<'static>,
    /// Current waiting thread, retained only while a blocking sink has bound it.
    thread: Mutex<Option<std::thread::Thread>>,
}

/// Counted regional owner of one `BlockingWakeCell` with `RawWakerVTable` support.
struct BlockingWakeOwner(NonNull<BlockingWakeCell>);

// SAFETY: `BlockingWakeCell` synchronizes reference counts atomically and guards `thread`
// with a `Mutex`; `RegionAllocator<'static>` is `Send + Sync`.
unsafe impl Send for BlockingWakeOwner {}
unsafe impl Sync for BlockingWakeOwner {}

impl BlockingWakeOwner {
    /// Exact layout of one regional blocking-wake cell.
    const LAYOUT: Layout = Layout::new::<BlockingWakeCell>();

    /// Allocate and initialize a new blocking-wake cell in the caller's region.
    fn try_new_in(allocator: RegionAllocator<'static>) -> Result<Self, MemoryError> {
        let block = allocator
            .allocate(Self::LAYOUT)
            .map_err(|_| MemoryError::CollectionReservationFailed)?;
        let ptr = block.cast::<BlockingWakeCell>();
        // SAFETY: `block` is a unique live allocation of `Self::LAYOUT` from `allocator`.
        unsafe {
            ptr.as_ptr().write(BlockingWakeCell {
                references: AtomicUsize::new(1),
                allocator,
                thread: Mutex::new(None),
            });
        }
        Ok(Self(ptr))
    }

    /// Borrow the initialized wake cell while this strong handle keeps it live.
    const fn cell(&self) -> &BlockingWakeCell {
        // SAFETY: this strong handle retains one live reference to the cell.
        unsafe { self.0.as_ref() }
    }

    /// Check whether this registry entry is the sole owner (no live sink or waker aliases).
    fn is_unique(&self) -> bool {
        self.cell().references.load(Ordering::Acquire) == 1
    }

    /// Increment the strong count up to `isize::MAX`, refusing overflow without wrapping.
    fn try_retain(&self) -> Result<(), MemoryError> {
        self.cell()
            .references
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |count| {
                count
                    .checked_add(1)
                    .filter(|next| *next <= isize::MAX.unsigned_abs())
            })
            .map(|_| ())
            .map_err(|_| MemoryError::OwnerLimit)
    }

    /// Fallibly retain another strong handle to the same regional wake cell.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        self.try_retain()?;
        Ok(Self(self.0))
    }

    /// Unpark the currently bound blocking thread without holding the thread lock.
    fn notify(&self) {
        let thread = self
            .cell()
            .thread
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();
        if let Some(thread) = thread {
            thread.unpark();
        }
    }

    /// No-op vtable fallback if `RawWaker::clone` ever encounters `isize::MAX` saturation.
    const NOOP_VTABLE: RawWakerVTable = RawWakerVTable::new(
        Self::noop_clone,
        Self::noop_action,
        Self::noop_action,
        Self::noop_action,
    );

    const fn noop_clone(_: *const ()) -> RawWaker {
        RawWaker::new(std::ptr::null(), &Self::NOOP_VTABLE)
    }

    const fn noop_action(_: *const ()) {}

    /// Regional `RawWakerVTable` backed directly by `BlockingWakeCell`.
    const VTABLE: RawWakerVTable = RawWakerVTable::new(
        Self::clone_raw,
        Self::wake_raw,
        Self::wake_by_ref_raw,
        Self::drop_raw,
    );

    /// Fallibly retain a reference and wrap it into a native `Waker` with zero heap allocation.
    fn try_waker(&self) -> Result<Waker, MemoryError> {
        let owner = ManuallyDrop::new(self.try_clone()?);
        // SAFETY: transfers the freshly retained strong reference to `Self::VTABLE`.
        Ok(unsafe { Waker::from_raw(Self::raw(owner.0)) })
    }

    const fn raw(ptr: NonNull<BlockingWakeCell>) -> RawWaker {
        RawWaker::new(ptr.as_ptr().cast(), &Self::VTABLE)
    }

    const unsafe fn from_raw(data: *const ()) -> Self {
        // SAFETY: `Self::VTABLE` is paired exclusively with pointers created by `Self::raw`.
        Self(unsafe { NonNull::new_unchecked(data.cast_mut().cast()) })
    }

    unsafe fn clone_raw(data: *const ()) -> RawWaker {
        let original = ManuallyDrop::new(unsafe { Self::from_raw(data) });
        if original.try_retain().is_ok() {
            Self::raw(original.0)
        } else {
            Self::noop_clone(std::ptr::null())
        }
    }

    unsafe fn wake_raw(data: *const ()) {
        let owner = unsafe { Self::from_raw(data) };
        owner.notify();
    }

    unsafe fn wake_by_ref_raw(data: *const ()) {
        let owner = ManuallyDrop::new(unsafe { Self::from_raw(data) });
        owner.notify();
    }

    unsafe fn drop_raw(data: *const ()) {
        drop(unsafe { Self::from_raw(data) });
    }
}

impl Drop for BlockingWakeOwner {
    fn drop(&mut self) {
        if self.cell().references.fetch_sub(1, Ordering::Release) != 1 {
            return;
        }
        fence(Ordering::Acquire);
        let ptr = self.0.as_ptr();
        // SAFETY: last strong owner moves `allocator` out before dropping `thread`
        // and deallocating the exact `Self::LAYOUT` block.
        let allocator = unsafe { std::ptr::addr_of!((*ptr).allocator).read() };
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(|| unsafe {
            std::ptr::addr_of_mut!((*ptr).thread).drop_in_place();
        });
        failures.capture(|| unsafe {
            allocator.deallocate(self.0.cast(), Self::LAYOUT);
        });
        failures.capture(|| drop(allocator));
        failures.finish();
    }
}

/// Fixed registry of reusable regional blocking wake handles.
type BlockingRegistry = Mutex<FixedVector<'static, BlockingWakeOwner>>;
/// Physical channel storage that survives individual writer and receiver lifetimes.
struct Record {
    /// Queue owner temporarily taken by admission or shutdown.
    queue: Mutex<Option<PreparedQueue<Delivery>>>,
    /// Pool of one-shot frame acceptance channels.
    acks: PreparedOneshotPool<()>,
    /// Registry used to admit blocking waiters.
    blocking_wakes: BlockingRegistry,
    /// One-shot channels for typed failure from blocking codecs.
    blocking_failures: PreparedOneshotPool<RawBlockingFailure>,
    /// Preadmitted capacity for recording native poll and retirement panics.
    panics: PreparedPanicPool,
    /// Configuration used to reserve queue cleanup aggregation capacity.
    cleanup: PreparedCleanupConfig<QueueError>,
    /// Lock serializing admission, shutdown progress, and failure publication.
    state: Mutex<State>,
    /// Atomic mirror of `State::open` for lock-free closed fast-rejection in `Writer::begin`.
    open: AtomicBool,
}
/// Counted channel handle retaining the startup record and its settlement latch.
struct Control {
    /// Optional prepared byte backing used by blocking sinks.
    bytes_pool: Option<crate::PreparedNativeBytesPool>,
    /// Latch opened after writers, shutdown, and the native receiver retire.
    settlement: PreparedLatch,
    /// Checked-out physical slot containing the channel record.
    record: SharedSlot<'static, Record>,
}
/// Regional strong owner of one prepared channel control.
type ControlOwner = RegionalOwner<Control, RegionAllocator<'static>>;
/// Regional strong owner of the startup streaming channel pool.
pub type BodyChannelPoolOwner = RegionalOwner<BodyChannelPool, RegionAllocator<'static>>;
/// Shared registry of available controls with vacant entries during reservation.
type Registry = Mutex<FixedVector<'static, Option<ControlOwner>>>;
/// Startup-owned registry; no channel handle owns this registry.
pub struct BodyChannelPool {
    /// Physical registry used during channel admission and failure collection.
    registry: SharedSlot<'static, Registry>,
    /// Rotating start index for amortized O(1) free-channel lookup.
    cursor: AtomicUsize,
    /// Optional prepared backing for native data frames.
    bytes_pool: Option<crate::PreparedNativeBytesPool>,
    /// Optional writer pool used to provide prepared JSON output.
    json_writers: Option<Arc<effect::PreparedJsonWriterPool>>,
}
/// A reserved native receiver plus a writer sharing a startup control.
pub struct BodyChannelVacancy {
    /// Native receiver reserved before body execution.
    receiver: NativeReceiver,
    /// Writer sharing the same admitted channel.
    writer: Writer,
    /// Retirement observer admitted with the receiver and writer.
    settlement: SettlementWait,
}
/// One preadmitted channel-retirement observer; its record outlives the waiter.
pub struct SettlementWait {
    /// Reserved waiter for the channel's settlement latch.
    wait: PreparedLatchWait,
    /// Control retained until the settlement observer retires.
    _control: ControlOwner,
}
impl Future for SettlementWait {
    /// Completion of channel retirement.
    type Output = ();
    /// Poll the preadmitted settlement wait.
    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        Pin::new(&mut self.wait).poll(cx)
    }
}
/// Cloneable writer access; admitted writes have separate physical guards.
pub struct Writer {
    /// Shared physical channel control retained through writes and shutdown.
    control: ControlOwner,
    /// Optional prepared JSON writer pool supplied at startup.
    json_writers: Option<Arc<effect::PreparedJsonWriterPool>>,
}
/// Native consumer owns its receiver before any body program starts.
pub struct NativeReceiver {
    /// Native receiver and diagnostic reservations still owned by this consumer.
    live: Option<ReceiverLive>,
    /// Channel retained through pulls and receiver retirement.
    control: ControlOwner,
    /// Whether the native consumer has reported an end or terminal failure.
    ended: bool,
}
/// Native queue receiver and diagnostics reserved before any body pulls.
struct ReceiverLive {
    /// Native queue receive authority.
    receiver: PreparedQueueReceiver<Delivery>,
    /// Reservation for capturing a panic while polling the queue.
    first: PreparedPanicReservation,
    /// Reservation for capturing a panic while dropping the receiver.
    second: PreparedPanicReservation,
    /// Reservation for capturing a panic while dropping a partially pulled frame.
    third: PreparedPanicReservation,
    /// Capacity for aggregating failures during receiver retirement.
    cleanup: effect::CleanupFailures<QueueError>,
}
/// Raw queue failures are moved out for the host's typed aggregation.
#[derive(Clone, Copy)]
pub enum FailurePhase {
    /// Failure while draining accepted queued frames.
    Drain,
    /// Failure while discarding remaining frames.
    Discard,
    /// Failure from the native consumption path.
    Native,
}
/// Raw channel failures retaining both backing refusal and ordered queue cleanup outcomes.
pub enum BodyChannelFailure {
    /// Full queue outcome retaining cleanup, interruption and defect channels.
    Queue(
        /// Terminal outcome of the queue operation.
        Exit<(), QueueError>,
    ),
    /// Prepared channel operation could not acquire backing.
    Memory(
        /// Admission error from prepared channel backing.
        MemoryError,
    ),
    /// Backing refusal accompanied by the queue shutdown outcome.
    MemoryWithCleanup {
        /// Backing refusal that initiated channel cleanup.
        primary: MemoryError,
        /// Outcome of shutting down the queue after the refusal.
        cleanup: Exit<(), QueueError>,
    },
}
/// Result of an individual preadmitted frame write.
pub enum RawBlockingFailure {
    /// Prepared resources for the blocking write were unavailable.
    Memory(
        /// Admission error for the blocking frame write.
        MemoryError,
    ),
    /// Native receiver disconnected before accepting the write.
    Disconnected,
    /// Queue write or shutdown completed with this full outcome.
    Queue(
        /// Terminal outcome of the blocking queue operation.
        Exit<(), QueueError>,
    ),
}
/// Blocking codec writer retaining its prepared wake and one-shot failure publication.
pub struct BlockingSink {
    /// Shared writer used for the blocking sink's admitted frame writes.
    writer: Writer,
    /// Preallocated regional wake slot used to park until native progress is possible.
    wake: BlockingWakeOwner,
    /// One-shot sender for the first typed blocking write failure.
    failure: Option<PreparedSender<RawBlockingFailure>>,
}
/// Acceptance outcome of one preadmitted asynchronous frame write.
pub enum WriteStatus {
    /// The native consumer accepted the frame.
    Accepted,
    /// The native consumer disconnected before acceptance.
    Disconnected,
    /// The queue operation completed with this full failure outcome.
    QueueFailed(
        /// Terminal outcome of the asynchronous queue write.
        Exit<(), QueueError>,
    ),
}
/// Output of the native receiver; acknowledgement occurs only on Item.
pub enum Pull {
    /// One frame whose producer may now receive acceptance acknowledgment.
    Item(
        /// Native frame awaiting acceptance acknowledgment.
        Frame<Bytes>,
    ),
    /// The native receiver reached the end of the channel.
    End,
    /// The receiver recorded a failure for typed host aggregation.
    Failed,
}
/// Calculate the byte size of a fixed array, rejecting an invalid layout.
fn array<T>(count: usize) -> Result<MemoryBytes, MemoryError> {
    Ok(MemoryBytes::new(
        std::alloc::Layout::array::<T>(count)
            .map_err(|_| MemoryError::InvalidLayout)?
            .size(),
    ))
}
impl BodyChannelPool {
    /// Calculate checked startup demand for queues, acknowledgments, wakes, and retirement.
    pub(crate) fn demand(
        policy: crate::BodyPolicy,
        capacity: PreparedBodyChannelCapacity,
    ) -> Result<PreparedBodyChannelDemand, MemoryError> {
        let q = PreparedQueue::<Delivery>::demand(
            QueueCapacity::Bounded(policy.frames),
            PreparedQueueCapacity {
                payloads: capacity.payloads_per_channel,
                producers: capacity.writers_per_channel,
                takers: 1,
            },
        )?;
        let blocking = MemoryBytes::new(BlockingWakeOwner::LAYOUT.size())
            .checked_mul(capacity.blocking_sinks_per_channel)?
            .checked_add(array::<BlockingWakeOwner>(
                capacity.blocking_sinks_per_channel,
            )?)?
            .checked_add(PreparedOneshotPool::<RawBlockingFailure>::storage_bytes(
                capacity.blocking_sinks_per_channel,
            )?)?;
        let per_channel = q
            .region_bytes
            .checked_add(PreparedOneshotPool::<()>::storage_bytes(
                capacity.writers_per_channel,
            )?)?
            .checked_add(blocking)?
            .checked_add(PreparedLatch::storage_bytes(1)?)?
            .checked_add(ControlOwner::storage_bytes())?;
        let region_bytes = SlotPool::<Record>::storage_bytes(capacity.channels)?
            .checked_add(SlotPool::<Registry>::storage_bytes(1)?)?
            .checked_add(array::<Option<ControlOwner>>(capacity.channels)?)?
            .checked_add(per_channel.checked_mul(capacity.channels)?)?
            .checked_add(BodyChannelPoolOwner::storage_bytes())?;
        Ok(PreparedBodyChannelDemand {
            region_bytes,
            startup_system_arc_controls: 0,
            startup_system_arc_payload_bytes: MemoryBytes::new(0),
            shutdown_cleanup_buffers_per_channel: q.shutdown_cleanup_buffers,
            shutdown_diagnostics_per_channel: q.shutdown_panic_slots,
            receiver_diagnostics_per_channel: q
                .take_panic_slots
                .checked_add(3)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            receiver_cleanup_buffers_per_channel: 2,
            application_cleanup_buffers_per_channel: 4,
            diagnostics_per_writer: q.offer_panic_slots,
            cleanup_buffers_per_writer: 1,
            application_cleanup_buffers_per_blocking_sink: 2,
        })
    }

    /// Compute exact fresh-partition bytes, alignment, and allocation count for preparing
    /// a `BodyChannelPoolOwner` (including every sub-allocation header and rounding).
    pub(crate) fn partition_demand(
        policy: crate::BodyPolicy,
        capacity: PreparedBodyChannelCapacity,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        use crate::partition_demand::{
            fixed_vector_demand, prepared_latch_demand, prepared_oneshot_demand,
            prepared_queue_demand, regional_owner_demand, slot_pool_demand,
        };
        let _ = Self::demand(policy, capacity)?;
        let queue_demand = prepared_queue_demand::<Delivery>(
            QueueCapacity::Bounded(policy.frames),
            PreparedQueueCapacity {
                payloads: capacity.payloads_per_channel,
                producers: capacity.writers_per_channel,
                takers: 1,
            },
        )?;
        let acks_demand = prepared_oneshot_demand::<()>(capacity.writers_per_channel)?;
        let wake_cells = crate::PartitionDemand::for_repeated_layout(
            BlockingWakeOwner::LAYOUT,
            capacity.blocking_sinks_per_channel,
        )?;
        let wake_vec =
            fixed_vector_demand::<BlockingWakeOwner>(capacity.blocking_sinks_per_channel)?;
        let blocking_failures =
            prepared_oneshot_demand::<RawBlockingFailure>(capacity.blocking_sinks_per_channel)?;
        let latch = prepared_latch_demand(1)?;
        let control = regional_owner_demand::<Control>()?;
        let per_channel = queue_demand
            .checked_add(acks_demand)?
            .checked_add(wake_cells)?
            .checked_add(wake_vec)?
            .checked_add(blocking_failures)?
            .checked_add(latch)?
            .checked_add(control)?;
        slot_pool_demand::<Record>(capacity.channels)?
            .checked_add(fixed_vector_demand::<Option<ControlOwner>>(
                capacity.channels,
            )?)?
            .checked_add(slot_pool_demand::<Registry>(1)?)?
            .checked_add(per_channel.checked_mul(capacity.channels)?)?
            .checked_add(regional_owner_demand::<Self>()?)
    }

    /// Prepare fixed channel slots and their regional owner in the selected region.
    pub(crate) fn prepare_owner(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        policy: crate::BodyPolicy,
        capacity: PreparedBodyChannelCapacity,
        cleanup: &PreparedCleanupConfig<QueueError>,
        panics: &PreparedPanicPool,
    ) -> Result<BodyChannelPoolOwner, MemoryError> {
        let pool = Self::prepare(memory, region, policy, capacity, cleanup, panics)?;
        RegionalOwner::try_new_in(pool, memory.allocator(region)?)
    }

    /// Prepare fixed channel slots and their physical queue resources in the selected region.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        policy: crate::BodyPolicy,
        capacity: PreparedBodyChannelCapacity,
        cleanup: &PreparedCleanupConfig<QueueError>,
        panics: &PreparedPanicPool,
    ) -> Result<Self, MemoryError> {
        let _ = Self::demand(policy, capacity)?;
        let slots = memory.slots(region, capacity.channels, |_| {
            let queue = PreparedQueue::prepare(
                memory,
                region,
                QueueCapacity::Bounded(policy.frames),
                PreparedQueueCapacity {
                    payloads: capacity.payloads_per_channel,
                    producers: capacity.writers_per_channel,
                    takers: 1,
                },
                cleanup,
                panics,
            )?;
            let acks = PreparedOneshotPool::prepare(memory, region, capacity.writers_per_channel)?;
            let mut wakes = FixedVector::prepare(
                memory.allocator(region)?,
                capacity.blocking_sinks_per_channel,
            )?;
            for _ in 0..capacity.blocking_sinks_per_channel {
                wakes
                    .push(BlockingWakeOwner::try_new_in(memory.allocator(region)?)?)
                    .map_err(|_| MemoryError::NoSlot)?;
            }
            let blocking_failures =
                PreparedOneshotPool::prepare(memory, region, capacity.blocking_sinks_per_channel)?;
            Ok(Record {
                queue: Mutex::new(Some(queue)),
                acks,
                blocking_wakes: Mutex::new(wakes),
                blocking_failures,
                panics: panics.try_clone()?,
                cleanup: cleanup.try_clone()?,
                state: Mutex::new(State {
                    first: true,
                    open: false,
                    active: 0,
                    desired: None,
                    shutdown: ShutdownProgress {
                        executing: false,
                        drain_done: false,
                        discard_done: false,
                    },
                    receiver: ReceiverStatus {
                        failure_in_flight: false,
                        live: false,
                    },
                    failures: [None, None, None],
                    next_failure: 0,
                }),
                open: AtomicBool::new(false),
            })
        })?;
        let mut controls = FixedVector::prepare(memory.allocator(region)?, capacity.channels)?;
        for _ in 0..capacity.channels {
            let control = RegionalOwner::try_new_in(
                Control {
                    bytes_pool: None,
                    settlement: PreparedLatch::prepare(memory, region, 1)?,
                    record: slots.checkout()?.share(),
                },
                memory.allocator(region)?,
            )?;
            controls
                .push(Some(control))
                .map_err(|_| MemoryError::NoSlot)?;
        }
        let mut controls = Some(controls);
        let registry = memory.slots(region, 1, |_| {
            Ok(Mutex::new(controls.take().ok_or(MemoryError::NoSlot)?))
        })?;
        Ok(Self {
            registry: registry.checkout()?.share(),
            cursor: AtomicUsize::new(0),
            bytes_pool: None,
            json_writers: None,
        })
    }
}
/// Restores an admitted control to its original registry position on early return.
struct RegistryClaim<'a> {
    /// Registry containing the reserved vacancy.
    registry: &'a Registry,
    /// Position to which the control is returned.
    index: usize,
    /// Control still held by this claim until explicit transfer.
    control: Option<ControlOwner>,
}
impl Drop for RegistryClaim<'_> {
    /// Restore the control when admission has not consumed this claim.
    fn drop(&mut self) {
        if let Some(control) = self.control.take() {
            let mut registry = self
                .registry
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if let Some(entry) = registry.as_mut_slice().get_mut(self.index) {
                debug_assert!(entry.is_none());
                *entry = Some(control);
            }
            drop(registry);
        }
    }
}
/// Puts the temporarily borrowed queue owner back into its channel record.
struct QueueRestore<'a> {
    /// Channel record awaiting its queue owner.
    record: &'a Record,
    /// Queue held outside its record during admission.
    queue: Option<PreparedQueue<Delivery>>,
}
impl Drop for QueueRestore<'_> {
    /// Return the queue to the vacant record slot before leaving admission.
    fn drop(&mut self) {
        if let Some(queue) = self.queue.take() {
            let mut gate = self
                .record
                .queue
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            debug_assert!(gate.is_none());
            *gate = Some(queue);
        }
    }
}
/// Discards a reopened queue if channel admission does not complete.
struct ReopenRollback<'a> {
    /// Record that receives any failure from rollback.
    record: &'a Record,
    /// Queue whose reopen operation is still provisional.
    queue: &'a mut PreparedQueue<Delivery>,
    /// Whether dropping the guard must perform rollback.
    armed: bool,
}
impl Drop for ReopenRollback<'_> {
    /// Discard an unsuccessfully reopened queue and retain any cleanup failure.
    fn drop(&mut self) {
        if self.armed {
            let outcome = self.queue.shutdown_now(QueueShutdown::Discard);
            {
                let mut state = self
                    .record
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                state.first = false;
            }
            match outcome {
                Ok(Exit::Success(())) => {}
                Ok(outcome) => {
                    record_failure_record(
                        self.record,
                        FailurePhase::Discard,
                        BodyChannelFailure::Queue(outcome),
                    );
                }
                Err(error) => {
                    record_failure_record(
                        self.record,
                        FailurePhase::Discard,
                        BodyChannelFailure::Memory(error),
                    );
                }
            }
        }
    }
}
impl BodyChannelPool {
    /// Reserve an unshared control only after its previous channel has retired.
    fn reserve_control(&self) -> Result<(usize, ControlOwner), MemoryError> {
        {
            let mut registry = self
                .registry
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let slice = registry.as_mut_slice();
            let mut chosen = None;
            if !slice.is_empty() {
                let len = slice.len();
                let start = self.cursor.load(Ordering::Relaxed) % len;
                if let Some((head, tail)) = slice.split_at_mut_checked(start) {
                    let entries = tail
                        .iter_mut()
                        .enumerate()
                        .map(|(offset, entry)| (start + offset, entry))
                        .chain(head.iter_mut().enumerate());
                    for (index, entry) in entries {
                        if let Some(control) = entry.as_mut()
                            && RegionalOwner::get_mut(control).is_some()
                        {
                            let state = control
                                .record
                                .state
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner);
                            let ready = state.failures.iter().all(Option::is_none)
                                && !state.open
                                && state.active == 0
                                && !state.shutdown.executing
                                && !state.receiver.live;
                            drop(state);
                            if ready {
                                let next = index + 1;
                                self.cursor
                                    .store(if next == len { 0 } else { next }, Ordering::Relaxed);
                                chosen = entry.take().map(|control| (index, control));
                                break;
                            }
                        }
                    }
                }
            }
            drop(registry);
            chosen
        }
        .ok_or(MemoryError::NoSlot)
    }
    /// Reserve a unique record, reopen its actual queue if needed, and admit
    /// the persistent native receiver before publishing either endpoint.
    pub(crate) fn reserve(&self) -> Result<BodyChannelVacancy, MemoryError> {
        let (index, control) = self.reserve_control()?;
        let mut claim = RegistryClaim {
            registry: &self.registry,
            index,
            control: Some(control),
        };
        let control = claim
            .control
            .as_mut()
            .ok_or(MemoryError::ConstructionUnbound)?;
        let settlement = {
            let unique = RegionalOwner::get_mut(control).ok_or(MemoryError::Busy)?;
            if unique.bytes_pool.is_none() {
                unique.bytes_pool = self
                    .bytes_pool
                    .as_ref()
                    .map(crate::PreparedNativeBytesPool::try_clone)
                    .transpose()?;
            }
            unique.settlement.reset()?;
            unique.settlement.wait()?
        };
        let record = &control.record;
        let queue = record
            .queue
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
            .ok_or(MemoryError::ConstructionUnbound)?;
        let mut queue = QueueRestore {
            record,
            queue: Some(queue),
        };
        let first_diagnostic = record.panics.try_reserve()?;
        let second_diagnostic = record.panics.try_reserve()?;
        let third_diagnostic = record.panics.try_reserve()?;
        let cleanup = record.cleanup.reserve_failures()?;
        let receiver_control = control.try_clone()?;
        let writer_control = control.try_clone()?;
        let settlement_control = control.try_clone()?;
        let first = record
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .first;
        let queue_ref = queue
            .queue
            .as_mut()
            .ok_or(MemoryError::ConstructionUnbound)?;
        if !first {
            queue_ref.rearm_quiescent()?;
        }
        let mut rollback = ReopenRollback {
            record,
            queue: queue_ref,
            armed: !first,
        };
        let receiver = rollback.queue.native_receiver()?;
        rollback.armed = false;
        drop(rollback);
        {
            let mut state = record
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.first = false;
            state.open = true;
            record.open.store(true, Ordering::Release);
            state.receiver.live = true;
            state.desired = None;
            state.shutdown.drain_done = false;
            state.shutdown.discard_done = false;
            state.next_failure = 0;
        }
        drop(queue);
        let vacancy = BodyChannelVacancy {
            receiver: NativeReceiver {
                live: Some(ReceiverLive {
                    receiver,
                    first: first_diagnostic,
                    second: second_diagnostic,
                    third: third_diagnostic,
                    cleanup,
                }),
                control: receiver_control,
                ended: false,
            },
            writer: Writer {
                control: writer_control,
                json_writers: self.json_writers.clone(),
            },
            settlement: SettlementWait {
                wait: settlement,
                _control: settlement_control,
            },
        };
        drop(claim);
        Ok(vacancy)
    }
    /// Recover one previously retained close or native-pull failure, if any.
    pub(crate) fn take_failure(&self) -> Option<(FailurePhase, BodyChannelFailure)> {
        let control = {
            let registry = self
                .registry
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            registry
                .as_slice()
                .iter()
                .flatten()
                .find(|control| {
                    let state = control
                        .record
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    settled(&state)
                        && !state.receiver.failure_in_flight
                        && state.failures.iter().any(Option::is_some)
                })
                .and_then(|control| control.try_clone().ok())
        }?;
        take_failure(&control)
    }
}
impl BodyChannelPool {
    /// Install the startup JSON writer pool once.
    pub(crate) fn install_json_writers(
        &mut self,
        pool: Arc<effect::PreparedJsonWriterPool>,
    ) -> Result<(), MemoryError> {
        if self.json_writers.is_some() {
            return Err(MemoryError::Busy);
        }
        self.json_writers = Some(pool);
        Ok(())
    }
    /// Install the startup native byte pool once.
    pub(crate) fn install_bytes_pool(
        &mut self,
        pool: crate::PreparedNativeBytesPool,
    ) -> Result<(), MemoryError> {
        if self.bytes_pool.is_some() {
            return Err(MemoryError::Busy);
        }
        self.bytes_pool = Some(pool);
        Ok(())
    }
}
impl BodyChannelVacancy {
    /// Transfer the preadmitted reader, writer, and retirement observer to the caller.
    pub(crate) fn split(self) -> (NativeReceiver, Writer, SettlementWait) {
        (self.receiver, self.writer, self.settlement)
    }
}
impl Writer {
    /// Retain the same channel and optional writer backing with checked regional ownership.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            control: self.control.try_clone()?,
            json_writers: self.json_writers.clone(),
        })
    }
    /// Borrow the optional startup backing for JSON writers.
    pub(crate) const fn json_writers(&self) -> Option<&Arc<effect::PreparedJsonWriterPool>> {
        self.json_writers.as_ref()
    }
    /// Borrow the prepared byte pool used by this channel.
    pub(crate) fn bytes_pool(&self) -> Option<&crate::PreparedNativeBytesPool> {
        self.control.bytes_pool.as_ref()
    }
    /// Admit a blocking wake slot and one-shot failure channel before returning the sink.
    pub(crate) fn blocking_sink(
        &self,
    ) -> Result<(BlockingSink, PreparedReceiver<RawBlockingFailure>), MemoryError> {
        self.bytes_pool()
            .ok_or(MemoryError::MissingRuntimeStorage)?;
        let wake = {
            let mut wakes = self
                .control
                .record
                .blocking_wakes
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let mut selected = None;
            for wake in wakes.as_mut_slice() {
                if wake.is_unique() {
                    selected = Some(wake.try_clone()?);
                    break;
                }
            }
            drop(wakes);
            selected.ok_or(MemoryError::NoSlot)?
        };
        let writer = self.try_clone()?;
        let (failure, receiver) = self.control.record.blocking_failures.try_channel()?;
        Ok((
            BlockingSink {
                writer,
                wake,
                failure: Some(failure),
            },
            receiver,
        ))
    }
    /// Reserve acknowledgement and queue backing before constructing a frame.
    pub(crate) fn begin(&self) -> Result<WritePermit, MemoryError> {
        if !self.control.record.open.load(Ordering::Acquire) {
            return Err(MemoryError::Closed);
        }
        let guard_control = self.control.try_clone()?;
        let (accepted, wait) = self.control.record.acks.try_channel()?;
        let queue = {
            let queue = self
                .control
                .record
                .queue
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            queue.as_ref().ok_or(MemoryError::Closed)?.try_clone()?
        };
        let reservation = queue.reserve_native_offer()?;
        drop(queue);
        {
            let mut state = self
                .control
                .record
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if !state.open {
                return Err(MemoryError::Closed);
            }
            state.active = state
                .active
                .checked_add(1)
                .ok_or(MemoryError::ArithmeticOverflow)?;
        }
        Ok(WritePermit {
            reservation,
            accepted,
            wait,
            guard: WriteGuard {
                control: guard_control,
            },
        })
    }
    /// Reject new writes; accepted writes retain their owners until retirement.
    pub(crate) fn finish(&self) {
        request_close(&self.control, QueueShutdown::Drain);
    }
    /// Take one raw close/native-pull failure for later host aggregation.
    pub(crate) fn take_failure(&self) -> Option<(FailurePhase, BodyChannelFailure)> {
        take_failure(&self.control)
    }
}
impl BlockingSink {
    /// Copy bytes into prepared backing and wait for the native client's pull acknowledgment.
    pub(crate) fn write_chunk(&mut self, bytes: &[u8]) -> Result<(), ()> {
        if self.failure.is_none() {
            return Err(());
        }
        let permit = match self.writer.begin() {
            Ok(permit) => permit,
            Err(MemoryError::Closed) => return self.fail(RawBlockingFailure::Disconnected),
            Err(error) => return self.fail(RawBlockingFailure::Memory(error)),
        };
        let bytes = match self
            .writer
            .bytes_pool()
            .ok_or(MemoryError::MissingRuntimeStorage)
            .and_then(|pool| pool.try_copy(bytes))
        {
            Ok(bytes) => bytes,
            Err(error) => return self.fail(RawBlockingFailure::Memory(error)),
        };
        let frame = Frame::data(bytes);
        let future = permit.send(frame);
        let result = match self.wait(future) {
            Ok(result) => result,
            Err(error) => return self.fail(RawBlockingFailure::Memory(error)),
        };
        match result {
            WriteStatus::Accepted => Ok(()),
            WriteStatus::Disconnected => self.fail(RawBlockingFailure::Disconnected),
            WriteStatus::QueueFailed(exit) => self.fail(RawBlockingFailure::Queue(exit)),
        }
    }
    /// Publish the first typed blocking failure and report the write as failed.
    fn fail(&mut self, failure: RawBlockingFailure) -> Result<(), ()> {
        if let Some(sender) = self.failure.take() {
            let _ = sender.send(failure);
        }
        Err(())
    }
    /// Poll a frame write while binding wake notifications to the calling thread.
    fn wait<F: Future<Output = WriteStatus>>(&self, future: F) -> Result<WriteStatus, MemoryError> {
        /// Clears the current thread binding when the blocking wait ends.
        struct Binding<'a>(
            /// Wake handle whose temporary thread binding is cleared on drop.
            &'a BlockingWakeOwner,
        );
        impl Drop for Binding<'_> {
            /// Remove the bound thread and drop its handle outside the lock.
            fn drop(&mut self) {
                let old = self
                    .0
                    .cell()
                    .thread
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take();
                drop(old);
            }
        }
        let waker = self.wake.try_waker()?;
        *self
            .wake
            .cell()
            .thread
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(std::thread::current());
        let binding = Binding(&self.wake);
        let outcome = {
            let mut context = Context::from_waker(&waker);
            let mut future = std::pin::pin!(future);
            loop {
                match future.as_mut().poll(&mut context) {
                    Poll::Ready(value) => break value,
                    Poll::Pending => std::thread::park(),
                }
            }
        };
        drop(binding);
        Ok(outcome)
    }
}
/// Field order retires both physical offer and ack endpoints before the write count.
pub struct WritePermit {
    /// Prepared queue offer reserved before constructing a frame.
    reservation: PreparedQueueOfferReservation<Delivery>,
    /// Sender used by the native reader to acknowledge this frame.
    accepted: PreparedSender<()>,
    /// Receiver awaited by the writer after a successful queue offer.
    wait: PreparedReceiver<()>,
    /// Counts the write through offer and acknowledgment retirement.
    guard: WriteGuard,
}
/// Counts one admitted write until both its offer and acknowledgment resources retire.
struct WriteGuard {
    /// Channel control whose active-write count this guard holds.
    control: ControlOwner,
}
impl Drop for WriteGuard {
    /// Retire the write and continue any shutdown enabled by the new count.
    fn drop(&mut self) {
        let (mode, should_notify) = {
            let mut state = self
                .control
                .record
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            debug_assert!(state.active > 0);
            state.active -= 1;
            let mode = claim_close_locked(&mut state);
            let should_notify = mode.is_none() && settled(&state);
            drop(state);
            (mode, should_notify)
        };
        if let Some(mode) = mode {
            drive_close_claimed(&self.control, mode);
            return;
        }
        if should_notify {
            let _ = self.control.settlement.open_now();
        }
    }
}
/// The pinned future is destroyed before the active write guard retires.
pub struct WriteFuture<F> {
    /// Pinned offer and acknowledgment future, dropped before the write guard.
    future: Option<F>,
    /// Active-write owner transferred from the reservation.
    guard: Option<WriteGuard>,
}
impl<F: Future<Output = WriteStatus>> Future for WriteFuture<F> {
    /// Native acceptance or typed failure of the admitted frame write.
    type Output = WriteStatus;
    /// Poll the write, then retire its future before releasing its guard.
    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        // SAFETY: future is structurally pinned; set(None) drops it in place.
        let mut future = unsafe { self.as_mut().map_unchecked_mut(|this| &mut this.future) };
        let outcome = match future.as_mut().as_pin_mut() {
            Some(future) => match future.poll(cx) {
                Poll::Ready(value) => value,
                Poll::Pending => return Poll::Pending,
            },
            None => return Poll::Pending,
        };
        future.set(None);
        // SAFETY: guard is not pinned and is taken only after the future was destroyed.
        let guard = unsafe { self.get_unchecked_mut() }.guard.take();
        drop(guard);
        Poll::Ready(outcome)
    }
}
impl WritePermit {
    /// Install the frame after admission and await actual native pull acknowledgement.
    pub(crate) fn send(
        self,
        frame: Frame<Bytes>,
    ) -> WriteFuture<impl Future<Output = WriteStatus> + Send> {
        let Self {
            reservation,
            accepted,
            wait,
            guard,
        } = self;
        let offer = reservation.start(move || Delivery { frame, accepted });
        let future = async move {
            match offer.await {
                Exit::Success(()) => match wait.await {
                    Ok(()) => WriteStatus::Accepted,
                    Err(_) => WriteStatus::Disconnected,
                },
                failure @ (Exit::Fail(_)
                | Exit::Die(_)
                | Exit::Interrupted
                | Exit::FinalizationFailed(_)) => WriteStatus::QueueFailed(failure),
            }
        };
        WriteFuture {
            future: Some(future),
            guard: Some(guard),
        }
    }
}
/// Result recorded inside the native pull's panic boundary.
enum Polled {
    /// A frame was pulled and its acknowledgment was sent.
    Item,
    /// The prepared queue shut down without delivering another frame.
    End,
    /// Polling the queue produced a terminal outcome.
    Queue(
        /// Queue outcome retaining its full terminal and cleanup details.
        Exit<(), QueueError>,
    ),
    /// Native polling could not retain or admit prepared backing.
    Memory(
        /// Capacity or ownership error from native pulling.
        MemoryError,
    ),
}
impl NativeReceiver {
    /// Record missing receiver binding and request discard without acknowledging a frame.
    fn unbound_poll(&mut self) -> Poll<Pull> {
        // Nothing was pulled or acknowledged. Keep receiver-retirement and
        // cleanup authorities in this owner for the existing Drop path.
        self.ended = true;
        record_failure(
            &self.control,
            FailurePhase::Native,
            BodyChannelFailure::Memory(MemoryError::ConstructionUnbound),
        );
        request_close(&self.control, QueueShutdown::Discard);
        Poll::Ready(Pull::Failed)
    }
    /// Poll under a preadmitted panic boundary; acknowledgement occurs only on pull.
    pub(crate) fn poll_pull(&mut self, cx: &mut Context<'_>) -> Poll<Pull> {
        if self.ended {
            return Poll::Ready(Pull::End);
        }
        let Some(mut live) = self.live.take() else {
            return self.unbound_poll();
        };
        let mut frame = None;
        let polled = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            match live.receiver.poll_take(cx) {
                Poll::Pending => Poll::Pending,
                Poll::Ready(Ok(Exit::Success(item))) => {
                    let Delivery {
                        frame: item,
                        accepted,
                    } = item.into_inner();
                    frame = Some(item);
                    let _ = accepted.send(());
                    Poll::Ready(Polled::Item)
                }
                Poll::Ready(Ok(Exit::Fail(QueueError::Shutdown))) => Poll::Ready(Polled::End),
                Poll::Ready(Ok(Exit::Die(defect))) => Poll::Ready(Polled::Queue(Exit::Die(defect))),
                Poll::Ready(Ok(Exit::Interrupted)) => Poll::Ready(Polled::Queue(Exit::Interrupted)),
                Poll::Ready(Ok(Exit::FinalizationFailed(details))) => {
                    Poll::Ready(Polled::Queue(Exit::FinalizationFailed(details)))
                }
                Poll::Ready(Err(error)) => Poll::Ready(Polled::Memory(error)),
            }
        }));
        match polled {
            Ok(Poll::Pending) => {
                self.live = Some(live);
                Poll::Pending
            }
            Ok(Poll::Ready(Polled::Item)) => {
                self.live = Some(live);
                let Some(frame) = frame.take() else {
                    return self.unbound_poll();
                };
                Poll::Ready(Pull::Item(frame))
            }
            Ok(Poll::Ready(Polled::End)) => {
                self.live = Some(live);
                self.ended = true;
                Poll::Ready(Pull::End)
            }
            Ok(Poll::Ready(Polled::Queue(outcome))) => {
                self.live = Some(live);
                self.ended = true;
                record_failure(
                    &self.control,
                    FailurePhase::Native,
                    BodyChannelFailure::Queue(outcome),
                );
                Poll::Ready(Pull::Failed)
            }
            Ok(Poll::Ready(Polled::Memory(error))) => {
                self.live = Some(live);
                self.ended = true;
                record_failure(
                    &self.control,
                    FailurePhase::Native,
                    BodyChannelFailure::Memory(error),
                );
                Poll::Ready(Pull::Failed)
            }
            Err(payload) => self.finish_panicked_poll(live, frame, payload),
        }
    }
    /// Capture a pull panic and append failures from retiring the receiver and pulled frame.
    fn finish_panicked_poll(
        &mut self,
        live: ReceiverLive,
        frame: Option<Frame<Bytes>>,
        payload: Box<dyn std::any::Any + Send>,
    ) -> Poll<Pull> {
        self.ended = true;
        let ReceiverLive {
            receiver,
            first: diagnostic,
            second: receiver_retirement,
            third: frame_retirement,
            cleanup,
        } = live;
        let receiver_panic =
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(receiver))).err();
        let frame_panic =
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(frame))).err();
        let mut outcome = PreparedCleanupAccumulator::from_reserved(
            Exit::Die(diagnostic.capture(payload)),
            cleanup,
        );
        if let Some(payload) = receiver_panic {
            outcome.append_cleanup(Exit::Die(receiver_retirement.capture(payload)));
        }
        if let Some(payload) = frame_panic {
            outcome.append_cleanup(Exit::Die(frame_retirement.capture(payload)));
        }
        record_failure(
            &self.control,
            FailurePhase::Native,
            BodyChannelFailure::Queue(outcome.finish()),
        );
        request_close(&self.control, QueueShutdown::Discard);
        Poll::Ready(Pull::Failed)
    }
}
impl Drop for NativeReceiver {
    /// Retire the receiver and its diagnostics before signaling channel settlement.
    fn drop(&mut self) {
        /// Requests discard after the receiver's native queue authority has retired.
        struct Disconnect<'a>(
            /// Retained channel used to request discard after receiver cleanup.
            &'a ControlOwner,
        );
        impl Drop for Disconnect<'_> {
            /// Close writer admission and request discard on receiver departure.
            fn drop(&mut self) {
                request_close(self.0, QueueShutdown::Discard);
            }
        }
        /// Marks native receiver retirement after discard has been requested.
        struct Retired<'a>(
            /// Channel whose receiver retirement is signaled on drop.
            &'a Control,
        );
        impl Drop for Retired<'_> {
            /// Clear the live receiver flag and notify settlement if it is now possible.
            fn drop(&mut self) {
                let ready = {
                    let mut state = self
                        .0
                        .record
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    state.receiver.live = false;
                    let ready = settled(&state);
                    drop(state);
                    ready
                };
                if ready {
                    let _ = self.0.settlement.open_now();
                }
            }
        }
        // Keep unused reservations through close and retirement notifications, as
        // the original receiver fields were retained until this destructor returned.
        let cleanup;
        let _retained_diagnostics;
        let retired = Retired(&self.control);
        let close = Disconnect(&self.control);
        if let Some(live) = self.live.take() {
            let ReceiverLive {
                receiver,
                first,
                second: diagnostic,
                third,
                cleanup: live_cleanup,
            } = live;
            cleanup = live_cleanup;
            _retained_diagnostics = (first, third);
            let mut failure = ReceiverFailureGuard::new(&self.control);
            if let Err(payload) =
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(receiver)))
            {
                failure.append(diagnostic.capture(payload), cleanup);
            }
            drop(failure);
        }
        drop(close);
        drop(retired);
    }
}

// The three fixed positions are independent authorities: Drain, Discard, and
// the receiver's one terminal native failure. No phase can publish twice.
/// Record the first failure for a phase with its observation order.
fn store_failure(state: &mut State, phase: FailurePhase, failure: BodyChannelFailure) {
    let [drain, discard, native] = &mut state.failures;
    let slot = match phase {
        FailurePhase::Drain => drain,
        FailurePhase::Discard => discard,
        FailurePhase::Native => native,
    };
    debug_assert!(slot.is_none());
    let order = state.next_failure;
    state.next_failure += 1;
    *slot = Some((order, failure));
}
/// Publish an ordered phase failure under the channel state lock.
fn record_failure_record(record: &Record, phase: FailurePhase, failure: BodyChannelFailure) {
    let mut state = record
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    store_failure(&mut state, phase, failure);
}
/// Record a failure on the selected control's physical channel.
fn record_failure(control: &Control, phase: FailurePhase, failure: BodyChannelFailure) {
    record_failure_record(&control.record, phase, failure);
}
/// Transfer the oldest recorded failure once settlement allows observation.
fn take_failure(control: &Control) -> Option<(FailurePhase, BodyChannelFailure)> {
    let mut state = control
        .record
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if state.receiver.failure_in_flight || !settled(&state) {
        return None;
    }
    let index = state
        .failures
        .iter()
        .enumerate()
        .filter_map(|(index, entry)| entry.as_ref().map(|(order, _)| (index, *order)))
        .min_by_key(|(_, order)| *order)
        .map(|(index, _)| index)?;
    state.failures.get_mut(index)?.take().map(|(_, failure)| {
        (
            match index {
                0 => FailurePhase::Drain,
                1 => FailurePhase::Discard,
                _ => FailurePhase::Native,
            },
            failure,
        )
    })
}
// During receiver retirement keep an existing primary owned outside the gate;
// observers cannot overtake it until its cleanup is rejoined and restored.
/// Retains a native failure outside the state lock while receiver cleanup is appended.
struct ReceiverFailureGuard<'a> {
    /// Channel temporarily fenced against observing the withdrawn native failure.
    control: &'a Control,
    /// Original failure and sequence, restored after appending retirement failures.
    previous: Option<(u8, BodyChannelFailure)>,
}
impl<'a> ReceiverFailureGuard<'a> {
    /// Withdraw the native failure and prevent observation until it is restored.
    fn new(control: &'a Control) -> Self {
        let mut state = control
            .record
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        debug_assert!(!state.receiver.failure_in_flight);
        state.receiver.failure_in_flight = true;
        let previous = state.failures[2].take();
        drop(state);
        Self { control, previous }
    }
    /// Append a receiver-retirement defect while preserving the original primary failure.
    fn append(&mut self, defect: effect::Defect, cleanup: effect::CleanupFailures<QueueError>) {
        let (order, primary) = match self.previous.take() {
            Some((order, BodyChannelFailure::Queue(primary))) => (Some(order), Ok(primary)),
            Some((order, BodyChannelFailure::Memory(primary))) => (Some(order), Err(primary)),
            Some((
                order,
                BodyChannelFailure::MemoryWithCleanup {
                    primary,
                    cleanup: prior,
                },
            )) => {
                let mut accumulator = PreparedCleanupAccumulator::from_reserved(prior, cleanup);
                accumulator.append_cleanup(Exit::Die(defect));
                self.previous = Some((
                    order,
                    BodyChannelFailure::MemoryWithCleanup {
                        primary,
                        cleanup: accumulator.finish(),
                    },
                ));
                return;
            }
            None => (None, Ok(Exit::Success(()))),
        };
        let result = match primary {
            Ok(primary) => {
                let mut accumulator = PreparedCleanupAccumulator::from_reserved(primary, cleanup);
                accumulator.append_cleanup(Exit::Die(defect));
                BodyChannelFailure::Queue(accumulator.finish())
            }
            Err(primary) => {
                let mut accumulator =
                    PreparedCleanupAccumulator::from_reserved(Exit::Success(()), cleanup);
                accumulator.append_cleanup(Exit::Die(defect));
                BodyChannelFailure::MemoryWithCleanup {
                    primary,
                    cleanup: accumulator.finish(),
                }
            }
        };
        if let Some(order) = order {
            self.previous = Some((order, result));
        } else {
            let mut state = self
                .control
                .record
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let order = state.next_failure;
            state.next_failure += 1;
            drop(state);
            self.previous = Some((order, result));
        }
    }
}
impl Drop for ReceiverFailureGuard<'_> {
    /// Restore the ordered native failure and clear the withdrawal fence.
    fn drop(&mut self) {
        let mut state = self
            .control
            .record
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        debug_assert!(state.failures[2].is_none());
        state.failures[2] = self.previous.take();
        state.receiver.failure_in_flight = false;
    }
}
/// Test whether write, close, and receiver owners have all retired.
const fn settled(state: &State) -> bool {
    !state.open
        && state.shutdown.discard_done
        && !state.receiver.live
        && state.active == 0
        && !state.shutdown.executing
        && state.desired.is_none()
        && !state.receiver.failure_in_flight
}
/// Claim the next eligible queue shutdown stage while holding the state lock.
const fn claim_close_locked(state: &mut State) -> Option<QueueShutdown> {
    if state.shutdown.executing {
        return None;
    }
    let Some(mode) = state.desired else {
        return None;
    };
    match mode {
        QueueShutdown::Drain if state.active != 0 => return None,
        QueueShutdown::Drain | QueueShutdown::Discard => {}
    }
    state.desired = None;
    state.shutdown.executing = true;
    Some(mode)
}
/// Close new write admission and merge the requested queue shutdown stage.
fn request_close(control: &ControlOwner, mode: QueueShutdown) {
    let claimed = {
        let mut state = control
            .record
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.open = false;
        control.record.open.store(false, Ordering::Release);
        match mode {
            QueueShutdown::Drain
                if !state.shutdown.drain_done
                    && !state.shutdown.discard_done
                    && !matches!(state.desired, Some(QueueShutdown::Discard)) =>
            {
                state.desired = Some(QueueShutdown::Drain);
            }
            QueueShutdown::Discard if !state.shutdown.discard_done => {
                state.desired = Some(QueueShutdown::Discard);
            }
            QueueShutdown::Drain | QueueShutdown::Discard => {}
        }
        let claimed = claim_close_locked(&mut state);
        drop(state);
        claimed
    };
    if let Some(mode) = claimed {
        drive_close_claimed(control, mode);
    }
}
/// Resumes an unfinished queue shutdown if its worker unwinds.
struct CloseContinuation<'a> {
    /// Counted channel on which the interrupted shutdown must be retried.
    control: &'a ControlOwner,
    /// Queue shutdown mode claimed by this worker.
    mode: QueueShutdown,
    /// Whether this worker must restore its claimed step on drop.
    armed: bool,
}
impl Drop for CloseContinuation<'_> {
    /// Restore unfinished shutdown work and release the execution claim before retrying.
    fn drop(&mut self) {
        if self.armed {
            let (claimed, should_notify) = {
                let mut state = self
                    .control
                    .record
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                match self.mode {
                    QueueShutdown::Discard if !state.shutdown.discard_done => {
                        state.desired = Some(QueueShutdown::Discard);
                    }
                    QueueShutdown::Drain
                        if !state.shutdown.drain_done
                            && !state.shutdown.discard_done
                            && !matches!(state.desired, Some(QueueShutdown::Discard)) =>
                    {
                        state.desired = Some(QueueShutdown::Drain);
                    }
                    QueueShutdown::Drain | QueueShutdown::Discard => {}
                }
                state.shutdown.executing = false;
                let claimed = claim_close_locked(&mut state);
                let should_notify = claimed.is_none() && settled(&state);
                drop(state);
                (claimed, should_notify)
            };
            if let Some(mode) = claimed {
                drive_close_claimed(self.control, mode);
                return;
            }
            if should_notify {
                let _ = self.control.settlement.open_now();
            }
        }
    }
}
/// Drive an already claimed queue shutdown stage and any follow-up work
/// without holding the state lock during cleanup or settlement notification.
fn drive_close_claimed(control: &ControlOwner, mut mode: QueueShutdown) {
    loop {
        let mut continuation = CloseContinuation {
            control,
            mode,
            armed: true,
        };
        let queue = control
            .record
            .queue
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let result = queue.map_or_else(
            || Err(MemoryError::Busy),
            |queue| {
                let queue = QueueRestore {
                    record: &control.record,
                    queue: Some(queue),
                };
                let result = queue.queue.as_ref().map_or_else(
                    || Err(MemoryError::ConstructionUnbound),
                    |queue| queue.shutdown_now(mode),
                );
                drop(queue);
                result
            },
        );
        let (next_mode, is_settled) = {
            let mut state = control
                .record
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let phase = match mode {
                QueueShutdown::Drain => FailurePhase::Drain,
                QueueShutdown::Discard => FailurePhase::Discard,
            };
            match result {
                Ok(Exit::Success(())) => {}
                Ok(outcome) => store_failure(&mut state, phase, BodyChannelFailure::Queue(outcome)),
                Err(error) => store_failure(&mut state, phase, BodyChannelFailure::Memory(error)),
            }
            match mode {
                QueueShutdown::Drain => state.shutdown.drain_done = true,
                QueueShutdown::Discard => state.shutdown.discard_done = true,
            }
            if state.shutdown.discard_done
                || state.shutdown.drain_done && matches!(state.desired, Some(QueueShutdown::Drain))
            {
                state.desired = None;
            }
            state.shutdown.executing = false;
            let next_mode = claim_close_locked(&mut state);
            let is_settled = next_mode.is_none() && settled(&state);
            drop(state);
            (next_mode, is_settled)
        };
        continuation.armed = false;
        if let Some(next) = next_mode {
            mode = next;
            continue;
        }
        if is_settled {
            let _ = control.settlement.open_now();
        }
        return;
    }
}
