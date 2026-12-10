//! Startup-backed publication and subscriber ownership.
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionAllocator, RegionId, SharedSlot,
    SlotLease, SlotPool, prepared_notification,
};
use crate::{
    PreparedPayloadLink, PreparedPayloadPool, PreparedPayloadReservation, PreparedPayloadView,
    PubSubError, PubSubOptions, ReplayPolicy,
};
use std::sync::{Arc, Mutex};
/// Lease alias keeping a checked-out subscriber record alive for a subscription or operation.
type SubRef<T> = Arc<SlotLease<'static, Subscriber<T>>>;

/// Caller-selected physical capacities. Logical buffering remains in `PubSubOptions`.
#[derive(Clone, Copy, Debug)]
pub struct PreparedPubSubCapacity {
    /// Actual payload cells, including payloads retained by escaped views.
    pub payloads: usize,
    /// Simultaneously admitted publication operations.
    pub publishers: usize,
    /// Simultaneously retained subscriber records.
    pub subscribers: usize,
    /// Simultaneously admitted take listeners for each subscriber.
    pub takers_per_subscriber: usize,
}
/// Preparation failure keeps physical admission distinct from policy validation.
#[derive(Debug)]
pub enum PreparedPubSubError {
    /// Physical hub or subscriber storage admission failed.
    Memory(
        /// Regional admission or storage failure.
        MemoryError,
    ),
    /// The requested broadcast configuration violates its policy.
    Policy(
        /// Reason the selected broadcast policy is invalid.
        PubSubError,
    ),
}
impl From<MemoryError> for PreparedPubSubError {
    /// Represent backing storage failure in the memory variant.
    fn from(value: MemoryError) -> Self {
        Self::Memory(value)
    }
}
/// Fixed-capacity regional FIFO ring buffer backed by optional slots.
struct FixedRing<T> {
    /// Pre-populated optional slots indexed circularly without shifting elements.
    slots: FixedVector<'static, Option<T>>,
    /// Index of the oldest occupied slot when `len > 0`.
    head: usize,
    /// Number of currently occupied items in FIFO order.
    len: usize,
}
impl<T> FixedRing<T> {
    /// Provision fixed regional storage for circular FIFO buffering.
    fn prepare(allocator: RegionAllocator<'static>, capacity: usize) -> Result<Self, MemoryError> {
        let mut slots = FixedVector::prepare(allocator, capacity)?;
        for _ in 0..capacity {
            slots.push_reserved(None);
        }
        Ok(Self {
            slots,
            head: 0,
            len: 0,
        })
    }
    /// Return the number of buffered items.
    const fn len(&self) -> usize {
        self.len
    }
    /// Report whether no items are currently buffered.
    const fn is_empty(&self) -> bool {
        self.len == 0
    }
    /// Append one item after capacity admission has proven a vacant slot exists.
    fn push_reserved(&mut self, value: T) {
        let capacity = self.slots.capacity();
        debug_assert!(self.len < capacity);
        if capacity == 0 || self.len == capacity {
            return;
        }
        let tail = if self.head < capacity - self.len {
            self.head + self.len
        } else {
            self.head - (capacity - self.len)
        };
        if let Some(slot) = self.slots.as_mut_slice().get_mut(tail) {
            *slot = Some(value);
            self.len += 1;
        }
    }
    /// Remove and return the oldest buffered item in FIFO order.
    fn pop_front(&mut self) -> Option<T> {
        if self.len == 0 {
            return None;
        }
        let capacity = self.slots.capacity();
        let value = self.slots.as_mut_slice().get_mut(self.head)?.take();
        self.head += 1;
        if self.head == capacity {
            self.head = 0;
        }
        self.len -= 1;
        value
    }
    /// Borrow buffered items in FIFO order without removing them.
    fn iter(&self) -> impl Iterator<Item = &T> {
        let capacity = self.slots.capacity();
        let slice = self.slots.as_slice();
        let first_len = self.len.min(capacity.saturating_sub(self.head));
        let second_len = self.len - first_len;
        let first = slice
            .get(self.head..self.head + first_len)
            .unwrap_or_default();
        let second = slice.get(..second_len).unwrap_or_default();
        first.iter().chain(second).filter_map(Option::as_ref)
    }
}
impl<T> Drop for FixedRing<T> {
    /// Retire buffered items in FIFO order while preserving the first unwind.
    fn drop(&mut self) {
        if !std::mem::needs_drop::<T>() {
            self.head = 0;
            self.len = 0;
            self.slots.clear();
            return;
        }
        let mut failures = CleanupPanics::new();
        while let Some(value) = self.pop_front() {
            failures.capture(|| drop(value));
        }
        failures.finish();
    }
}
/// Physical subscriber record shared by its subscription and outstanding takes.
struct Subscriber<T: Send + Sync + 'static> {
    /// Bounded queue of payload views awaiting this subscriber.
    buffer: Mutex<FixedRing<PreparedPayloadView<T>>>,
    /// Event notifying waiting takes when messages or terminal state become available.
    changed: prepared_notification::Event,
}
/// Active subscriber registry entry.
struct Indexed<T: Send + Sync + 'static> {
    /// Identity used to distinguish a live subscription from a reused slot.
    id: u64,
    /// Lag count delivered on the next observation.
    dropped: usize,
    /// Current buffered item count synchronized under the hub state gate.
    buffered: usize,
    /// Lease retaining the subscriber record.
    subscriber: SubRef<T>,
}
/// Broadcast state shared under the hub mutex.
struct HubState<T: Send + Sync + 'static> {
    /// Whether shutdown has closed new publication and subscriptions.
    closed: bool,
    /// Next subscriber identity, or absence after the identity sequence is exhausted.
    next_id: Option<u64>,
    /// Registry of currently subscribed records.
    subscribers: FixedVector<'static, Indexed<T>>,
    /// Bounded replay history for newly admitted subscriptions.
    history: FixedRing<PreparedPayloadView<T>>,
    /// Latest retained payload when current-value tracking is enabled.
    current: Option<PreparedPayloadView<T>>,
}
/// Reserved scratch used to publish and retire views without allocating during commit.
struct PublishScratch<T: Send + Sync + 'static> {
    /// Preclaimed payload links available for fanout and replay.
    links: FixedVector<'static, PreparedPayloadLink<T>>,
    /// Subscriber references whose take listeners require notification.
    notifications: FixedVector<'static, SubRef<T>>,
    /// Retired payload views to drop after releasing the hub mutex.
    discarded: FixedVector<'static, PreparedPayloadView<T>>,
}
/// Independent scratch backing subscription close.
struct CloseScratch<T: Send + Sync + 'static> {
    /// Queued payload views retired by closing the subscriber.
    discarded: FixedRing<PreparedPayloadView<T>>,
}
/// Shared hub backing connecting admission pools to synchronized publication state.
struct Hub<T: Send + Sync + 'static> {
    /// Hub metadata guarded across commit, subscription, and shutdown.
    state: Mutex<HubState<T>>,
    /// Event for publishers waiting on subscriber capacity.
    space: prepared_notification::Event,
    /// Pool storing payloads retained by subscribers and readers.
    payloads: PreparedPayloadPool<T>,
    /// Physical records retained for reuse once all lease aliases have retired.
    subscribers: Mutex<FixedVector<'static, SubRef<T>>>,
    /// Pool supplying bounded scratch to concurrent publications.
    publishers: SlotPool<'static, PublishScratch<T>>,
    /// Pool supplying independent scratch to subscription close.
    closes: SlotPool<'static, CloseScratch<T>>,
    /// Publication-shaped scratch reserved for shutdown.
    shutdown: Mutex<Option<SlotLease<'static, PublishScratch<T>>>>,
    /// Logical buffer capacity, replay, and overflow policy.
    options: PubSubOptions,
    /// Cached preclaimed link count required for each admitted publication.
    links_per_publication: usize,
    /// Whether publication updates the retained current value.
    retain_current: bool,
    /// Diagnostic pool used to capture publication panics.
    panics: crate::PreparedPanicPool,
}
/// A bounded hub with physical payload, publisher and subscriber backing.
pub struct PreparedPubSub<T: Send + Sync + 'static> {
    /// Shared regional owner of the hub backing.
    hub: SharedSlot<'static, Hub<T>>,
}
/// Physical region demand; cleanup and diagnostic pools are separate dependencies.
#[derive(Clone, Copy, Debug)]
pub struct PreparedPubSubDemand {
    /// Region payload and pool metadata, excluding allocator headers and `T` pointees.
    pub region_bytes: Bytes,
    /// Actual preclaimed links per publication, including history/current.
    pub links_per_publication: usize,
    /// Notification records held independently for shutdown.
    pub shutdown_notifications: usize,
    /// Retired-view slots held independently for shutdown.
    pub shutdown_retired_views: usize,
    /// Startup System Arc controls; one per physical subscriber record.
    /// Private aliases are limited by admitted subscribers, take listeners,
    /// publishers and shutdown owners. Each alias clones an existing Arc; a
    /// record can be reused only after every alias retires and `Arc::get_mut`
    /// confirms the registry is the unique owner.
    pub startup_system_arc_controls: usize,
    /// Bytes in the controls' `SlotLease` payloads (count times its layout size).
    /// Arc headers, padding and System allocator rounding are additional; this
    /// is not an exact heap or RSS measurement.
    pub startup_system_arc_payload_bytes: Bytes,
}
/// Compute the array layout in bytes, reporting invalid sizes before reservation.
fn array<T>(n: usize) -> Result<Bytes, MemoryError> {
    Ok(Bytes::new(
        std::alloc::Layout::array::<T>(n)
            .map_err(|_| MemoryError::InvalidLayout)?
            .size(),
    ))
}
/// Check capacity arithmetic and report overflow as a memory error.
fn checked_add(a: usize, b: usize) -> Result<usize, MemoryError> {
    a.checked_add(b).ok_or(MemoryError::ArithmeticOverflow)
}
impl<T: Send + Sync + 'static> PreparedPubSub<T> {
    /// Report actual preallocated storage; cleanup and diagnostic authorities are separate.
    ///
    /// # Errors
    /// Returns invalid replay policy or actual checked backing-layout/arithmetic refusal.
    pub fn demand(
        options: PubSubOptions,
        capacity: PreparedPubSubCapacity,
        retain_current: bool,
    ) -> Result<PreparedPubSubDemand, PreparedPubSubError> {
        options.validate().map_err(PreparedPubSubError::Policy)?;
        let s = capacity.subscribers;
        let replay = match options.replay {
            ReplayPolicy::None => 0,
            ReplayPolicy::Last(n) => n.get(),
        };
        let links = checked_add(
            checked_add(s, usize::from(replay != 0))?,
            usize::from(retain_current),
        )?;
        let retired = checked_add(
            checked_add(
                s.checked_mul(options.capacity.get())
                    .ok_or(MemoryError::ArithmeticOverflow)?,
                replay,
            )?,
            usize::from(retain_current),
        )?;
        let publish_retired = checked_add(
            checked_add(s, usize::from(replay != 0))?,
            usize::from(retain_current),
        )?;
        let pub_scratch = array::<PreparedPayloadLink<T>>(links)?
            .checked_add(array::<SubRef<T>>(s)?)?
            .checked_add(array::<PreparedPayloadView<T>>(publish_retired)?)?;
        let shutdown_arrays =
            array::<SubRef<T>>(s)?.checked_add(array::<PreparedPayloadView<T>>(retired)?)?;
        let bytes = SlotPool::<Hub<T>>::storage_bytes(1)?
            .checked_add(PreparedPayloadPool::<T>::storage_bytes(capacity.payloads)?)?
            .checked_add(SlotPool::<Subscriber<T>>::storage_bytes(s)?)?
            .checked_add(array::<SubRef<T>>(s)?)?
            .checked_add(
                array::<Option<PreparedPayloadView<T>>>(options.capacity.get())?.checked_mul(s)?,
            )?
            .checked_add(
                prepared_notification::Event::storage_bytes(capacity.takers_per_subscriber)?
                    .checked_mul(s)?,
            )?
            .checked_add(prepared_notification::Event::storage_bytes(
                capacity.publishers,
            )?)?
            .checked_add(array::<Indexed<T>>(s)?)?
            .checked_add(array::<Option<PreparedPayloadView<T>>>(replay)?)?
            .checked_add(SlotPool::<PublishScratch<T>>::storage_bytes(
                capacity.publishers,
            )?)?
            .checked_add(SlotPool::<PublishScratch<T>>::storage_bytes(1)?)?
            .checked_add(pub_scratch.checked_mul(capacity.publishers)?)?
            .checked_add(shutdown_arrays)?
            .checked_add(SlotPool::<CloseScratch<T>>::storage_bytes(s)?)?
            .checked_add(
                array::<Option<PreparedPayloadView<T>>>(options.capacity.get())?.checked_mul(s)?,
            )?;
        Ok(PreparedPubSubDemand {
            region_bytes: bytes,
            links_per_publication: links,
            shutdown_notifications: s,
            shutdown_retired_views: retired,
            startup_system_arc_controls: s,
            startup_system_arc_payload_bytes: array::<SlotLease<'static, Subscriber<T>>>(s)?,
        })
    }
}
impl<T: Send + Sync + 'static> PreparedPubSub<T> {
    // The hub is not exposed until its fresh reserved current cell is filled.
    /// Prepare an unpublished hub with a retained initial value, returning the value on failure.
    #[allow(clippy::result_large_err)]
    pub(crate) fn prepare_current(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        options: PubSubOptions,
        capacity: PreparedPubSubCapacity,
        panics: &crate::PreparedPanicPool,
        initial: T,
    ) -> Result<Self, (PreparedPubSubError, T)> {
        let hub = match Self::prepare(memory, region, options, capacity, true, panics) {
            Ok(hub) => hub,
            Err(error) => return Err((error, initial)),
        };
        let writer = match hub.hub.payloads.reserve() {
            Ok(writer) => writer,
            Err(error) => return Err((PreparedPubSubError::Memory(error), initial)),
        };
        let view = match writer.publish(initial) {
            Ok(view) => view,
            Err((_writer, initial)) => {
                return Err((
                    PreparedPubSubError::Memory(MemoryError::ConstructionAlreadyBound),
                    initial,
                ));
            }
        };
        {
            let mut state = hub
                .hub
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            // This private constructor owns a fresh, unpublished hub.
            debug_assert!(state.current.is_none());
            state.current = Some(view);
        }
        Ok(hub)
    }
    /// Provision all hub storage before publication or subscriber callbacks.
    ///
    /// # Errors
    /// Returns invalid policy or actual layout, region, and allocation refusal while preparing the hub.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        options: PubSubOptions,
        capacity: PreparedPubSubCapacity,
        retain_current: bool,
        panics: &crate::PreparedPanicPool,
    ) -> Result<Self, PreparedPubSubError> {
        let demand = Self::demand(options, capacity, retain_current)?;
        let s = capacity.subscribers;
        let replay = match options.replay {
            ReplayPolicy::None => 0,
            ReplayPolicy::Last(n) => n.get(),
        };
        let publish_retired = demand.links_per_publication;
        let scratch = memory.slots(region, capacity.publishers, |_| {
            Ok(PublishScratch {
                links: FixedVector::prepare(
                    memory.allocator(region)?,
                    demand.links_per_publication,
                )?,
                notifications: FixedVector::prepare(memory.allocator(region)?, s)?,
                discarded: FixedVector::prepare(memory.allocator(region)?, publish_retired)?,
            })
        })?;
        let shutdown_pool = memory.slots(region, 1, |_| {
            Ok(PublishScratch {
                links: FixedVector::prepare(memory.allocator(region)?, 0)?,
                notifications: FixedVector::prepare(memory.allocator(region)?, s)?,
                discarded: FixedVector::prepare(
                    memory.allocator(region)?,
                    demand.shutdown_retired_views,
                )?,
            })
        })?;
        let shutdown = shutdown_pool.checkout()?;
        let payloads = PreparedPayloadPool::prepare(memory, region, capacity.payloads)?;
        let subscribers = memory.slots(region, s, |_| {
            Ok(Subscriber {
                buffer: Mutex::new(FixedRing::prepare(
                    memory.allocator(region)?,
                    options.capacity.get(),
                )?),
                changed: prepared_notification::Event::prepare(
                    memory,
                    region,
                    capacity.takers_per_subscriber,
                )?,
            })
        })?;
        let mut registry = FixedVector::prepare(memory.allocator(region)?, s)?;
        for _ in 0..s {
            registry.push_reserved(Arc::new(subscribers.checkout()?));
        }
        let subscribers = Mutex::new(registry);
        let closes = memory.slots(region, s, |_| {
            Ok(CloseScratch {
                discarded: FixedRing::prepare(memory.allocator(region)?, options.capacity.get())?,
            })
        })?;
        let state = HubState {
            closed: false,
            next_id: Some(0),
            subscribers: FixedVector::prepare(memory.allocator(region)?, s)?,
            history: FixedRing::prepare(memory.allocator(region)?, replay)?,
            current: None,
        };
        let hub = Hub {
            state: Mutex::new(state),
            space: prepared_notification::Event::prepare(memory, region, capacity.publishers)?,
            payloads,
            subscribers,
            publishers: scratch,
            closes,
            shutdown: Mutex::new(Some(shutdown)),
            options,
            links_per_publication: demand.links_per_publication,
            retain_current,
            panics: panics.try_clone()?,
        };
        let mut pending = Some(hub);
        let roots = memory.slots(region, 1, |_| pending.take().ok_or(MemoryError::NoSlot))?;
        Ok(Self {
            hub: roots.checkout()?.share(),
        })
    }
    /// Fallibly retain the same physical hub.
    ///
    /// # Errors
    /// Returns the actual memory refusal if existing regional ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            hub: self.hub.try_clone()?,
        })
    }
}

/// Unique unsubscribe authority. Take futures retain the physical subscriber
/// record but cannot delay this authority's removal from the hub.
pub struct PreparedSubscription<T: Send + Sync + 'static> {
    /// Hub retained for the subscription lifetime.
    hub: PreparedPubSub<T>,
    /// Lease holding the physical subscriber.
    subscriber: SubRef<T>,
    /// Identity used when removing this subscription from the registry.
    id: u64,
    /// Preclaimed scratch owner consumed by subscription close.
    close: Option<CloseOwner<T>>,
}
/// Capture cleanup panics while continuing to drain reserved owners.
struct CleanupPanics {
    /// First panic payload eligible to resume after cleanup.
    first: Option<Box<dyn std::any::Any + Send>>,
    /// Whether the first cleanup panic may become the primary unwind.
    propagate: bool,
}
impl CleanupPanics {
    /// Allow one cleanup panic to propagate when no unwind is already active.
    fn new() -> Self {
        Self {
            first: None,
            propagate: !std::thread::panicking(),
        }
    }
    /// Retire cleanup panics while preserving a separate primary panic.
    fn secondary() -> Self {
        Self {
            first: None,
            propagate: false,
        }
    }
    /// Run cleanup, retaining the first eligible panic and retiring any secondary payload.
    fn capture(&mut self, cleanup: impl FnOnce()) {
        if let Err(payload) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(cleanup)) {
            if self.propagate && self.first.is_none() {
                self.first = Some(payload);
            } else {
                crate::defect::retire_panic_payload(payload);
            }
        }
    }
    /// Resume the first captured panic once cleanup has completed.
    fn finish(self) {
        if let Some(payload) = self.first {
            std::panic::resume_unwind(payload);
        }
    }
}

/// Lease dedicated to dropping buffered views during subscription close.
struct CloseOwner<T: Send + Sync + 'static> {
    /// Reserved publication-independent close scratch.
    slot: SlotLease<'static, CloseScratch<T>>,
}
impl<T: Send + Sync + 'static> CloseOwner<T> {
    /// Drain discarded payloads before giving the close slot back to its pool.
    fn clear(&mut self) {
        let mut failures = CleanupPanics::new();
        while let Some(value) = self.slot.discarded.pop_front() {
            failures.capture(|| drop(value));
        }
        failures.finish();
    }
}
impl<T: Send + Sync + 'static> Drop for CloseOwner<T> {
    /// Clear any remaining retired views before dropping the close lease.
    fn drop(&mut self) {
        self.clear();
    }
}
impl<T: Send + Sync + 'static> PreparedPubSub<T> {
    /// Reserve a physical subscriber and its independent close authority before publication.
    ///
    /// # Errors
    /// Returns shutdown policy refusal or actual subscription, listener, close-control, and ownership capacity refusal.
    pub fn subscribe(&self) -> Result<PreparedSubscription<T>, PreparedPubSubError> {
        self.subscribe_inner(false)
            .map(|(_, subscription)| subscription)
    }
    /// Atomically retain the current value and register without replaying history.
    ///
    /// # Errors
    /// Returns shutdown policy refusal, missing current value, or actual subscription/control/ownership admission refusal.
    pub fn subscribe_current(
        &self,
    ) -> Result<(PreparedPayloadView<T>, PreparedSubscription<T>), PreparedPubSubError> {
        let (current, subscription) = self.subscribe_inner(true)?;
        current.map_or_else(
            || {
                Err(PreparedPubSubError::Memory(
                    MemoryError::ConstructionUnbound,
                ))
            },
            |value| Ok((value, subscription)),
        )
    }
    /// Retain the committed current value under the publication gate.
    ///
    /// # Errors
    /// Returns shutdown policy refusal if the hub is closed or has no current value, or actual retained-value ownership refusal.
    pub fn current(&self) -> Result<PreparedPayloadView<T>, PreparedPubSubError> {
        let state = self
            .hub
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return Err(PreparedPubSubError::Policy(PubSubError::Shutdown));
        }
        let value = state
            .current
            .as_ref()
            .ok_or(PreparedPubSubError::Policy(PubSubError::Shutdown))?;
        let retained = value.try_clone();
        drop(state);
        Ok(retained?)
    }
    /// Reserve a subscriber with independent close storage and optionally capture the current value.
    fn subscribe_inner(
        &self,
        current_only: bool,
    ) -> Result<(Option<PreparedPayloadView<T>>, PreparedSubscription<T>), PreparedPubSubError>
    {
        let hub = self.try_clone()?;
        let selected = {
            let mut registry = self
                .hub
                .subscribers
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let mut selected = None;
            for cell in registry.as_mut_slice() {
                if Arc::get_mut(cell).is_some() {
                    selected = Some(Arc::clone(cell));
                    break;
                }
            }
            drop(registry);
            selected
        };
        let subscriber = selected.ok_or(PreparedPubSubError::Memory(MemoryError::NoSlot))?;
        let index_owner = Arc::clone(&subscriber);
        let mut close = CloseOwner {
            slot: self.hub.closes.checkout()?,
        };
        let mut state = self
            .hub
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return Err(PreparedPubSubError::Policy(PubSubError::Shutdown));
        }
        let current = if current_only {
            Some(
                state
                    .current
                    .as_ref()
                    .ok_or(PreparedPubSubError::Policy(PubSubError::Shutdown))?
                    .try_clone()?,
            )
        } else {
            None
        };
        let id = state.next_id.ok_or(PreparedPubSubError::Policy(
            PubSubError::SubscriptionIdExhausted,
        ))?;
        // History views are copied into pre-reserved close scratch first. A failed
        // retain cannot change the subscriber/index or destroy history under the gate.
        let scratch = &mut close.slot;
        let buffered = if current_only || state.history.is_empty() {
            0
        } else {
            for value in state.history.iter() {
                scratch.discarded.push_reserved(value.try_clone()?);
            }
            let count = scratch.discarded.len();
            let mut buffer = subscriber
                .buffer
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            debug_assert!(buffer.is_empty());
            std::mem::swap(&mut *buffer, &mut scratch.discarded);
            drop(buffer);
            count
        };
        state.next_id = id.checked_add(1);
        state.subscribers.push_reserved(Indexed {
            id,
            dropped: 0,
            buffered,
            subscriber: index_owner,
        });
        drop(state);
        Ok((
            current,
            PreparedSubscription {
                hub,
                subscriber,
                id,
                close: Some(close),
            },
        ))
    }
}
impl<T: Send + Sync + 'static> PreparedSubscription<T> {
    /// Unregister immediately; retained takes subsequently observe End.
    pub fn close_now(&mut self) -> bool {
        let Some(mut close) = self.close.take() else {
            return false;
        };
        let mut state = self
            .hub
            .hub
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(index) = state.subscribers.as_slice().iter().position(|entry| {
            entry.id == self.id && Arc::ptr_eq(&entry.subscriber, &self.subscriber)
        }) else {
            return false;
        };
        let Some(removed) = state.subscribers.remove_at(index) else {
            return false;
        };
        let scratch = &mut close.slot;
        {
            let mut buffer = self
                .subscriber
                .buffer
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            debug_assert!(scratch.discarded.is_empty());
            std::mem::swap(&mut *buffer, &mut scratch.discarded);
        }
        drop(state);
        let mut failures = CleanupPanics::new();
        failures.capture(|| self.subscriber.changed.notify_all());
        failures.capture(|| self.hub.hub.space.notify_all());
        failures.capture(|| drop(removed));
        failures.capture(|| drop(close));
        failures.finish();
        true
    }
}
impl<T: Send + Sync + 'static> Drop for PreparedSubscription<T> {
    /// Close and unregister the subscription when its unique owner drops.
    fn drop(&mut self) {
        let _ = self.close_now();
    }
}

/// One bounded subscription observation. Item views retain physical backing.
pub enum PreparedSubscriptionEvent<T: Send + Sync + 'static> {
    /// Next payload view, retaining its physical backing.
    Item(
        /// Payload view that can outlive the take operation.
        PreparedPayloadView<T>,
    ),
    /// Count of messages skipped because this subscriber lagged.
    Lagged(
        /// Nonzero number of missed publications.
        std::num::NonZeroUsize,
    ),
    /// The subscription has ended and no further messages remain.
    End,
}
/// Prepared source of cancellation for a pending take or publication.
enum Cancellation {
    /// Use the running effect's prepared cancellation control.
    Native(
        /// Controller owned by the prepared interpreter.
        crate::internal::runtime::prepared_graph::PreparedCancellationControl,
    ),
    /// Use a standalone token and its reserved wait registration.
    Standalone {
        /// Preclaimed future registering cancellation wakeups.
        wait: crate::PreparedCancellationSignalWait,
        /// Token queried synchronously for a cancellation request.
        token: crate::PreparedCancellation,
    },
}
impl Cancellation {
    /// Read whether the selected token has requested cancellation.
    fn requested(&self) -> bool {
        match self {
            Self::Native(control) => control.is_requested(),
            Self::Standalone { token, .. } => token.is_requested(),
        }
    }
    /// Register the current task with the selected cancellation source.
    fn register(&mut self, cx: &mut std::task::Context<'_>) {
        match self {
            Self::Native(control) => {
                let _ = control.poll_cancelled(cx);
            }
            Self::Standalone { wait, .. } => {
                let _ = std::future::Future::poll(std::pin::Pin::new(wait), cx);
            }
        }
    }
}
/// An admitted subscription take, retaining the actual subscriber slot.
pub struct PreparedSubscriptionTake<T: Send + Sync + 'static> {
    /// Reserved listener registering the take's interest in subscriber changes.
    listener: prepared_notification::Registration,
    /// Lease retaining the physical record even if the subscription closes.
    subscriber: SubRef<T>,
    /// Hub retained for state checks and publisher notification.
    hub: PreparedPubSub<T>,
    /// Subscription identity checked against the active registry.
    id: u64,
    /// Cancellation source for interruption of the pending take.
    cancellation: Cancellation,
}
impl<T: Send + Sync + 'static> Unpin for PreparedSubscriptionTake<T> {}
impl<T: Send + Sync + 'static> PreparedSubscription<T> {
    /// Admit one bounded listener before waiting with a prepared cancellation token.
    ///
    /// # Errors
    /// Returns actual notification-listener, cancellation-wait, or ownership admission refusal before starting the take.
    pub fn take(
        &self,
        token: &crate::PreparedCancellation,
    ) -> Result<PreparedSubscriptionTake<T>, MemoryError> {
        let listener = self.subscriber.changed.listen()?;
        let subscriber = Arc::clone(&self.subscriber);
        let hub = self.hub.try_clone()?;
        let wait = token.cancelled()?;
        let token = token.try_clone()?;
        Ok(PreparedSubscriptionTake {
            listener,
            subscriber,
            hub,
            id: self.id,
            cancellation: Cancellation::Standalone { wait, token },
        })
    }
    /// Admit a listener while retaining the existing prepared future context.
    #[allow(clippy::result_large_err)]
    ///
    /// # Errors
    /// Returns actual listener, cancellation, or ownership admission refusal together with the original caller context.
    pub fn take_with_context<E: Send + 'static>(
        &self,
        context: crate::internal::runtime::prepared_graph::FutureContext<E>,
    ) -> Result<
        PreparedSubscriptionTake<T>,
        (
            MemoryError,
            crate::internal::runtime::prepared_graph::FutureContext<E>,
        ),
    > {
        let result = (|| {
            Ok::<_, MemoryError>((
                self.subscriber.changed.listen()?,
                Arc::clone(&self.subscriber),
                self.hub.try_clone()?,
            ))
        })();
        match result {
            Ok((listener, subscriber, hub)) => Ok(PreparedSubscriptionTake {
                listener,
                subscriber,
                hub,
                id: self.id,
                cancellation: Cancellation::Native(context.into_cancellation_control()),
            }),
            Err(error) => Err((error, context)),
        }
    }
}
impl<T: Send + Sync + 'static> std::future::Future for PreparedSubscriptionTake<T> {
    /// Exit containing the next item, lag report, subscription end, or interruption.
    type Output = crate::Exit<PreparedSubscriptionEvent<T>, PubSubError>;
    /// Register interest and try to consume a buffered item or terminal observation.
    fn poll(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        let this = &mut *self;
        this.listener.reset();
        let _ = this.listener.poll(cx);
        this.cancellation.register(cx);
        let mut state = this
            .hub
            .hub
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if this.cancellation.requested() {
            return std::task::Poll::Ready(crate::Exit::Interrupted);
        }
        let closed = state.closed;
        let found =
            state.subscribers.as_mut_slice().iter_mut().find(|entry| {
                entry.id == this.id && Arc::ptr_eq(&entry.subscriber, &this.subscriber)
            });
        let backpressure = matches!(
            this.hub.hub.options.overflow,
            crate::PubSubOverflow::Backpressure
        );
        let limit = this.hub.hub.options.capacity.get();
        let (outcome, notify_space) = match found {
            None => (Some(PreparedSubscriptionEvent::End), false),
            Some(entry) => {
                if let Some(lag) = std::num::NonZeroUsize::new(std::mem::take(&mut entry.dropped)) {
                    (Some(PreparedSubscriptionEvent::Lagged(lag)), false)
                } else {
                    let (value, was_full) = {
                        let mut buffer = entry
                            .subscriber
                            .buffer
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        let was_full = buffer.len() == limit;
                        let value = buffer.pop_front();
                        if value.is_some() {
                            entry.buffered = buffer.len();
                        }
                        drop(buffer);
                        (value, was_full)
                    };
                    value.map_or_else(
                        || {
                            if closed {
                                (Some(PreparedSubscriptionEvent::End), false)
                            } else {
                                (None, false)
                            }
                        },
                        |value| {
                            (
                                Some(PreparedSubscriptionEvent::Item(value)),
                                backpressure && was_full,
                            )
                        },
                    )
                }
            }
        };
        drop(state);
        if notify_space {
            this.hub.hub.space.notify_all();
        }
        outcome.map_or(std::task::Poll::Pending, |value| {
            std::task::Poll::Ready(crate::Exit::Success(value))
        })
    }
}

/// Lease that cleans and returns preclaimed publication scratch.
struct PublishOwner<T: Send + Sync + 'static> {
    /// Reserved scratch containing fanout links, notifications, and retired views.
    slot: SlotLease<'static, PublishScratch<T>>,
}
impl<T: Send + Sync + 'static> PublishOwner<T> {
    /// Borrow the active publication scratch mutably.
    fn get(&mut self) -> &mut PublishScratch<T> {
        &mut self.slot
    }
    /// Deliver queued notifications and retire discarded views, collecting cleanup panics.
    fn notify_and_retire_into(&mut self, failures: &mut CleanupPanics) {
        self.slot.notifications.as_mut_slice().reverse();
        while let Some(owner) = self.slot.notifications.pop() {
            failures.capture(|| owner.changed.notify_all());
            failures.capture(|| drop(owner));
        }
        self.slot.discarded.as_mut_slice().reverse();
        while let Some(value) = self.slot.discarded.pop() {
            failures.capture(|| drop(value));
        }
    }
    /// Drain remaining scratch entries before releasing the slot.
    fn clear(&mut self) {
        let mut failures = CleanupPanics::new();
        let slot = &mut self.slot;
        slot.notifications.as_mut_slice().reverse();
        slot.discarded.as_mut_slice().reverse();
        while let Some(owner) = slot.notifications.pop() {
            failures.capture(|| drop(owner));
        }
        while let Some(value) = slot.discarded.pop() {
            failures.capture(|| drop(value));
        }
        while let Some(link) = slot.links.pop() {
            failures.capture(|| drop(link));
        }
        failures.finish();
    }
}
impl<T: Send + Sync + 'static> Drop for PublishOwner<T> {
    /// Clear scratch before returning the leased publication slot.
    fn drop(&mut self) {
        self.clear();
    }
}
/// Preclaimed physical publication cell and fanout links.
pub struct PreparedPublication<T: Send + Sync + 'static> {
    /// Reserved registration for waiting on publisher capacity.
    listener: prepared_notification::Registration,
    /// Scratch with the preclaimed publication links and retirement space.
    scratch: PublishOwner<T>,
    /// Uninitialized payload cell consumed when the candidate is available.
    writer: Option<PreparedPayloadReservation<T>>,
    /// Hub retained from admission through commit and cleanup.
    hub: PreparedPubSub<T>,
    /// Reserved diagnostic backing when the publication path captures a panic.
    diagnostic: Option<crate::PreparedPanicReservation>,
}
impl<T: Send + Sync + 'static> PreparedPubSub<T> {
    /// Reserve every physical publication owner before the candidate factory.
    ///
    /// # Errors
    /// Returns actual publication listener, payload, scratch, or ownership admission refusal before invoking a producer.
    pub fn admit_publication(&self) -> Result<PreparedPublication<T>, MemoryError> {
        self.admit_publication_mode(true)
    }
    /// Preclaim publication resources, optionally reserving panic diagnostic storage.
    pub(crate) fn admit_publication_mode(
        &self,
        diagnostic_required: bool,
    ) -> Result<PreparedPublication<T>, MemoryError> {
        let listener = self.hub.space.listen()?;
        let writer = self.hub.payloads.reserve()?;
        let mut scratch = PublishOwner {
            slot: self.hub.publishers.checkout()?,
        };
        for _ in 0..self.hub.links_per_publication {
            scratch.get().links.push_reserved(writer.try_link()?);
        }
        let diagnostic = if diagnostic_required {
            Some(self.hub.panics.try_reserve()?)
        } else {
            None
        };
        let hub = self.try_clone()?;
        Ok(PreparedPublication {
            listener,
            scratch,
            writer: Some(writer),
            hub,
            diagnostic,
        })
    }
}
/// Result of attempting one publication while holding hub state.
enum Attempt {
    /// Backpressure requires waiting for subscriber space before retrying.
    Wait,
    /// Publication committed to the selected recipients.
    Complete(
        /// Counts of delivered and dropped items.
        crate::PublishReport,
    ),
    /// The publication guard declined the candidate.
    Skipped,
    /// Cancellation prevented commit.
    Interrupted,
    /// The publication failed before commit.
    Failed(
        /// Policy or storage error preventing publication.
        PubSubError,
    ),
}
impl<T: Send + Sync + 'static> PreparedPublication<T> {
    // The caller supplies a non-backpressured hub and an infallible metadata
    // commit. All publication checks and links precede it; wakes follow it.
    /// Commit metadata only after publication preflight succeeds, then wake observers.
    pub(crate) fn publish_committed(
        mut self,
        candidate: T,
        commit: impl FnOnce(&T),
    ) -> Result<crate::PublishReport, PubSubError> {
        let mut failures = CleanupPanics::new();
        let Some(writer) = self.writer.take() else {
            failures.capture(|| drop(commit));
            failures.capture(|| drop(candidate));
            failures.capture(|| drop(self));
            failures.finish();
            return Err(PubSubError::Memory(MemoryError::ConstructionUnbound));
        };
        let value = match writer.publish(candidate) {
            Ok(value) => value,
            Err((writer, candidate)) => {
                failures.capture(|| drop(candidate));
                failures.capture(|| drop(writer));
                failures.capture(|| drop(commit));
                failures.capture(|| drop(self));
                failures.finish();
                return Err(PubSubError::Memory(MemoryError::UnsupportedRunContract));
            }
        };
        let commit = std::cell::Cell::new(Some(commit));
        let mut result = None;
        failures.capture(|| {
            let guard = |candidate: &T| {
                let Some(commit) = commit.take() else {
                    return false;
                };
                commit(candidate);
                true
            };
            result = Some(match self.attempt(&value, Some(&guard), None) {
                Attempt::Complete(report) => {
                    self.notify_and_retire();
                    Ok(report)
                }
                Attempt::Failed(error) => Err(error),
                Attempt::Wait | Attempt::Skipped | Attempt::Interrupted => {
                    Err(PubSubError::Memory(MemoryError::UnsupportedRunContract))
                }
            });
        });
        failures.capture(|| drop(commit.into_inner()));
        failures.capture(|| drop(value));
        failures.capture(|| drop(self));
        failures.finish();
        result.unwrap_or(Err(PubSubError::Memory(
            MemoryError::UnsupportedRunContract,
        )))
    }

    /// Attempt one publication using the admitted candidate view and caller checks.
    fn attempt(
        &mut self,
        value: &PreparedPayloadView<T>,
        guard: Option<&dyn Fn(&T) -> bool>,
        cancel: Option<&Cancellation>,
    ) -> Attempt {
        let mut state = self
            .hub
            .hub
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        attempt_locked(
            &mut state,
            self.hub.hub.options,
            self.hub.hub.retain_current,
            &mut self.scratch,
            value,
            guard,
            cancel,
        )
    }
    /// Wake affected subscribers and drop retired payloads after the state lock is released.
    fn notify_and_retire(&mut self) {
        let mut failures = CleanupPanics::new();
        self.scratch.notify_and_retire_into(&mut failures);
        failures.finish();
    }
}

/// Check delivery, replay, and retirement capacity before changing hub state.
fn publication_capacity_locked<T: Send + Sync + 'static>(
    state: &HubState<T>,
    options: PubSubOptions,
    retain_current: bool,
    scratch: &mut PublishOwner<T>,
) -> Result<(usize, bool, usize), Attempt> {
    let limit = options.capacity.get();
    let backpressure = matches!(options.overflow, crate::PubSubOverflow::Backpressure);
    let mut full = 0usize;
    for entry in state.subscribers.as_slice() {
        if entry.buffered == limit {
            if backpressure {
                return Err(Attempt::Wait);
            }
            if entry.dropped == usize::MAX {
                return Err(Attempt::Failed(PubSubError::LagCountOverflow));
            }
            full += 1;
        }
    }
    let replay = matches!(options.replay, ReplayPolicy::Last(_));
    let recipients = if matches!(options.overflow, crate::PubSubOverflow::DropNewest) {
        state.subscribers.len() - full
    } else {
        state.subscribers.len()
    };
    let required = recipients
        .checked_add(usize::from(replay))
        .and_then(|count| count.checked_add(usize::from(retain_current)));
    let Some(required) = required else {
        return Err(Attempt::Failed(PubSubError::Memory(
            MemoryError::ArithmeticOverflow,
        )));
    };
    let displaced = if matches!(options.overflow, crate::PubSubOverflow::DropOldest) {
        full
    } else {
        0
    };
    let displaced = displaced
        .checked_add(usize::from(replay))
        .and_then(|count| count.checked_add(usize::from(retain_current)));
    let PublishScratch {
        notifications,
        discarded,
        ..
    } = scratch.get();
    if notifications
        .len()
        .checked_add(state.subscribers.len())
        .is_none_or(|count| count > notifications.capacity())
        || displaced
            .and_then(|count| discarded.len().checked_add(count))
            .is_none_or(|count| count > discarded.capacity())
    {
        return Err(Attempt::Failed(PubSubError::Memory(
            MemoryError::UnsupportedRunContract,
        )));
    }
    Ok((full, replay, required))
}

/// Check cancellation and capacity, then commit publication under the hub lock.
fn attempt_locked<T: Send + Sync + 'static>(
    state: &mut HubState<T>,
    options: PubSubOptions,
    retain_current: bool,
    scratch: &mut PublishOwner<T>,
    value: &PreparedPayloadView<T>,
    guard: Option<&dyn Fn(&T) -> bool>,
    cancel: Option<&Cancellation>,
) -> Attempt {
    if cancel.is_some_and(Cancellation::requested) {
        return Attempt::Interrupted;
    }
    if state.closed {
        return Attempt::Failed(PubSubError::Shutdown);
    }
    let (full, replay, required) =
        match publication_capacity_locked(state, options, retain_current, scratch) {
            Ok(capacity) => capacity,
            Err(attempt) => return attempt,
        };
    let limit = options.capacity.get();
    let PublishScratch {
        links,
        notifications,
        discarded,
    } = scratch.get();
    // Validate count, publication and exact generation before the trusted guard.
    // The exclusive link borrow keeps that proof valid throughout delivery.
    let mut views = match value.validate_links(links, required) {
        Ok(views) => views,
        Err(error) => return Attempt::Failed(PubSubError::Memory(error)),
    };
    let replay_view = if replay {
        let Some(view) = views.next() else {
            return Attempt::Failed(PubSubError::Memory(MemoryError::UnsupportedRunContract));
        };
        Some(view)
    } else {
        None
    };
    let current_view = if retain_current {
        let Some(view) = views.next() else {
            return Attempt::Failed(PubSubError::Memory(MemoryError::UnsupportedRunContract));
        };
        Some(view)
    } else {
        None
    };
    // A skipped preflight can drop these aliases under the gate: value retains
    // the same published cell, so none can release its last payload owner.
    if guard.is_some_and(|guard| !guard(value)) {
        return Attempt::Skipped;
    }
    // Takes, subscription changes, close and every other publication hold this
    // same hub gate before touching a buffer. Its preflight length stays valid.
    let mut delivered = 0;
    for entry in state.subscribers.as_mut_slice() {
        notifications.push_reserved(Arc::clone(&entry.subscriber));
        if entry.buffered == limit {
            entry.dropped += 1;
            if matches!(options.overflow, crate::PubSubOverflow::DropNewest) {
                continue;
            }
        }
        let pushed = {
            let mut buffer = entry
                .subscriber
                .buffer
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if buffer.len() == limit
                && let Some(old) = buffer.pop_front()
            {
                discarded.push_reserved(old);
            }
            if let Some(view) = views.next() {
                buffer.push_reserved(view);
                entry.buffered = buffer.len();
                true
            } else {
                false
            }
        };
        if pushed {
            delivered += 1;
        }
    }
    if let (ReplayPolicy::Last(limit), Some(view)) = (options.replay, replay_view) {
        if state.history.len() == limit.get()
            && let Some(old) = state.history.pop_front()
        {
            discarded.push_reserved(old);
        }
        state.history.push_reserved(view);
    }
    if let Some(view) = current_view
        && let Some(old) = state.current.replace(view)
    {
        discarded.push_reserved(old);
    }
    Attempt::Complete(crate::PublishReport {
        delivered,
        dropped: full,
    })
}

/// A candidate can fail in its policy channel or propagate an existing defect.
pub enum PreparedCandidateFailure {
    /// Broadcast policy or shutdown rejected the operation.
    Policy(
        /// Broadcast error returned through the expected error channel.
        PubSubError,
    ),
    /// Operation construction failed outside the expected policy channel.
    Defect(
        /// Defect propagated through the effect's defect channel.
        crate::Defect,
    ),
}

/// A single admitted publication. Its factory runs on first poll.
pub struct PreparedPublish<
    T: Send + Sync + 'static,
    F: Send + 'static,
    G: Fn(&T) -> bool + Send + 'static = fn(&T) -> bool,
> {
    /// Admitted publication held until the operation ends.
    publication: Option<PreparedPublication<T>>,
    /// Candidate factory taken on the first poll.
    factory: Option<F>,
    /// Adapter that invokes the factory and classifies candidate construction failures.
    apply: fn(F) -> Result<T, PreparedCandidateFailure>,
    /// Initialized candidate retained while backpressure prevents publication.
    value: Option<PreparedPayloadView<T>>,
    /// Prepared cancellation source for the operation.
    cancellation: Cancellation,
    /// Guard checked before committing the candidate.
    guard: Option<G>,
}
impl<T: Send + Sync + 'static, F: Send + 'static, G: Fn(&T) -> bool + Send + 'static> Unpin
    for PreparedPublish<T, F, G>
{
}
impl<T: Send + Sync + 'static> PreparedPublication<T> {
    /// Attach a standalone cancellation owner before the candidate factory starts.
    #[allow(clippy::result_large_err)]
    ///
    /// # Errors
    /// Returns actual cancellation-wait or ownership admission refusal with this publication and its uninvoked factory.
    pub fn run<F: FnOnce() -> Result<T, PubSubError> + Send + 'static>(
        self,
        token: &crate::PreparedCancellation,
        factory: F,
    ) -> Result<PreparedPublish<T, F>, (MemoryError, Self, F)> {
        let result = (|| Ok::<_, MemoryError>((token.cancelled()?, token.try_clone()?)))();
        match result {
            Ok((wait, token)) => Ok(PreparedPublish {
                publication: Some(self),
                factory: Some(factory),
                apply: |factory: F| factory().map_err(PreparedCandidateFailure::Policy),
                value: None,
                cancellation: Cancellation::Standalone { wait, token },
                guard: None,
            }),
            Err(error) => Err((error, self, factory)),
        }
    }
    /// Attach the already admitted native cancellation context.
    pub fn run_with_context<
        E: Send + 'static,
        F: FnOnce() -> Result<T, PubSubError> + Send + 'static,
    >(
        self,
        context: crate::internal::runtime::prepared_graph::FutureContext<E>,
        factory: F,
    ) -> PreparedPublish<T, F> {
        PreparedPublish {
            publication: Some(self),
            factory: Some(factory),
            apply: |factory: F| factory().map_err(PreparedCandidateFailure::Policy),
            value: None,
            cancellation: Cancellation::Native(context.into_cancellation_control()),
            guard: None,
        }
    }
    /// Attach a context to a candidate that can return an existing defect.
    pub fn run_candidate_with_context<
        E: Send + 'static,
        F: FnOnce() -> Result<T, PreparedCandidateFailure> + Send + 'static,
    >(
        self,
        context: crate::internal::runtime::prepared_graph::FutureContext<E>,
        factory: F,
    ) -> PreparedPublish<T, F> {
        PreparedPublish {
            publication: Some(self),
            factory: Some(factory),
            apply: |factory| factory(),
            value: None,
            cancellation: Cancellation::Native(context.into_cancellation_control()),
            guard: None,
        }
    }
    // The caller is responsible for the existing trusted metadata-only guard contract.
    /// Bind the guarded publication to the prepared run's cancellation control.
    pub(crate) fn run_guarded_with_context<
        E: Send + 'static,
        F: FnOnce() -> Result<T, PubSubError> + Send + 'static,
        G: Fn(&T) -> bool + Send + 'static,
    >(
        self,
        context: crate::internal::runtime::prepared_graph::FutureContext<E>,
        factory: F,
        guard: G,
    ) -> PreparedPublish<T, F, G> {
        PreparedPublish {
            publication: Some(self),
            factory: Some(factory),
            apply: |factory: F| factory().map_err(PreparedCandidateFailure::Policy),
            value: None,
            cancellation: Cancellation::Native(context.into_cancellation_control()),
            guard: Some(guard),
        }
    }
}
impl<T: Send + Sync + 'static, F: Send + 'static, G: Fn(&T) -> bool + Send + 'static>
    PreparedPublish<T, F, G>
{
    /// Build the candidate once and attempt to commit, waiting if subscribers are full.
    fn step(
        &mut self,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<crate::Exit<crate::PublishReport, PreparedPubSubError>> {
        if self.cancellation.requested() {
            self.retire();
            return std::task::Poll::Ready(crate::Exit::Interrupted);
        }
        if let Some(factory) = self.factory.take() {
            let writer = self
                .publication
                .as_mut()
                .and_then(|publication| publication.writer.take());
            let Some(writer) = writer else {
                self.retire();
                return std::task::Poll::Ready(crate::Exit::Die(
                    MemoryError::ConstructionUnbound.into(),
                ));
            };
            let value = match (self.apply)(factory) {
                Ok(value) => value,
                Err(PreparedCandidateFailure::Policy(error)) => {
                    self.retire();
                    return std::task::Poll::Ready(crate::Exit::Fail(PreparedPubSubError::Policy(
                        error,
                    )));
                }
                Err(PreparedCandidateFailure::Defect(defect)) => {
                    self.retire();
                    return std::task::Poll::Ready(crate::Exit::Die(defect));
                }
            };
            self.value = Some(match writer.publish(value) {
                Ok(view) => view,
                Err((writer, value)) => {
                    drop(value);
                    drop(writer);
                    self.retire();
                    return std::task::Poll::Ready(crate::Exit::Fail(PreparedPubSubError::Memory(
                        MemoryError::UnsupportedRunContract,
                    )));
                }
            });
        }
        let (Some(publication), Some(value)) = (self.publication.as_mut(), self.value.as_ref())
        else {
            self.retire();
            return std::task::Poll::Ready(crate::Exit::Die(
                MemoryError::ConstructionUnbound.into(),
            ));
        };
        publication.listener.reset();
        let _ = publication.listener.poll(cx);
        self.cancellation.register(cx);
        if self.cancellation.requested() {
            self.retire();
            return std::task::Poll::Ready(crate::Exit::Interrupted);
        }
        let attempt = publication.attempt(
            value,
            self.guard
                .as_ref()
                .map(|guard| guard as &dyn Fn(&T) -> bool),
            Some(&self.cancellation),
        );
        let outcome = match attempt {
            Attempt::Wait => return std::task::Poll::Pending,
            Attempt::Complete(report) => {
                publication.notify_and_retire();
                crate::Exit::Success(report)
            }
            Attempt::Skipped => crate::Exit::Success(crate::PublishReport {
                delivered: 0,
                dropped: 0,
            }),
            Attempt::Interrupted => crate::Exit::Interrupted,
            Attempt::Failed(error) => crate::Exit::Fail(PreparedPubSubError::Policy(error)),
        };
        self.retire();
        std::task::Poll::Ready(outcome)
    }
    /// Drop the candidate and publication owners while collecting cleanup panics.
    fn retire_with(&mut self, failures: &mut CleanupPanics) {
        let value = self.value.take();
        failures.capture(|| drop(value));
        let publication = self.publication.take();
        failures.capture(|| drop(publication));
    }
    /// Release candidate and scratch ownership, resuming the first eligible cleanup panic.
    fn retire(&mut self) {
        let mut failures = CleanupPanics::new();
        self.retire_with(&mut failures);
        failures.finish();
    }
}
impl<T: Send + Sync + 'static, F: Send + 'static, G: Fn(&T) -> bool + Send + 'static>
    std::future::Future for PreparedPublish<T, F, G>
{
    /// Complete publication exit with delivery counts or an expected error.
    type Output = crate::Exit<crate::PublishReport, PreparedPubSubError>;
    /// Run one publication step and use the reserved diagnostic for a caught panic.
    fn poll(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        let this = &mut *self;
        let diagnostic = this
            .publication
            .as_mut()
            .and_then(|publication| publication.diagnostic.take());
        let Some(diagnostic) = diagnostic else {
            this.retire();
            return std::task::Poll::Ready(crate::Exit::Die(
                MemoryError::ConstructionUnbound.into(),
            ));
        };
        match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| this.step(cx))) {
            Ok(std::task::Poll::Pending) => {
                let Some(publication) = this.publication.as_mut() else {
                    this.retire();
                    return std::task::Poll::Ready(crate::Exit::Die(
                        MemoryError::ConstructionUnbound.into(),
                    ));
                };
                publication.diagnostic = Some(diagnostic);
                std::task::Poll::Pending
            }
            Ok(std::task::Poll::Ready(outcome)) => std::task::Poll::Ready(outcome),
            Err(payload) => {
                // Freeze the primary step failure before any candidate destructor.
                let defect = diagnostic.capture(payload);
                let mut cleanup = CleanupPanics::secondary();
                this.retire_with(&mut cleanup);
                std::task::Poll::Ready(crate::Exit::Die(defect))
            }
        }
    }
}
impl<T: Send + Sync + 'static> PreparedPubSub<T> {
    /// First shutdown policy wins. Shutdown has independent preheld scratch.
    ///
    /// # Errors
    /// Returns `ConstructionUnbound` before mutating the hub if its preheld shutdown scratch is missing while open.
    /// Concurrent or repeated shutdown observes the closed hub and returns `Ok(false)`.
    pub fn shutdown_now(&self, mode: crate::PubSubShutdown) -> Result<bool, MemoryError> {
        // Declare scratch before the gate so unwinding releases the gate
        // before scratch retirement can run user destructors.
        let mut scratch: PublishOwner<T>;
        let mut state = self
            .hub
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return Ok(false);
        }
        let reserved = self
            .hub
            .shutdown
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let Some(slot) = reserved else {
            return Err(MemoryError::ConstructionUnbound);
        };
        scratch = PublishOwner { slot };
        for entry in state.subscribers.as_slice() {
            scratch
                .get()
                .notifications
                .push_reserved(Arc::clone(&entry.subscriber));
        }
        state.closed = true;
        while let Some(value) = state.history.pop_front() {
            scratch.get().discarded.push_reserved(value);
        }
        if let Some(value) = state.current.take() {
            scratch.get().discarded.push_reserved(value);
        }
        if matches!(mode, crate::PubSubShutdown::Discard) {
            for entry in state.subscribers.as_mut_slice() {
                let mut buffer = entry
                    .subscriber
                    .buffer
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                while let Some(value) = buffer.pop_front() {
                    scratch.get().discarded.push_reserved(value);
                }
                drop(buffer);
                entry.buffered = 0;
            }
        }
        drop(state);
        let mut failures = CleanupPanics::new();
        failures.capture(|| self.hub.space.notify_all());
        scratch.notify_and_retire_into(&mut failures);
        failures.capture(|| drop(scratch));
        failures.finish();
        Ok(true)
    }
}

/// Synchronous callback facade with caller-selected contention behavior.
pub struct PreparedCallbackPubSub<T: Send + Sync + 'static> {
    /// Prepared hub that supplies storage for callback publications.
    hub: PreparedPubSub<T>,
    /// Action to take if another operation holds the hub mutex.
    contention: crate::CallbackContention,
}
impl<T: Send + Sync + 'static> PreparedCallbackPubSub<T> {
    /// Fallibly retain the existing prepared hub without allocating a new control.
    ///
    /// # Errors
    /// Returns the actual memory refusal if existing regional ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            hub: self.hub.try_clone()?,
            contention: self.contention,
        })
    }
    /// Prepare the same finite hub with synchronous overflow policies.
    ///
    /// # Errors
    /// Returns invalid policy or actual regional backing refusal while preparing the callback hub.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        options: crate::CallbackPubSubOptions,
        capacity: PreparedPubSubCapacity,
        panics: &crate::PreparedPanicPool,
    ) -> Result<Self, PreparedPubSubError> {
        let hub = PreparedPubSub::prepare(
            memory,
            region,
            PubSubOptions {
                capacity: options.capacity,
                overflow: match options.overflow {
                    crate::CallbackOverflow::DropNewest => crate::PubSubOverflow::DropNewest,
                    crate::CallbackOverflow::DropOldest => crate::PubSubOverflow::DropOldest,
                },
                replay: options.replay,
            },
            capacity,
            false,
            panics,
        )?;
        Ok(Self {
            hub,
            contention: options.contention,
        })
    }
    /// Access the underlying subscription and shutdown methods.
    #[must_use]
    pub const fn hub(&self) -> &PreparedPubSub<T> {
        &self.hub
    }
    /// Admit resources before invoking the candidate factory; this path does not catch panics.
    #[allow(clippy::result_large_err, clippy::unreachable)]
    ///
    /// # Errors
    /// Returns actual publication admission refusal together with the uninvoked factory, or the selected callback publication refusal.
    pub fn try_publish_with<F: FnOnce() -> T>(
        &self,
        factory: F,
    ) -> Result<Result<crate::CallbackPublish, PubSubError>, (MemoryError, F)> {
        let publication = match self.hub.admit_publication_mode(false) {
            Ok(value) => value,
            Err(error) => return Err((error, factory)),
        };
        Ok(self.publish_admitted(publication, factory()))
    }
    /// Physical refusal returns the original value without invoking publication.
    #[allow(clippy::result_large_err)]
    ///
    /// # Errors
    /// Returns actual publication admission refusal together with the original value, or the selected callback publication refusal.
    pub fn try_publish(
        &self,
        value: T,
    ) -> Result<Result<crate::CallbackPublish, PubSubError>, (MemoryError, T)> {
        let publication = match self.hub.admit_publication_mode(false) {
            Ok(publication) => publication,
            Err(error) => return Err((error, value)),
        };
        Ok(self.publish_admitted(publication, value))
    }
    /// Publish an admitted callback value without blocking on the hub mutex.
    fn publish_admitted(
        &self,
        mut publication: PreparedPublication<T>,
        value: T,
    ) -> Result<crate::CallbackPublish, PubSubError> {
        let mut failures = CleanupPanics::new();
        let Some(writer) = publication.writer.take() else {
            failures.capture(|| drop(value));
            failures.capture(|| drop(publication));
            failures.finish();
            return Err(PubSubError::Memory(MemoryError::ConstructionUnbound));
        };
        let value = match writer.publish(value) {
            Ok(value) => value,
            Err((writer, value)) => {
                failures.capture(|| drop(value));
                failures.capture(|| drop(writer));
                failures.capture(|| drop(publication));
                failures.finish();
                return Err(PubSubError::Memory(MemoryError::UnsupportedRunContract));
            }
        };
        let mut result = None;
        failures.capture(|| {
            let attempt = {
                let mut state = match self.hub.hub.state.try_lock() {
                    Ok(state) => state,
                    Err(std::sync::TryLockError::Poisoned(error)) => error.into_inner(),
                    Err(std::sync::TryLockError::WouldBlock) => {
                        result = Some(match self.contention {
                            crate::CallbackContention::DropNewest => Ok(
                                crate::CallbackPublish::Dropped(crate::CallbackDrop::Contended),
                            ),
                            crate::CallbackContention::Reject => Err(PubSubError::Contended),
                        });
                        return;
                    }
                };
                attempt_locked(
                    &mut state,
                    self.hub.hub.options,
                    false,
                    &mut publication.scratch,
                    &value,
                    None,
                    None,
                )
            };
            result = Some(match attempt {
                Attempt::Complete(report) => {
                    publication.notify_and_retire();
                    if report.delivered == 0 && report.dropped > 0 {
                        Ok(crate::CallbackPublish::Dropped(crate::CallbackDrop::Full(
                            report,
                        )))
                    } else {
                        Ok(crate::CallbackPublish::Accepted(report))
                    }
                }
                Attempt::Failed(PubSubError::Shutdown) => Ok(crate::CallbackPublish::Closed),
                Attempt::Failed(error) => Err(error),
                Attempt::Wait | Attempt::Interrupted | Attempt::Skipped => {
                    Err(PubSubError::Memory(MemoryError::UnsupportedRunContract))
                }
            });
        });
        failures.capture(|| drop(value));
        failures.capture(|| drop(publication));
        failures.finish();
        result.unwrap_or(Err(PubSubError::Memory(
            MemoryError::UnsupportedRunContract,
        )))
    }
}

/// Regressions for publication preflight, unwind priority, and shutdown notification.
#[cfg(test)]
mod preflight_tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition};
    use std::fmt::Debug;
    use std::num::NonZeroUsize;
    use std::sync::atomic::{AtomicUsize, Ordering};

    /// Format fixture errors for propagation through the enclosing regression test.
    fn checked<T, E: Debug>(result: Result<T, E>) -> Result<T, String> {
        result.map_err(|error| format!("{error:?}"))
    }

    /// Verify insufficient fanout links reject before a publication changes hub state.
    #[test]
    fn publication_preflight_missing_link_refuses_before_commit_and_preserves_hub()
    -> Result<(), String> {
        let region = RegionId(0);
        let bytes = Bytes::new(256 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = checked(MemoryPlan::new(bytes, &partitions))?;
        let memory = checked(checked(memory.metadata(region))?.prepare())?;
        let panics = checked(crate::PreparedPanicPool::prepare(
            &memory,
            region,
            crate::PreparedPanicConfig {
                slots: 1,
                bytes_per_message: Bytes::new(64),
                overflow: crate::PanicMessageOverflow::Utf8Prefix,
            },
        ))?;
        let hub = checked(PreparedPubSub::prepare_current(
            &memory,
            region,
            PubSubOptions {
                capacity: NonZeroUsize::MIN,
                overflow: crate::PubSubOverflow::DropOldest,
                replay: ReplayPolicy::Last(NonZeroUsize::MIN),
            },
            PreparedPubSubCapacity {
                payloads: 3,
                publishers: 1,
                subscribers: 1,
                takers_per_subscriber: 0,
            },
            &panics,
            7_u8,
        ))?;
        let mut subscription = checked(hub.subscribe())?;
        let seeded = checked(checked(hub.admit_publication())?.publish_committed(8, |_| ()))?;
        assert_eq!(seeded.delivered, 1);
        assert_eq!(seeded.dropped, 0);
        let original = checked(hub.current())?;
        assert_eq!(hub.hub.publishers.active(), 0);

        let mut publication = checked(hub.admit_publication())?;
        assert_eq!(publication.scratch.get().links.len(), 3);
        let removed = publication
            .scratch
            .get()
            .links
            .pop()
            .ok_or_else(|| "required preclaimed link is missing from the fixture".to_owned())?;
        drop(removed);
        let callbacks = AtomicUsize::new(0);
        let result = publication.publish_committed(9, |_| {
            callbacks.fetch_add(1, Ordering::SeqCst);
        });
        assert_eq!(
            result,
            Err(PubSubError::Memory(MemoryError::UnsupportedRunContract))
        );
        assert_eq!(callbacks.load(Ordering::SeqCst), 0);
        assert_eq!(hub.hub.publishers.active(), 0);
        {
            let state = hub
                .hub
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            assert!(!state.closed);
            assert!(
                state
                    .current
                    .as_ref()
                    .is_some_and(|value| value.same_payload(&original))
            );
            assert_eq!(state.history.len(), 1);
            assert!(
                state
                    .history
                    .iter()
                    .all(|value| value.same_payload(&original))
            );
            assert_eq!(state.subscribers.len(), 1);
            assert!(
                state
                    .subscribers
                    .as_slice()
                    .iter()
                    .all(|entry| entry.dropped == 0)
            );
            let buffer = subscription
                .subscriber
                .buffer
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            assert_eq!(buffer.len(), 1);
            assert!(buffer.iter().all(|value| value.same_payload(&original)));
        }
        // The original committed payload occupies one of three physical cells.
        // Both remaining cells must be available again after refused publication.
        let first = checked(hub.hub.payloads.reserve())?;
        let second = checked(hub.hub.payloads.reserve())?;
        assert!(matches!(
            hub.hub.payloads.reserve(),
            Err(MemoryError::NoSlot)
        ));
        drop(first);
        drop(second);
        assert!(subscription.close_now());
        drop(subscription);
        drop(original);
        drop(hub);
        Ok(())
    }

    /// Test value that panics when publication retires it.
    struct PanickingCandidate(
        /// Counter recording candidate destruction.
        std::sync::Arc<AtomicUsize>,
    );
    impl Drop for PanickingCandidate {
        /// Record destruction and trigger the candidate panic.
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::SeqCst);
            std::panic::resume_unwind(Box::new("candidate destructor panic"));
        }
    }
    /// Trigger the publication guard panic used to check unwind priority.
    fn panicking_guard(_: &PanickingCandidate) -> bool {
        std::panic::resume_unwind(Box::new("publication guard panic"));
    }

    /// Verify guard failure remains primary and the candidate and scratch retire.
    #[test]
    fn publication_guard_panic_precedes_panicking_candidate_retirement_and_returns_scratch()
    -> Result<(), String> {
        let region = RegionId(0);
        let bytes = Bytes::new(256 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = checked(MemoryPlan::new(bytes, &partitions))?;
        let memory = checked(checked(memory.metadata(region))?.prepare())?;
        let panics = checked(crate::PreparedPanicPool::prepare(
            &memory,
            region,
            crate::PreparedPanicConfig {
                slots: 1,
                bytes_per_message: Bytes::new(64),
                overflow: crate::PanicMessageOverflow::Utf8Prefix,
            },
        ))?;
        let hub = checked(PreparedPubSub::<PanickingCandidate>::prepare(
            &memory,
            region,
            PubSubOptions {
                capacity: NonZeroUsize::MIN,
                overflow: crate::PubSubOverflow::DropOldest,
                replay: ReplayPolicy::None,
            },
            PreparedPubSubCapacity {
                payloads: 1,
                publishers: 1,
                subscribers: 0,
                takers_per_subscriber: 0,
            },
            false,
            &panics,
        ))?;
        let token = checked(crate::PreparedCancellation::prepare(&memory, region, 1, 1))?;
        let drops = std::sync::Arc::new(AtomicUsize::new(0));
        let candidate_drops = std::sync::Arc::clone(&drops);
        let publication = checked(hub.admit_publication())?;
        let mut future = publication
            .run(&token, move || Ok(PanickingCandidate(candidate_drops)))
            .map_err(|(error, _, _)| format!("{error:?}"))?;
        future.guard = Some(panicking_guard);
        let outcome = std::future::Future::poll(
            std::pin::Pin::new(&mut future),
            &mut std::task::Context::from_waker(std::task::Waker::noop()),
        );
        assert!(
            matches!(&outcome, std::task::Poll::Ready(crate::Exit::Die(defect))
            if defect.kind() == crate::DefectKind::CallbackPanic && defect.message() == "publication guard panic")
        );
        assert_eq!(drops.load(Ordering::SeqCst), 1);
        assert!(future.value.is_none());
        assert!(future.publication.is_none());
        assert_eq!(hub.hub.publishers.active(), 0);
        let payload = checked(hub.hub.payloads.reserve())?;
        drop(payload);
        drop(outcome);
        drop(future);
        let admitted = checked(hub.admit_publication())?;
        drop(admitted);
        assert_eq!(hub.hub.publishers.active(), 0);
        assert_eq!(drops.load(Ordering::SeqCst), 1);
        Ok(())
    }

    /// Verify a committed publication resumes the commit panic and returns scratch after candidate retirement.
    #[test]
    fn committed_publication_resumes_commit_panic_after_candidate_drop_and_returns_scratch()
    -> Result<(), String> {
        let region = RegionId(0);
        let bytes = Bytes::new(256 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = checked(MemoryPlan::new(bytes, &partitions))?;
        let memory = checked(checked(memory.metadata(region))?.prepare())?;
        let panics = checked(crate::PreparedPanicPool::prepare(
            &memory,
            region,
            crate::PreparedPanicConfig {
                slots: 1,
                bytes_per_message: Bytes::new(64),
                overflow: crate::PanicMessageOverflow::Utf8Prefix,
            },
        ))?;
        let hub = checked(PreparedPubSub::<PanickingCandidate>::prepare(
            &memory,
            region,
            PubSubOptions {
                capacity: NonZeroUsize::MIN,
                overflow: crate::PubSubOverflow::DropOldest,
                replay: ReplayPolicy::None,
            },
            PreparedPubSubCapacity {
                payloads: 1,
                publishers: 1,
                subscribers: 0,
                takers_per_subscriber: 0,
            },
            false,
            &panics,
        ))?;
        let drops = std::sync::Arc::new(AtomicUsize::new(0));
        let candidate_drops = std::sync::Arc::clone(&drops);
        let publication = checked(hub.admit_publication())?;
        let failure = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
            publication.publish_committed(PanickingCandidate(candidate_drops), |_| {
                std::panic::resume_unwind(Box::new("direct commit panic"));
            })
        }));
        assert!(matches!(failure, Err(payload)
            if payload.downcast_ref::<&str>() == Some(&"direct commit panic")));
        assert_eq!(drops.load(Ordering::SeqCst), 1);
        assert_eq!(hub.hub.publishers.active(), 0);
        let payload = checked(hub.hub.payloads.reserve())?;
        drop(payload);
        let admitted = checked(hub.admit_publication())?;
        drop(admitted);
        assert_eq!(hub.hub.publishers.active(), 0);
        assert_eq!(drops.load(Ordering::SeqCst), 1);
        Ok(())
    }

    /// Shutdown test waker with a selectable wake panic.
    struct ShutdownWake {
        /// Number of times the shutdown path woke this listener.
        calls: std::sync::Arc<AtomicUsize>,
        /// Whether waking should panic after recording delivery.
        failure: bool,
    }
    impl std::task::Wake for ShutdownWake {
        /// Record a wake and panic if the fixture selected failure.
        fn wake(self: std::sync::Arc<Self>) {
            self.calls.fetch_add(1, Ordering::SeqCst);
            if self.failure {
                std::panic::resume_unwind(Box::new("shutdown space wake panic"));
            }
        }
    }

    /// Verify shutdown stays committed and wakes later subscribers when an earlier waker panics.
    #[test]
    fn shutdown_wake_panic_preserves_closed_state_and_delivers_later_subscriber_wake()
    -> Result<(), String> {
        let region = RegionId(0);
        let bytes = Bytes::new(256 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = checked(MemoryPlan::new(bytes, &partitions))?;
        let memory = checked(checked(memory.metadata(region))?.prepare())?;
        let panics = checked(crate::PreparedPanicPool::prepare(
            &memory,
            region,
            crate::PreparedPanicConfig {
                slots: 1,
                bytes_per_message: Bytes::new(64),
                overflow: crate::PanicMessageOverflow::Utf8Prefix,
            },
        ))?;
        let hub = checked(PreparedPubSub::<u8>::prepare(
            &memory,
            region,
            PubSubOptions {
                capacity: NonZeroUsize::MIN,
                overflow: crate::PubSubOverflow::DropOldest,
                replay: ReplayPolicy::None,
            },
            PreparedPubSubCapacity {
                payloads: 1,
                publishers: 1,
                subscribers: 1,
                takers_per_subscriber: 1,
            },
            false,
            &panics,
        ))?;
        let subscription = checked(hub.subscribe())?;
        let seeded = checked(checked(hub.admit_publication())?.publish_committed(7, |_| ()))?;
        assert_eq!(seeded.delivered, 1);
        let space = checked(hub.hub.space.listen())?;
        let changed = checked(subscription.subscriber.changed.listen())?;
        let space_calls = std::sync::Arc::new(AtomicUsize::new(0));
        let changed_calls = std::sync::Arc::new(AtomicUsize::new(0));
        let space_waker = std::task::Waker::from(std::sync::Arc::new(ShutdownWake {
            calls: std::sync::Arc::clone(&space_calls),
            failure: true,
        }));
        let changed_waker = std::task::Waker::from(std::sync::Arc::new(ShutdownWake {
            calls: std::sync::Arc::clone(&changed_calls),
            failure: false,
        }));
        assert!(
            space
                .poll(&mut std::task::Context::from_waker(&space_waker))
                .is_pending()
        );
        assert!(
            changed
                .poll(&mut std::task::Context::from_waker(&changed_waker))
                .is_pending()
        );
        let failure = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            hub.shutdown_now(crate::PubSubShutdown::Discard)
        }));
        assert!(matches!(failure, Err(payload)
            if payload.downcast_ref::<&str>() == Some(&"shutdown space wake panic")));
        assert_eq!(space_calls.load(Ordering::SeqCst), 1);
        assert_eq!(changed_calls.load(Ordering::SeqCst), 1);
        assert!(
            hub.hub
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .closed
        );
        assert!(
            subscription
                .subscriber
                .buffer
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .is_empty()
        );
        let payload = checked(hub.hub.payloads.reserve())?;
        drop(payload);
        assert!(!checked(hub.shutdown_now(crate::PubSubShutdown::Drain))?);
        Ok(())
    }
}
