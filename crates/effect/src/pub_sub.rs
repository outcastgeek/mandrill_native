//! Bounded publish-subscribe streams and overload policies.

use crate::internal::destruction::{MetadataGuard, MetadataLock};
use crate::internal::notification::notify_all;
use crate::internal::runtime::{self, Step};
use crate::memory::prepared_notification;
use crate::{Cancellation, Chunk, Defect, Effect, Exit, ResourceValue, Scope, Stream};
use crate::{effect, effect_sync, effect_try_sync};
use event_listener::Event;
use futures_util::{FutureExt, future::select};
use std::collections::{BTreeMap, VecDeque};
use std::num::{NonZeroU64, NonZeroUsize};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::pin;
use std::sync::{Arc, Mutex};

/// A bounded subscriber's response to a full buffer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PubSubOverflow {
    /// Wait for consumer capacity before admitting another value.
    Backpressure,
    /// Discard the incoming value when the buffer is full.
    DropNewest,
    /// Evict the oldest buffered value to admit the new value.
    DropOldest,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// The amount of earlier publication history offered to a new subscriber.
pub enum ReplayPolicy {
    /// No value is present.
    None,
    /// Select the last matching candidate. Contains `NonZeroUsize`.
    Last(/** Maximum number of recent publications offered to a subscriber. */ NonZeroUsize),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// Capacity, replay, and overflow behavior for a publication channel.
pub struct PubSubOptions {
    /// The maximum admitted capacity. Type: `NonZeroUsize`.
    pub capacity: NonZeroUsize,
    /// Policy applied when the subscriber buffer is full. Type: `PubSubOverflow`.
    pub overflow: PubSubOverflow,
    /// History offered to a newly registered subscriber. Type: `ReplayPolicy`.
    pub replay: ReplayPolicy,
}

impl PubSubOptions {
    /// This pure policy check also runs during compilation in a const context.
    ///
    /// # Returns
    /// Type: `Result<Self, PubSubError>`.
    ///
    /// # Errors
    /// Returns `PubSubError::InvalidReplay` if replay exceeds bounded subscriber capacity.
    pub const fn validate(self) -> Result<Self, PubSubError> {
        match self.replay {
            ReplayPolicy::Last(count) if count.get() > self.capacity.get() => {
                Err(PubSubError::InvalidReplay)
            }
            ReplayPolicy::None | ReplayPolicy::Last(_) => Ok(self),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// A typed publication or subscription lifecycle failure.
pub enum PubSubError {
    /// Caller-selected recipe, cleanup or subscription storage refused admission.
    Memory(/** Exact storage or owner-admission refusal. */ crate::memory::MemoryError),
    /// The provider is shutting down and cannot accept this work.
    Shutdown,
    /// A synchronous callback attempt was rejected because the channel gate was held.
    Contended,
    /// The replay failed validation.
    InvalidReplay,
    /// No further subscription id can be allocated without exceeding its range.
    SubscriptionIdExhausted,
    /// The publication payload was already consumed by an earlier run.
    PublishValueConsumed,
    /// Computing lag count exceeded its supported range.
    LagCountOverflow,
    /// A subscriber fell behind the bounded replay buffer.
    Lagged {
        /// Number of values no longer available. Type: `NonZeroUsize`.
        dropped: NonZeroUsize,
    },
}

impl std::fmt::Display for PubSubError {
    ///
    /// # Parameters
    /// - `formatter` (`&mut std::fmt::Formatter<'_>`): Destination formatter used by the Rust formatting trait.
    ///
    /// # Returns
    /// Type: `std::fmt::Result`.
    /// Returns `std::fmt::Result`.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(self, formatter)
    }
}

impl std::error::Error for PubSubError {}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// Counts of subscribers reached, lagged, or otherwise affected by a publication.
pub struct PublishReport {
    /// Number of subscribers that received this publication. Type: `usize`.
    pub delivered: usize,
    /// Number of values discarded under the overflow policy. Type: `usize`.
    pub dropped: usize,
}

/// Hub ownership is ordinary or region-backed; retaining a regional owner is
/// always checked before any operation captures or mutates the hub.
enum HubOwner<A> {
    /// Owns an ordinary hub allocation.
    Ordinary(/** Native counted owner for the hub. */ Arc<Inner<A>>),
    /// Owns a hub initialized in selected frame storage.
    Regional(
        /** Erased frame that retains the initialized hub. */ crate::memory::ErasedSharedFrame,
    ),
}
impl<A> HubOwner<A> {
    /// Retains another hub owner, checking regional owner capacity.
    fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        match self {
            Self::Ordinary(owner) => Ok(Self::Ordinary(Arc::clone(owner))),
            Self::Regional(owner) => owner.try_clone().map(Self::Regional),
        }
    }
    /// Compares the stable addresses of two retained hubs.
    fn same_owner(&self, other: &Self) -> bool {
        std::ptr::eq::<Inner<A>>(&raw const **self, &raw const **other)
    }
}
impl<A: Send + Sync + 'static> HubOwner<A> {
    /// Initializes a typed hub in one caller-selected regional frame.
    fn prepare(
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        value: Inner<A>,
    ) -> Result<Self, crate::memory::MemoryError> {
        let frames = memory.frames(region, 1, std::alloc::Layout::new::<Inner<A>>())?;
        Ok(Self::Regional(
            frames
                .reserve::<Inner<A>>()?
                .initialize_shared(value)
                .into_erased(),
        ))
    }
}
impl<A> std::ops::Deref for HubOwner<A> {
    /// Internal state and policy of the retained hub.
    type Target = Inner<A>;
    /// Borrows the concrete hub through either ownership representation.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(owner) => owner,
            // SAFETY: prepare initializes precisely Inner<A>; try_clone
            // retains the same typed frame generation for this borrow.
            Self::Regional(owner) => unsafe { owner.typed_ref_unchecked::<Inner<A>>() },
        }
    }
}

/// Caller-selected physical bounds for hub metadata and pending notifications.
/// These counts do not derive waiter capacity from subscription capacity.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PubSubMemoryCapacity {
    /// Maximum simultaneously retained subscription event/registry owners.
    pub subscriptions: usize,
    /// Maximum simultaneous backpressured publication listeners.
    pub publication_waiters: usize,
    /// Maximum simultaneous take listeners for each subscription.
    pub take_waiters_per_subscription: usize,
}

/// Listener admitted from an ordinary or prepared notification event.
enum PubSubListener {
    /// Waits through the ordinary event implementation.
    Ordinary(/** Listener registered through the native event. */ event_listener::EventListener),
    /// Waits through a bounded prepared registration.
    Regional(
        /** Lease holding the prepared listener registration. */
        prepared_notification::Registration,
    ),
}
impl PubSubListener {
    /// Consumes the listener and waits for its notification.
    async fn wait(self) {
        match self {
            Self::Ordinary(listener) => listener.await,
            Self::Regional(listener) => std::future::poll_fn(|cx| listener.poll(cx)).await,
        }
    }
}
/// Notification source for publications waiting on subscriber capacity.
enum SpaceEvent {
    /// Uses an ordinary owned event.
    Ordinary(/** Native event for capacity changes. */ Event),
    /// Uses directly provisioned regional observer backing.
    Regional(/** Owned prepared capacity event. */ prepared_notification::Event),
    /// Uses an event borrowed from a prepared pool.
    Leased(
        /** Lease retaining a prepared capacity event. */
        crate::memory::SlotLease<'static, prepared_notification::Event>,
    ),
}
impl SpaceEvent {
    /// Registers a listener under the event's selected allocation policy.
    fn listen(&self) -> Result<PubSubListener, crate::memory::MemoryError> {
        match self {
            Self::Ordinary(event) => Ok(PubSubListener::Ordinary(event.listen())),
            Self::Regional(event) => event.listen().map(PubSubListener::Regional),
            Self::Leased(event) => event.listen().map(PubSubListener::Regional),
        }
    }
    /// Notifies every waiter about a capacity or lifecycle change.
    fn notify_all(&self) {
        match self {
            Self::Ordinary(event) => notify_all(event),
            Self::Regional(event) => event.notify_all(),
            Self::Leased(event) => event.notify_all(),
        }
    }
}
/// Retained notification source for one subscription.
enum SubscriptionChanged {
    /// Shares a native event through ordinary counted ownership.
    Ordinary(/** Shared native subscription event. */ Arc<Event>),
    /// Shares an event slot admitted from prepared storage.
    Regional(
        /** Counted slot retaining the prepared event. */
        crate::memory::SharedSlot<'static, prepared_notification::Event>,
    ),
}
impl SubscriptionChanged {
    /// Retains the event, returning regional owner refusal.
    fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        match self {
            Self::Ordinary(event) => Ok(Self::Ordinary(Arc::clone(event))),
            Self::Regional(event) => event.try_clone().map(Self::Regional),
        }
    }
    /// Registers a waiter for subscriber delivery or closure.
    fn listen(&self) -> Result<PubSubListener, crate::memory::MemoryError> {
        match self {
            Self::Ordinary(event) => Ok(PubSubListener::Ordinary(event.listen())),
            Self::Regional(event) => event.listen().map(PubSubListener::Regional),
        }
    }
    /// Wakes waiters registered against this subscription.
    fn notify_all(&self) {
        match self {
            Self::Ordinary(event) => notify_all(event),
            Self::Regional(event) => event.notify_all(),
        }
    }
}

/// Prepared hub construction controls and subscriber/history storage inventories.
pub struct PubSubConstruction<A: Send + Sync + 'static> {
    /// Frame inventory for initialized hub state.
    frames: crate::memory::FramePool<'static>,
    /// Pool of bounded subscriber registries.
    registries:
        crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, (u64, Subscriber<A>)>>,
    /// Pool of bounded replay histories.
    histories: crate::memory::SlotPool<'static, FixedRing<PubSubValue<A>>>,
    /// Pool of publication-capacity events.
    spaces: crate::memory::SlotPool<'static, prepared_notification::Event>,
    /// Pool of individual subscriber events.
    events: crate::memory::SlotPool<'static, prepared_notification::Event>,
    /// Validated capacity, overflow, and replay policy for created hubs.
    options: PubSubOptions,
}
impl<A: Send + Sync + 'static> PubSubConstruction<A> {
    /// Checked regional storage demand for `instances` prepared `PubSub<A>` hubs,
    /// excluding allocator headers and alignment padding.
    pub(crate) fn storage_bytes(
        options: PubSubOptions,
        capacity: PubSubMemoryCapacity,
        instances: usize,
    ) -> Result<crate::memory::Bytes, PubSubError> {
        let options = options.validate()?;
        let history = match options.replay {
            ReplayPolicy::None => 0,
            ReplayPolicy::Last(count) => count.get(),
        };
        let events = instances
            .checked_mul(capacity.subscriptions)
            .ok_or(PubSubError::Memory(
                crate::memory::MemoryError::ArithmeticOverflow,
            ))?;
        let total = (|| -> Result<crate::memory::Bytes, crate::memory::MemoryError> {
            crate::memory::FramePool::storage_bytes(
                instances,
                std::alloc::Layout::new::<Inner<A>>(),
            )?
            .checked_add(crate::memory::SlotPool::<
                crate::memory::FixedVector<'static, (u64, Subscriber<A>)>,
            >::storage_bytes(instances)?)?
            .checked_add(
                crate::memory::FixedVector::<'_, (u64, Subscriber<A>)>::storage_bytes(
                    capacity.subscriptions,
                )?
                .checked_mul(instances)?,
            )?
            .checked_add(
                crate::memory::SlotPool::<FixedRing<PubSubValue<A>>>::storage_bytes(instances)?,
            )?
            .checked_add(
                crate::memory::FixedVector::<'_, Option<PubSubValue<A>>>::storage_bytes(history)?
                    .checked_mul(instances)?,
            )?
            .checked_add(
                crate::memory::SlotPool::<prepared_notification::Event>::storage_bytes(instances)?,
            )?
            .checked_add(
                prepared_notification::Event::storage_bytes(capacity.publication_waiters)?
                    .checked_mul(instances)?,
            )?
            .checked_add(
                crate::memory::SlotPool::<prepared_notification::Event>::storage_bytes(events)?,
            )?
            .checked_add(
                prepared_notification::Event::storage_bytes(
                    capacity.take_waiters_per_subscription,
                )?
                .checked_mul(events)?,
            )
        })()
        .map_err(PubSubError::Memory)?;
        Ok(total)
    }
    /// Provisions all regional hub construction inventories for the configured bounds.
    pub(crate) fn prepare(
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        options: PubSubOptions,
        capacity: PubSubMemoryCapacity,
        instances: usize,
    ) -> Result<Self, PubSubError> {
        let options = options.validate()?;
        let history = match options.replay {
            ReplayPolicy::None => 0,
            ReplayPolicy::Last(count) => count.get(),
        };
        let events = instances
            .checked_mul(capacity.subscriptions)
            .ok_or(PubSubError::Memory(
                crate::memory::MemoryError::ArithmeticOverflow,
            ))?;
        Ok(Self {
            frames: memory
                .frames(region, instances, std::alloc::Layout::new::<Inner<A>>())
                .map_err(PubSubError::Memory)?,
            registries: memory
                .slots(region, instances, |_| {
                    crate::memory::FixedVector::prepare(
                        memory.allocator(region)?,
                        capacity.subscriptions,
                    )
                })
                .map_err(PubSubError::Memory)?,
            histories: memory
                .slots(region, instances, |_| {
                    FixedRing::prepare(memory.allocator(region)?, history)
                })
                .map_err(PubSubError::Memory)?,
            spaces: memory
                .slots(region, instances, |_| {
                    prepared_notification::Event::prepare(
                        memory,
                        region,
                        capacity.publication_waiters,
                    )
                })
                .map_err(PubSubError::Memory)?,
            events: memory
                .slots(region, events, |_| {
                    prepared_notification::Event::prepare(
                        memory,
                        region,
                        capacity.take_waiters_per_subscription,
                    )
                })
                .map_err(PubSubError::Memory)?,
            options,
        })
    }
    /// Retains the construction pools without allocating new backing.
    pub(crate) fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            frames: self.frames.try_clone()?,
            registries: self.registries.try_clone()?,
            histories: self.histories.try_clone()?,
            spaces: self.spaces.try_clone()?,
            events: self.events.try_clone()?,
            options: self.options,
        })
    }
    /// Admits the hub frame, registry, history, and capacity event before publication.
    pub(crate) fn create(
        &self,
        current: Option<PubSubValue<A>>,
        retain_current: bool,
    ) -> Result<PubSub<A>, PubSubError> {
        let frame = self
            .frames
            .reserve::<Inner<A>>()
            .map_err(PubSubError::Memory)?;
        let subscribers = self.registries.checkout().map_err(PubSubError::Memory)?;
        let history = self.histories.checkout().map_err(PubSubError::Memory)?;
        let space = self.spaces.checkout().map_err(PubSubError::Memory)?;
        let events = self.events.try_clone().map_err(PubSubError::Memory)?;
        Ok(PubSub {
            inner: HubOwner::Regional(
                frame
                    .initialize_shared(Inner {
                        state: StateGate::Regional(MetadataLock::new(State {
                            closed: false,
                            next_id: Some(0),
                            subscribers: SubscriberRegistry::Leased(subscribers),
                            history: SubscriberBuffer::Regional(RegionalBuffer::Ring(history)),
                            current,
                        })),
                        space_changed: SpaceEvent::Leased(space),
                        subscription_events: Some(events),
                        options: self.options,
                        retain_current,
                    })
                    .into_erased(),
            ),
        })
    }
}

/// Shared immutable publication ownership.
///
/// Regional values retain their exact
/// payload frame until the last subscriber, replay entry or escaped view drops.
/// Use `try_clone` to retain another owner without cloning the application data.
pub struct PubSubValue<A> {
    /// Keeps application data live through either sharing policy.
    storage: PubSubValueStorage<A>,
}
/// Ordinary or regional backing for an immutable publication.
enum PubSubValueStorage<A> {
    /// Shares a heap-owned value.
    Ordinary(/** Shared native payload owner. */ Arc<A>),
    /// Shares a typed payload through its erased regional frame.
    Regional(
        /** Shared frame retaining the initialized payload type. */
        crate::memory::ErasedSharedFrame,
    ),
}
impl<A> From<Arc<A>> for PubSubValue<A> {
    /// Uses the supplied ordinary owner as publication backing.
    fn from(value: Arc<A>) -> Self {
        Self {
            storage: PubSubValueStorage::Ordinary(value),
        }
    }
}
impl<A> PubSubValue<A> {
    ///
    /// # Errors
    /// Returns the actual memory refusal if existing regional ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            storage: match &self.storage {
                PubSubValueStorage::Ordinary(value) => {
                    PubSubValueStorage::Ordinary(Arc::clone(value))
                }
                PubSubValueStorage::Regional(value) => {
                    PubSubValueStorage::Regional(value.try_clone()?)
                }
            },
        })
    }
    /// Creates ordinary counted backing for the value.
    fn ordinary(value: A) -> Self {
        Arc::new(value).into()
    }
}
impl<A: Send + Sync + 'static> PubSubValue<A> {
    /// Expose an initialized regional publication without allocating a new owner.
    #[must_use]
    pub fn from_prepared_owner(owner: crate::memory::SharedFrameValue<A>) -> Self {
        Self {
            storage: PubSubValueStorage::Regional(owner.into_erased()),
        }
    }

    /// Initializes the value in its reserved regional frame.
    pub(crate) fn regional(
        reservation: crate::memory::FrameReservation<'static, A>,
        value: A,
    ) -> Self {
        Self::from_prepared_owner(reservation.initialize_shared(value))
    }
}
impl<A> std::ops::Deref for PubSubValue<A> {
    /// Application payload retained by this publication owner.
    type Target = A;
    /// Borrows the payload without copying it or retaining an additional owner.
    fn deref(&self) -> &A {
        match &self.storage {
            PubSubValueStorage::Ordinary(value) => value,
            // SAFETY: the only regional constructor initializes precisely A;
            // try_clone preserves that owner and the frame stays live for self.
            PubSubValueStorage::Regional(value) => unsafe { value.typed_ref_unchecked::<A>() },
        }
    }
}
impl<A> AsRef<A> for PubSubValue<A> {
    /// Borrows the same payload exposed through dereferencing.
    fn as_ref(&self) -> &A {
        self
    }
}
impl<A: std::fmt::Debug> std::fmt::Debug for PubSubValue<A> {
    /// Formats the application payload rather than its ownership representation.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(&**self, formatter)
    }
}
/// Physical publication scratch and retained payload cells, selected by caller.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PubSubPublicationCapacity {
    /// Maximum concurrently admitted publication operations.
    pub publishers: usize,
    /// Subscriber notification slots available to each publication.
    pub subscribers: usize,
    /// Includes values held by replay, subscriber buffers and escaped outputs.
    pub retained_values: usize,
}

/// Pool of regional subscriber buffers using either a ring buffer or a caller-bound fixed vector.
enum SubscriptionBufferPool<A: Send + Sync + 'static> {
    /// Regional ring buffers provisioned by `PubSub::prepare_subscriptions`.
    Ring(
        /** Pool of circular regional subscriber buffers. */
        crate::memory::SlotPool<'static, FixedRing<PubSubValue<A>>>,
    ),
    /// Compatibility vector buffers bound from external fixed-vector pools.
    Vector(
        /** Pool of caller-supplied fixed-vector subscriber buffers. */
        crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, PubSubValue<A>>>,
    ),
}
impl<A: Send + Sync + 'static> SubscriptionBufferPool<A> {
    /// Retain another handle to the underlying buffer slot pool.
    fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        match self {
            Self::Ring(pool) => pool.try_clone().map(Self::Ring),
            Self::Vector(pool) => pool.try_clone().map(Self::Vector),
        }
    }
    /// Check out one regional subscriber buffer using the blocking metadata gate.
    fn checkout(&self) -> Result<RegionalBuffer<A>, crate::memory::MemoryError> {
        match self {
            Self::Ring(pool) => pool.checkout().map(RegionalBuffer::Ring),
            Self::Vector(pool) => pool.checkout().map(RegionalBuffer::Vector),
        }
    }
    #[cfg(test)]
    /// Test helper preserving the historical checkout method name on buffer pools.
    fn try_checkout(&self) -> Result<RegionalBuffer<A>, crate::memory::MemoryError> {
        self.checkout()
    }
}

/// Typed subscriber used by pub sub.
///
/// # Type parameters
/// - `A`: Application value type.
///
/// Caller-funded delivery/replay buffers for scoped subscriptions. Metadata
/// headers are acquired from `EffectConstruction`; hub registry and native event
/// notification keep their existing domains.
pub struct PubSubSubscriptionStorage<A: Send + Sync + 'static> {
    /// Hub identity for which these subscription buffers may be used.
    hub: HubOwner<A>,
    /// Pool of leased buffers for replay and live delivery.
    buffers: SubscriptionBufferPool<A>,
}
impl<A: Send + Sync + 'static> PubSubSubscriptionStorage<A> {
    ///
    /// # Errors
    /// Returns the actual memory refusal if existing regional ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            hub: self.hub.try_clone()?,
            buffers: self.buffers.try_clone()?,
        })
    }
}
/// Two independently leased, caller-funded publication work buffers.
pub struct PubSubPublicationStorage<A: Send + Sync + 'static> {
    /// Hub retained when this publication storage was bound.
    hub: HubOwner<A>,
    /// Buffers for notification records delivered after the gate is released.
    notifications:
        crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, Notification<A>>>,
    /// Buffers for deferred retirement of displaced values.
    discarded:
        crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, PubSubValue<A>>>,
    /// Buffers for pre-retained delivery, replay, and current-value owners.
    recipients:
        crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, PubSubValue<A>>>,
    /// Regional frames for newly constructed publication payloads.
    payloads: crate::memory::FramePool<'static>,
}
impl<A: Send + Sync + 'static> PubSubPublicationStorage<A> {
    ///
    /// # Errors
    /// Returns the actual memory refusal if existing regional ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            hub: self.hub.try_clone()?,
            notifications: self.notifications.try_clone()?,
            discarded: self.discarded.try_clone()?,
            recipients: self.recipients.try_clone()?,
            payloads: self.payloads.try_clone()?,
        })
    }
    /// Admits work buffers and payload backing before invoking the value factory.
    fn candidate(
        &self,
        hub: &HubOwner<A>,
        factory: impl FnOnce() -> Result<A, PubSubError>,
    ) -> Result<(PubSubValue<A>, PublicationBuffers<A>), PubSubError> {
        let buffers = self.reserve(hub)?;
        let payload = self.payloads.reserve::<A>().map_err(PubSubError::Memory)?;
        factory().map(|value| (PubSubValue::regional(payload, value), buffers))
    }
    /// Checks hub identity and admits all publication scratch buffers.
    fn reserve(&self, hub: &HubOwner<A>) -> Result<PublicationBuffers<A>, PubSubError> {
        if !hub.same_owner(&self.hub) {
            return Err(PubSubError::Memory(
                crate::memory::MemoryError::UnsupportedRunContract,
            ));
        }
        let notifications = self.notifications.checkout().map_err(PubSubError::Memory)?;
        let discarded = self.discarded.checkout().map_err(PubSubError::Memory)?;
        let recipients = self.recipients.checkout().map_err(PubSubError::Memory)?;
        Ok(PublicationBuffers {
            recipients: ScratchValues::Regional(recipients),
            notifications: ScratchValues::Regional(notifications),
            discarded: ScratchValues::Regional(discarded),
        })
    }
}
/// Prepared publication scratch, notification storage, and retained payload cells.
pub struct PubSubPublicationMemory<A: Send + Sync + 'static> {
    /// Regional scratch for publication notification records.
    notifications:
        crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, Notification<A>>>,
    /// Regional scratch for displaced value retirement.
    discarded:
        crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, PubSubValue<A>>>,
    /// Regional scratch for retained delivery and history owners.
    recipients:
        crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, PubSubValue<A>>>,
    /// Frame pool for publication payloads that can outlive their publishers.
    payloads: crate::memory::FramePool<'static>,
}
/// Extra value-retirement slots per publication beyond subscribers (1 displaced current value + 1 evicted replay entry).
const PUBLICATION_EXTRA_RETIREMENTS: usize = 2;

impl<A: Send + Sync + 'static> PubSubPublicationMemory<A> {
    /// Checked regional storage demand for `capacity`, excluding allocator headers and alignment padding.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the publication scratch pools or payload frames cannot be sized.
    pub fn storage_bytes(
        capacity: PubSubPublicationCapacity,
    ) -> Result<crate::memory::Bytes, crate::memory::MemoryError> {
        let retired = capacity
            .subscribers
            .checked_add(PUBLICATION_EXTRA_RETIREMENTS)
            .ok_or(crate::memory::MemoryError::ArithmeticOverflow)?;
        crate::memory::SlotPool::<crate::memory::FixedVector<'static, Notification<A>>>::storage_bytes(
            capacity.publishers,
        )?
        .checked_add(
            crate::memory::FixedVector::<'_, Notification<A>>::storage_bytes(capacity.subscribers)?
                .checked_mul(capacity.publishers)?,
        )?
        .checked_add(
            crate::memory::SlotPool::<crate::memory::FixedVector<'static, PubSubValue<A>>>::storage_bytes(
                capacity.publishers,
            )?,
        )?
        .checked_add(
            crate::memory::FixedVector::<'_, PubSubValue<A>>::storage_bytes(retired)?
                .checked_mul(capacity.publishers)?,
        )?
        .checked_add(
            crate::memory::SlotPool::<crate::memory::FixedVector<'static, PubSubValue<A>>>::storage_bytes(
                capacity.publishers,
            )?,
        )?
        .checked_add(
            crate::memory::FixedVector::<'_, PubSubValue<A>>::storage_bytes(retired)?
                .checked_mul(capacity.publishers)?,
        )?
        .checked_add(crate::memory::FramePool::storage_bytes(
            capacity.retained_values,
            std::alloc::Layout::new::<A>(),
        )?)
    }
    /// Provisions independent work buffers and retained payload frames.
    pub(crate) fn prepare(
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        capacity: PubSubPublicationCapacity,
    ) -> Result<Self, crate::memory::MemoryError> {
        let retired = capacity
            .subscribers
            .checked_add(PUBLICATION_EXTRA_RETIREMENTS)
            .ok_or(crate::memory::MemoryError::ArithmeticOverflow)?;
        Ok(Self {
            notifications: memory.slots(region, capacity.publishers, |_| {
                crate::memory::FixedVector::prepare(memory.allocator(region)?, capacity.subscribers)
            })?,
            discarded: memory.slots(region, capacity.publishers, |_| {
                crate::memory::FixedVector::prepare(memory.allocator(region)?, retired)
            })?,
            recipients: memory.slots(region, capacity.publishers, |_| {
                crate::memory::FixedVector::prepare(memory.allocator(region)?, retired)
            })?,
            payloads: memory.frames(
                region,
                capacity.retained_values,
                std::alloc::Layout::new::<A>(),
            )?,
        })
    }
    /// Retains all publication pools without starting an operation.
    pub(crate) fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            notifications: self.notifications.try_clone()?,
            discarded: self.discarded.try_clone()?,
            recipients: self.recipients.try_clone()?,
            payloads: self.payloads.try_clone()?,
        })
    }
    /// Checks out a payload frame and initializes it with the supplied value.
    pub(crate) fn value(&self, value: A) -> Result<PubSubValue<A>, crate::memory::MemoryError> {
        Ok(PubSubValue::regional(self.payloads.reserve::<A>()?, value))
    }
    /// Retains the work pools and binds them to one hub identity.
    pub(crate) fn bind(
        &self,
        hub: &PubSub<A>,
    ) -> Result<PubSubPublicationStorage<A>, crate::memory::MemoryError> {
        Ok(PubSubPublicationStorage {
            hub: hub.inner.try_clone()?,
            notifications: self.notifications.try_clone()?,
            discarded: self.discarded.try_clone()?,
            recipients: self.recipients.try_clone()?,
            payloads: self.payloads.try_clone()?,
        })
    }
}

/// Prepared shutdown notification and value-retirement scratch inventories.
pub struct PubSubShutdownMemory<A: Send + Sync + 'static> {
    /// Pool of scratch buffers for shutdown notification.
    notifications:
        crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, Notification<A>>>,
    /// Pool of scratch buffers for values removed on shutdown.
    discarded:
        crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, PubSubValue<A>>>,
}
impl<A: Send + Sync + 'static> PubSubShutdownMemory<A> {
    /// Checked regional storage demand for `capacity`, excluding allocator headers and alignment padding.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the shutdown scratch pools cannot be sized.
    pub fn storage_bytes(
        capacity: PubSubShutdownCapacity,
    ) -> Result<crate::memory::Bytes, crate::memory::MemoryError> {
        crate::memory::SlotPool::<crate::memory::FixedVector<'static, Notification<A>>>::storage_bytes(
            capacity.operations,
        )?
        .checked_add(
            crate::memory::FixedVector::<'_, Notification<A>>::storage_bytes(capacity.subscribers)?
                .checked_mul(capacity.operations)?,
        )?
        .checked_add(
            crate::memory::SlotPool::<crate::memory::FixedVector<'static, PubSubValue<A>>>::storage_bytes(
                capacity.operations,
            )?,
        )?
        .checked_add(
            crate::memory::FixedVector::<'_, PubSubValue<A>>::storage_bytes(capacity.retired_values)?
                .checked_mul(capacity.operations)?,
        )
    }
    /// Provisions shutdown scratch at the selected concurrency and retirement bounds.
    pub(crate) fn prepare(
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        capacity: PubSubShutdownCapacity,
    ) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            notifications: memory.slots(region, capacity.operations, |_| {
                crate::memory::FixedVector::prepare(memory.allocator(region)?, capacity.subscribers)
            })?,
            discarded: memory.slots(region, capacity.operations, |_| {
                crate::memory::FixedVector::prepare(
                    memory.allocator(region)?,
                    capacity.retired_values,
                )
            })?,
        })
    }
    /// Retains the shutdown scratch inventories.
    pub(crate) fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            notifications: self.notifications.try_clone()?,
            discarded: self.discarded.try_clone()?,
        })
    }
    /// Binds shutdown scratch to the retained hub.
    pub(crate) fn bind(
        &self,
        hub: &PubSub<A>,
    ) -> Result<PubSubShutdownStorage<A>, crate::memory::MemoryError> {
        Ok(PubSubShutdownStorage {
            hub: hub.inner.try_clone()?,
            notifications: self.notifications.try_clone()?,
            discarded: self.discarded.try_clone()?,
        })
    }
}

/// Explicit cleanup capacity, independent of publication concurrency.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PubSubShutdownCapacity {
    /// Maximum concurrently admitted shutdown operations.
    pub operations: usize,
    /// Subscriber notifications retained by one shutdown operation.
    pub subscribers: usize,
    /// Total history/current and (for Discard) subscriber values retired at once.
    pub retired_values: usize,
}
/// Shutdown storage bound to one retained hub owner.
pub struct PubSubShutdownStorage<A: Send + Sync + 'static> {
    /// Hub that can use these cleanup inventories.
    hub: HubOwner<A>,
    /// Buffers retaining observers until after shutdown commits.
    notifications:
        crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, Notification<A>>>,
    /// Buffers retaining values removed during shutdown.
    discarded:
        crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, PubSubValue<A>>>,
}
impl<A: Send + Sync + 'static> PubSubShutdownStorage<A> {
    ///
    /// # Errors
    /// Returns the actual memory refusal if existing regional ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            hub: self.hub.try_clone()?,
            notifications: self.notifications.try_clone()?,
            discarded: self.discarded.try_clone()?,
        })
    }
    /// Admits cleanup buffers and closes the hub, accepting an already closed hub.
    fn close(&self, hub: &HubOwner<A>, mode: PubSubShutdown) -> Result<bool, PubSubError> {
        let buffers = match self.reserve(hub) {
            Ok(buffers) => buffers,
            Err(error) => {
                // A completed close is idempotent even while another closer
                // still holds cleanup scratch during notification delivery.
                if hub.same_owner(&self.hub)
                    && hub
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .closed
                {
                    return Ok(false);
                }
                return Err(error);
            }
        };
        hub.shutdown_now(mode, Some(buffers))
    }
    /// Checks hub identity and reserves all shutdown scratch.
    fn reserve(&self, hub: &HubOwner<A>) -> Result<ShutdownBuffers<A>, PubSubError> {
        if !hub.same_owner(&self.hub) {
            return Err(PubSubError::Memory(
                crate::memory::MemoryError::UnsupportedRunContract,
            ));
        }
        let notifications = self.notifications.checkout().map_err(PubSubError::Memory)?;
        let discarded = self.discarded.checkout().map_err(PubSubError::Memory)?;
        Ok(ShutdownBuffers {
            notifications: ScratchValues::Regional(notifications),
            discarded: ScratchValues::Regional(discarded),
        })
    }
}
/// Admitted scratch kept alive across shutdown commit and notification.
struct ShutdownBuffers<A> {
    /// Subscription events retained across shutdown.
    notifications: ScratchValues<Notification<A>>,
    /// Values retired after the hub gate is released.
    discarded: ScratchValues<PubSubValue<A>>,
}

/// Type-specific notification for one subscription's change event.
struct Notification<A> {
    /// Event retained until notification is delivered.
    changed: SubscriptionChanged,
    /// Associates the notification with the publication payload type.
    marker: std::marker::PhantomData<fn(A)>,
}
impl<A> Notification<A> {
    /// Signals all waiters on the retained event.
    fn notify_all(&self) {
        self.changed.notify_all();
    }
}
/// Transient work buffer using ordinary or caller-funded regional storage.
enum ScratchValues<T> {
    /// Temporarily owns values in an ordinary vector.
    Ordinary(/** Ordinary transient storage for work values. */ Vec<T>),
    /// Temporarily owns values in a leased fixed-capacity vector.
    Regional(
        /** Lease retaining bounded backing for work values. */
        crate::memory::SlotLease<'static, crate::memory::FixedVector<'static, T>>,
    ),
}
impl<T> ScratchValues<T> {
    /// Returns the number of currently retained work values.
    fn len(&self) -> usize {
        match self {
            Self::Ordinary(values) => values.len(),
            Self::Regional(values) => values.len(),
        }
    }
    /// Drops all work values while retaining the buffer.
    fn clear(&mut self) {
        match self {
            Self::Ordinary(values) => values.clear(),
            Self::Regional(values) => values.clear(),
        }
    }
    /// Appends work, using already prepared capacity in the regional case.
    fn push(&mut self, value: T) {
        match self {
            Self::Ordinary(values) => values.push(value),
            Self::Regional(values) => values.push_reserved(value),
        }
    }
    /// Appends a present work value.
    fn extend_option(&mut self, value: Option<T>) {
        if let Some(value) = value {
            self.push(value);
        }
    }
    /// Reports the fixed regional capacity, if selected.
    fn limit(&self) -> Option<usize> {
        match self {
            Self::Ordinary(_) => None,
            Self::Regional(values) => Some(values.capacity()),
        }
    }
    /// Removes the last retained work value.
    fn pop(&mut self) -> Option<T> {
        match self {
            Self::Ordinary(values) => values.pop(),
            Self::Regional(values) => values.pop(),
        }
    }
}
impl<T> Drop for ScratchValues<T> {
    /// Clears leased regional values before returning the scratch buffer.
    fn drop(&mut self) {
        if let Self::Regional(values) = self {
            values.clear();
        }
    }
}
/// Drains retained scratch values in their insertion order.
struct ScratchValuesIter<T>(/** Buffer retained for the life of the iterator. */ ScratchValues<T>);
impl<T> Iterator for ScratchValuesIter<T> {
    /// Owned work value yielded by the drainage iterator.
    type Item = T;
    /// Transfers the next work value out of the reversed buffer.
    fn next(&mut self) -> Option<T> {
        self.0.pop()
    }
}
impl<T> IntoIterator for ScratchValues<T> {
    /// Owned value transferred from scratch storage.
    type Item = T;
    /// Iterator that retains scratch backing until drainage completes.
    type IntoIter = ScratchValuesIter<T>;
    /// Reverses the buffer for insertion-order drainage.
    fn into_iter(mut self) -> Self::IntoIter {
        match &mut self {
            Self::Ordinary(values) => values.reverse(),
            Self::Regional(values) => values.as_mut_slice().reverse(),
        }
        ScratchValuesIter(self)
    }
}
/// Owners reserved for replay history and the current-value snapshot.
type RetainedPublication<A> = (Option<PubSubValue<A>>, Option<PubSubValue<A>>);

/// Admitted work buffers moved through a publication attempt.
struct PublicationBuffers<A> {
    /// Payload owners prepared for each successful destination.
    recipients: ScratchValues<PubSubValue<A>>,
    /// Displaced payloads retired after publication leaves the gate.
    discarded: ScratchValues<PubSubValue<A>>,
    /// Events kept alive until their subscribers are notified.
    notifications: ScratchValues<Notification<A>>,
}
impl<A> PublicationBuffers<A> {
    /// Allocates ordinary scratch for the calculated publication demand.
    fn try_ordinary(
        subscribers: usize,
        recipients: usize,
        discarded: usize,
    ) -> Result<Self, crate::memory::MemoryError> {
        /// Reserves an empty vector for one category of publication work.
        fn reserve<T>(capacity: usize) -> Result<Vec<T>, crate::memory::MemoryError> {
            let mut values = Vec::new();
            values
                .try_reserve_exact(capacity)
                .map_err(|_| crate::memory::MemoryError::CollectionReservationFailed)?;
            Ok(values)
        }
        Ok(Self {
            recipients: ScratchValues::Ordinary(reserve(recipients)?),
            discarded: ScratchValues::Ordinary(reserve(discarded)?),
            notifications: ScratchValues::Ordinary(reserve(subscribers)?),
        })
    }
}

/// Fixed-capacity regional FIFO ring buffer backed by optional slots.
struct FixedRing<T> {
    /// Pre-populated optional slots indexed circularly without shifting elements.
    slots: crate::memory::FixedVector<'static, Option<T>>,
    /// Index of the oldest occupied slot when `len > 0`.
    head: usize,
    /// Number of currently occupied items in FIFO order.
    len: usize,
}
impl<T> FixedRing<T> {
    /// Provision fixed regional storage for circular FIFO buffering.
    fn prepare(
        allocator: crate::memory::RegionAllocator<'static>,
        capacity: usize,
    ) -> Result<Self, crate::memory::MemoryError> {
        let mut slots = crate::memory::FixedVector::prepare(allocator, capacity)?;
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
    /// Drain all buffered items in FIFO order while keeping backing slots ready for reuse.
    fn clear(&mut self) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        while let Some(value) = self.pop_front() {
            failures.capture(|| drop(value));
        }
        self.head = 0;
        self.len = 0;
        failures.finish();
    }
    /// Borrow the two contiguous FIFO slices covering occupied entries.
    fn slices(&self) -> (&[Option<T>], &[Option<T>]) {
        let capacity = self.slots.capacity();
        let slice = self.slots.as_slice();
        let first_len = self.len.min(capacity.saturating_sub(self.head));
        let second_len = self.len - first_len;
        let first = slice
            .get(self.head..self.head + first_len)
            .unwrap_or_default();
        let second = slice.get(..second_len).unwrap_or_default();
        (first, second)
    }
}
impl<T> Drop for FixedRing<T> {
    /// Retire buffered items in FIFO order while preserving the first unwind.
    fn drop(&mut self) {
        self.clear();
    }
}
/// Leased regional subscriber or history buffer.
enum RegionalBuffer<A> {
    /// Circular ring buffer leased from a prepared slot pool.
    Ring(
        /** Lease retaining the circular regional buffer. */
        crate::memory::SlotLease<'static, FixedRing<PubSubValue<A>>>,
    ),
    /// Compatibility vector buffer leased from an external fixed-vector pool.
    Vector(
        /** Lease retaining the fixed-vector regional buffer. */
        crate::memory::SlotLease<'static, crate::memory::FixedVector<'static, PubSubValue<A>>>,
    ),
}
impl<A> RegionalBuffer<A> {
    /// Return the number of retained payloads.
    fn len(&self) -> usize {
        match self {
            Self::Ring(values) => values.len(),
            Self::Vector(values) => values.len(),
        }
    }
    /// Remove and return the earliest buffered payload.
    fn pop_front(&mut self) -> Option<PubSubValue<A>> {
        match self {
            Self::Ring(values) => values.pop_front(),
            Self::Vector(values) => values.remove_first(),
        }
    }
    /// Append a payload after capacity admission.
    fn push_reserved(&mut self, value: PubSubValue<A>) {
        match self {
            Self::Ring(values) => values.push_reserved(value),
            Self::Vector(values) => values.push_reserved(value),
        }
    }
    /// Empty the leased buffer before returning it to its slot pool.
    fn clear(&mut self) {
        match self {
            Self::Ring(values) => values.clear(),
            Self::Vector(values) => values.clear(),
        }
    }
}
/// Ordered borrowed iterator across ordinary, ring, and legacy vector buffers.
enum SubscriberBufferIter<'a, A> {
    /// Iterates an ordinary `VecDeque`.
    Ordinary(
        /** Borrowed ordinary queue iterator. */
        std::collections::vec_deque::Iter<'a, PubSubValue<A>>,
    ),
    /// Iterates two contiguous slices of a regional ring buffer in FIFO order.
    Ring {
        /// First contiguous slice starting at `head`.
        first: std::slice::Iter<'a, Option<PubSubValue<A>>>,
        /// Wrapped second slice starting at index 0.
        second: std::slice::Iter<'a, Option<PubSubValue<A>>>,
    },
    /// Iterates a compatibility fixed-vector buffer in slice order.
    Vector(/** Borrowed slice iterator. */ std::slice::Iter<'a, PubSubValue<A>>),
}
impl<'a, A> Iterator for SubscriberBufferIter<'a, A> {
    /// Borrowed retained payload owner.
    type Item = &'a PubSubValue<A>;
    /// Yield the next buffered payload in delivery order.
    fn next(&mut self) -> Option<Self::Item> {
        match self {
            Self::Ordinary(iter) => iter.next(),
            Self::Ring { first, second } => {
                for slot in first.by_ref() {
                    if let Some(value) = slot.as_ref() {
                        return Some(value);
                    }
                }
                for slot in second.by_ref() {
                    if let Some(value) = slot.as_ref() {
                        return Some(value);
                    }
                }
                None
            }
            Self::Vector(iter) => iter.next(),
        }
    }
}

/// Ordered retained payloads in a subscription or replay history.
enum SubscriberBuffer<A> {
    /// Uses an ordinary growable queue.
    Ordinary(/** Ordinary ordered publication queue. */ VecDeque<PubSubValue<A>>),
    /// Uses an owned fixed-capacity ring buffer.
    Prepared(/** Owned regional publication buffer. */ FixedRing<PubSubValue<A>>),
    /// Uses a fixed-capacity buffer leased from prepared inventory.
    Regional(/** Lease for the ordered regional buffer. */ RegionalBuffer<A>),
}
impl<A> Default for SubscriberBuffer<A> {
    /// Creates an empty ordinary buffer.
    fn default() -> Self {
        Self::Ordinary(VecDeque::new())
    }
}
impl<A> SubscriberBuffer<A> {
    /// Admits capacity for one additional value in the ordinary queue.
    fn try_reserve_insert(&mut self) -> Result<(), crate::memory::MemoryError> {
        if let Self::Ordinary(values) = self {
            values
                .try_reserve(1)
                .map_err(|_| crate::memory::MemoryError::CollectionReservationFailed)?;
        }
        Ok(())
    }

    /// Borrows buffered payloads in delivery order.
    fn iter(&self) -> impl Iterator<Item = &PubSubValue<A>> {
        match self {
            Self::Ordinary(values) => SubscriberBufferIter::Ordinary(values.iter()),
            Self::Prepared(values) => {
                let (first, second) = values.slices();
                SubscriberBufferIter::Ring {
                    first: first.iter(),
                    second: second.iter(),
                }
            }
            Self::Regional(RegionalBuffer::Ring(values)) => {
                let (first, second) = values.slices();
                SubscriberBufferIter::Ring {
                    first: first.iter(),
                    second: second.iter(),
                }
            }
            Self::Regional(RegionalBuffer::Vector(values)) => {
                SubscriberBufferIter::Vector(values.as_slice().iter())
            }
        }
    }
    /// Returns the number of retained payloads.
    fn len(&self) -> usize {
        match self {
            Self::Ordinary(values) => values.len(),
            Self::Prepared(values) => values.len(),
            Self::Regional(values) => values.len(),
        }
    }
    /// Transfers the earliest buffered owner out of the queue.
    fn pop_front(&mut self) -> Option<PubSubValue<A>> {
        match self {
            Self::Ordinary(values) => values.pop_front(),
            Self::Prepared(values) => values.pop_front(),
            Self::Regional(values) => values.pop_front(),
        }
    }
    /// Appends an owner after ordinary reserve or regional capacity checks.
    fn push_back(&mut self, value: PubSubValue<A>) {
        match self {
            Self::Ordinary(values) => values.push_back(value),
            Self::Prepared(values) => values.push_reserved(value),
            Self::Regional(values) => values.push_reserved(value),
        }
    }
}
impl<A> Drop for SubscriberBuffer<A> {
    /// Clears a leased buffer before returning it to regional inventory.
    fn drop(&mut self) {
        if let Self::Regional(values) = self {
            values.clear();
        }
    }
}
/// Owns a buffer while draining its payloads in delivery order.
struct BufferedValues<A>(
    /** Ordered buffer retained by the draining iterator. */ SubscriberBuffer<A>,
);
impl<A> Iterator for BufferedValues<A> {
    /// Retained payload owner transferred to the iterator consumer.
    type Item = PubSubValue<A>;
    /// Removes the first remaining payload.
    fn next(&mut self) -> Option<Self::Item> {
        self.0.pop_front()
    }
}
impl<A> IntoIterator for SubscriberBuffer<A> {
    /// Payload owner yielded by consuming the buffer.
    type Item = PubSubValue<A>;
    /// Iterator preserving the buffer until all remaining values are released.
    type IntoIter = BufferedValues<A>;
    /// Transfers the buffer into its ordered drain.
    fn into_iter(self) -> Self::IntoIter {
        BufferedValues(self)
    }
}

/// Registration state for delivery, lag reporting, and readiness notification.
struct Subscriber<A> {
    /// Payload owners still awaiting delivery.
    buffered: SubscriberBuffer<A>,
    /// Number of dropped values not yet reported to the subscriber.
    dropped: usize,
    /// Readiness event for delivered values, loss, or hub closure.
    changed: SubscriptionChanged,
}

/// Registry ownership is shared by every subscription/publication path. The
/// regional variant never allocates a node or grows beyond its prepared bound.
enum SubscriberRegistry<A> {
    /// Uses a map ordered by the admitted subscription identifier.
    Ordinary(/** Native map of registered subscribers. */ BTreeMap<u64, Subscriber<A>>),
    /// Uses a directly owned bounded regional registry.
    Regional(
        /** Owned regional registry of identifier and subscriber pairs. */
        crate::memory::FixedVector<'static, (u64, Subscriber<A>)>,
    ),
    /// Uses a bounded regional registry leased from prepared inventory.
    Leased(
        /** Lease for the fixed-capacity registry. */
        crate::memory::SlotLease<
            'static,
            crate::memory::FixedVector<'static, (u64, Subscriber<A>)>,
        >,
    ),
}
impl<A> SubscriberRegistry<A> {
    /// Returns the number of registered subscribers.
    fn len(&self) -> usize {
        match self {
            Self::Ordinary(values) => values.len(),
            Self::Regional(values) => values.len(),
            Self::Leased(values) => values.len(),
        }
    }
    /// Checks regional capacity before committing a new subscription.
    fn admit(&self) -> Result<(), PubSubError> {
        match self {
            Self::Regional(values) if values.len() == values.capacity() => {
                Err(PubSubError::Memory(crate::memory::MemoryError::NoSlot))
            }
            Self::Leased(values) if values.len() == values.capacity() => {
                Err(PubSubError::Memory(crate::memory::MemoryError::NoSlot))
            }
            Self::Ordinary(_) | Self::Regional(_) | Self::Leased(_) => Ok(()),
        }
    }
    /// Publishes the subscriber into the admitted registry.
    fn insert_reserved(&mut self, id: u64, subscriber: Subscriber<A>) {
        match self {
            Self::Ordinary(values) => {
                values.insert(id, subscriber);
            }
            Self::Regional(values) => values.push_reserved((id, subscriber)),
            Self::Leased(values) => values.push_reserved((id, subscriber)),
        }
    }
    /// Iterates borrowed registrations in registry order.
    fn values(&self) -> impl Iterator<Item = &Subscriber<A>> {
        let (ordinary, regional) = match self {
            Self::Ordinary(values) => (Some(values.values()), None),
            Self::Regional(values) => (None, Some(values.as_slice().iter())),
            Self::Leased(values) => (None, Some(values.as_slice().iter())),
        };
        ordinary.into_iter().flatten().chain(
            regional
                .into_iter()
                .flatten()
                .map(|(_, subscriber)| subscriber),
        )
    }
    /// Iterates mutably borrowed registrations under the caller's hub gate.
    fn values_mut(&mut self) -> impl Iterator<Item = &mut Subscriber<A>> {
        let (ordinary, regional) = match self {
            Self::Ordinary(values) => (Some(values.values_mut()), None),
            Self::Regional(values) => (None, Some(values.as_mut_slice().iter_mut())),
            Self::Leased(values) => (None, Some(values.as_mut_slice().iter_mut())),
        };
        ordinary.into_iter().flatten().chain(
            regional
                .into_iter()
                .flatten()
                .map(|(_, subscriber)| subscriber),
        )
    }
    /// Looks up the registration for an admitted identifier.
    fn get_mut(&mut self, id: u64) -> Option<&mut Subscriber<A>> {
        match self {
            Self::Ordinary(values) => values.get_mut(&id),
            Self::Regional(values) => {
                let index = values
                    .as_slice()
                    .binary_search_by_key(&id, |(candidate, _)| *candidate)
                    .ok()?;
                values
                    .as_mut_slice()
                    .get_mut(index)
                    .map(|(_, subscriber)| subscriber)
            }
            Self::Leased(values) => {
                let index = values
                    .as_slice()
                    .binary_search_by_key(&id, |(candidate, _)| *candidate)
                    .ok()?;
                values
                    .as_mut_slice()
                    .get_mut(index)
                    .map(|(_, subscriber)| subscriber)
            }
        }
    }
    /// Removes the subscriber so its ownership can retire after the gate is released.
    fn remove(&mut self, id: u64) -> Option<Subscriber<A>> {
        match self {
            Self::Ordinary(values) => values.remove(&id),
            Self::Regional(values) => {
                let index = values
                    .as_slice()
                    .binary_search_by_key(&id, |(candidate, _)| *candidate)
                    .ok()?;
                values.remove_at(index).map(|(_, subscriber)| subscriber)
            }
            Self::Leased(values) => {
                let index = values
                    .as_slice()
                    .binary_search_by_key(&id, |(candidate, _)| *candidate)
                    .ok()?;
                values.remove_at(index).map(|(_, subscriber)| subscriber)
            }
        }
    }
}

impl<A> Drop for SubscriberRegistry<A> {
    /// Clears a leased registry before returning it to prepared inventory.
    fn drop(&mut self) {
        if let Self::Leased(values) = self {
            values.clear();
        }
    }
}

/// Typed state used by pub sub.
///
/// # Type parameters
/// - `A`: Application value type.
struct State<A> {
    /// Whether shutdown has closed publication and registration.
    closed: bool,
    /// Next subscription identifier, or absence after exhaustion.
    next_id: Option<u64>,
    /// Current live subscriber registrations.
    subscribers: SubscriberRegistry<A>,
    /// Retained replay history in publication order.
    history: SubscriberBuffer<A>,
    /// Last retained snapshot when the current-value policy is enabled.
    current: Option<PubSubValue<A>>,
}

// Prepared hub bookkeeping uses an inline gate, including its first lock.
// Native Mutex remains available for ordinary hubs. Both expose the same state
// and callback try-lock result, so bounded paths retain contention behavior.
/// Selects the metadata gate for ordinary or regional hub state.
enum StateGate<T> {
    /// Uses a native mutex with poison tracking.
    Ordinary(/** Native mutex guarding the hub metadata. */ Mutex<T>),
    /// Uses the prepared inline metadata lock.
    Regional(/** Inline metadata lock guarding the hub state. */ MetadataLock<T>),
}
/// Guard providing exclusive access to hub metadata.
enum StateGuard<'a, T> {
    /// Holds an ordinary mutex guard.
    Ordinary(/** Held native mutex guard. */ std::sync::MutexGuard<'a, T>),
    /// Holds a prepared metadata guard.
    Regional(/** Held prepared metadata guard. */ MetadataGuard<'a, T>),
}
impl<T> StateGate<T> {
    /// Acquires the gate and preserves ordinary poison information.
    fn lock(&self) -> std::sync::LockResult<StateGuard<'_, T>> {
        match self {
            Self::Ordinary(gate) => gate.lock().map(StateGuard::Ordinary).map_err(|error| {
                std::sync::PoisonError::new(StateGuard::Ordinary(error.into_inner()))
            }),
            Self::Regional(gate) => Ok(StateGuard::Regional(gate.lock())),
        }
    }
    /// Attempts gate acquisition without blocking.
    fn try_lock(&self) -> std::sync::TryLockResult<StateGuard<'_, T>> {
        match self {
            Self::Ordinary(gate) => {
                gate.try_lock()
                    .map(StateGuard::Ordinary)
                    .map_err(|error| match error {
                        std::sync::TryLockError::WouldBlock => std::sync::TryLockError::WouldBlock,
                        std::sync::TryLockError::Poisoned(error) => {
                            std::sync::TryLockError::Poisoned(std::sync::PoisonError::new(
                                StateGuard::Ordinary(error.into_inner()),
                            ))
                        }
                    })
            }
            Self::Regional(gate) => gate
                .try_lock()
                .map(StateGuard::Regional)
                .ok_or(std::sync::TryLockError::WouldBlock),
        }
    }
}
impl<T> std::ops::Deref for StateGuard<'_, T> {
    /// Hub state retained by this guard.
    type Target = T;
    /// Borrows the locked hub state.
    fn deref(&self) -> &T {
        match self {
            Self::Ordinary(guard) => guard,
            Self::Regional(guard) => guard,
        }
    }
}
impl<T> std::ops::DerefMut for StateGuard<'_, T> {
    /// Mutably borrows the locked hub state.
    fn deref_mut(&mut self) -> &mut T {
        match self {
            Self::Ordinary(guard) => guard,
            Self::Regional(guard) => guard,
        }
    }
}

/// Typed inner used by pub sub.
///
/// # Type parameters
/// - `A`: Application value type.
struct Inner<A> {
    /// Gate protecting subscribers, replay, snapshots, and closure.
    state: StateGate<State<A>>,
    /// Event signaled when waiting publishers may try again.
    space_changed: SpaceEvent,
    /// Prepared pool supplying events for new subscriptions.
    subscription_events: Option<crate::memory::SlotPool<'static, prepared_notification::Event>>,
    /// Validated channel policy.
    options: PubSubOptions,
    /// Whether successful publication also updates the current snapshot.
    retain_current: bool,
}

/// Type alias for commit hook in pub sub.
///
/// # Type parameters
/// - `A`: Application value type.
enum CommitHook<A> {
    /// Retains an ordinary shared commit callback.
    Ordinary(/** Shared callback consulted before commit. */ Arc<dyn Fn(&A) -> bool + Send + Sync>),
    /// Retains a concrete commit callback in a checked regional frame.
    Regional {
        /// Erased shared frame holding the installed callback.
        owner: crate::memory::ErasedSharedFrame,
        /// Invocation thunk paired with the concrete callback stored in the frame.
        call: fn(&crate::memory::ErasedSharedFrame, &A) -> bool,
    },
}
impl<A> CommitHook<A> {
    /// Retains the callback, checking regional ownership admission.
    fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(match self {
            Self::Ordinary(callback) => Self::Ordinary(Arc::clone(callback)),
            Self::Regional { owner, call } => Self::Regional {
                owner: owner.try_clone()?,
                call: *call,
            },
        })
    }
    /// Runs the commit guard and returns whether publication may proceed.
    fn call(&self, value: &A) -> bool {
        match self {
            Self::Ordinary(callback) => callback(value),
            Self::Regional { owner, call } => call(owner, value),
        }
    }
    /// Installs a commit callback into caller-selected construction storage.
    fn prepare<R, F>(
        storage: &crate::EffectConstruction<R, PubSubError>,
        callback: F,
    ) -> Result<Self, crate::memory::MemoryError>
    where
        F: Fn(&A) -> bool + Send + Sync + 'static,
    {
        /// Invokes the callback whose exact type was installed by preparation.
        fn invoke<A, F: Fn(&A) -> bool + Send + Sync + 'static>(
            owner: &crate::memory::ErasedSharedFrame,
            value: &A,
        ) -> bool {
            // SAFETY: prepare initializes precisely F; aliases retain that frame.
            unsafe { owner.typed_ref_unchecked::<F>()(value) }
        }
        let owner = storage
            .recipes
            .reserve::<F>()?
            .initialize_shared(callback)
            .into_erased();
        Ok(Self::Regional {
            owner,
            call: invoke::<A, F>,
        })
    }
}

/// A bounded, executor-independent broadcast hub.
///
/// Payload owners are shared
/// without requiring `A: Clone`. Backpressure checks all current
/// subscribers before committing one publication. Drop policies report loss to
/// both the publisher and each affected subscriber.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + Sync + 'static`.
pub struct PubSub<A: Send + Sync + 'static> {
    /// Counted hub owner shared across subscriptions and operations.
    inner: HubOwner<A>,
}

impl<A: Send + Sync + 'static> PubSub<A> {
    ///
    /// # Errors
    /// Returns the actual memory refusal if existing regional ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            inner: self.inner.try_clone()?,
        })
    }
}

impl<A: Send + Sync + 'static> PubSub<A> {
    /// Construct a `PubSub` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `options` (`PubSubOptions`): Caller-selected bounds and behavior for this operation.
    ///
    /// # Returns
    /// Type: `Result<Self, PubSubError>`.
    ///
    /// # Errors
    /// Returns invalid replay policy or actual hub construction refusal.
    pub fn new(options: PubSubOptions) -> Result<Self, PubSubError> {
        Ok(Self::with_state(options.validate()?, None, false))
    }

    /// # Type parameters
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `capacity` (`NonZeroUsize`): The caller-supplied capacity bound.
    /// - `overflow` (`PubSubOverflow`): Behavior when the configured buffer capacity is full.
    /// - `initial` (`A`): Initial value used before any state transition.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) fn with_current(
        capacity: NonZeroUsize,
        overflow: PubSubOverflow,
        initial: A,
    ) -> Self {
        Self::with_state(
            PubSubOptions {
                capacity,
                overflow,
                replay: ReplayPolicy::None,
            },
            Some(PubSubValue::ordinary(initial)),
            true,
        )
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `options` (`PubSubOptions`): Caller-selected bounds and behavior for this operation.
    /// - `current` (`Option<PubSubValue<A>>`): The current supplied to this operation.
    /// - `retain_current` (`bool`): The retain current supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    fn with_state(
        options: PubSubOptions,
        current: Option<PubSubValue<A>>,
        retain_current: bool,
    ) -> Self {
        Self {
            inner: HubOwner::Ordinary(Arc::new(Inner {
                state: StateGate::Ordinary(Mutex::new(State {
                    closed: false,
                    next_id: Some(u64::default()),
                    subscribers: SubscriberRegistry::Ordinary(BTreeMap::new()),
                    history: SubscriberBuffer::default(),
                    current,
                })),
                space_changed: SpaceEvent::Ordinary(Event::new()),
                subscription_events: None,
                options,
                retain_current,
            })),
        }
    }

    /// Construct a hub with caller-funded registry slots and replay history.
    /// Subscription admission fails through `PubSubError::Memory` before consuming an id when all slots
    /// are occupied; unregistering returns a slot without allocating.
    ///
    /// Hub control and registry/history are regional. Native event listeners
    /// and ordinary payload entry points still require their own migration.
    ///
    /// # Errors
    /// Returns invalid replay policy or actual region, registry, replay, and metadata backing refusal.
    pub fn new_with_registry(
        options: PubSubOptions,
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        max_subscribers: usize,
    ) -> Result<Self, PubSubError> {
        let options = options.validate()?;
        let subscribers = crate::memory::FixedVector::prepare(
            memory.allocator(region).map_err(PubSubError::Memory)?,
            max_subscribers,
        )
        .map_err(PubSubError::Memory)?;
        let history_capacity = match options.replay {
            ReplayPolicy::None => 0,
            ReplayPolicy::Last(count) => count.get(),
        };
        let history = FixedRing::prepare(
            memory.allocator(region).map_err(PubSubError::Memory)?,
            history_capacity,
        )
        .map_err(PubSubError::Memory)?;
        Ok(Self {
            inner: HubOwner::prepare(
                memory,
                region,
                Inner {
                    state: StateGate::Regional(MetadataLock::new(State {
                        closed: false,
                        next_id: Some(u64::default()),
                        subscribers: SubscriberRegistry::Regional(subscribers),
                        history: SubscriberBuffer::Prepared(history),
                        current: None,
                    })),
                    space_changed: SpaceEvent::Ordinary(Event::new()),
                    subscription_events: None,
                    options,
                    retain_current: false,
                },
            )
            .map_err(PubSubError::Memory)?,
        })
    }

    /// Provision bounded registry, replay and all publication/subscription
    /// notification storage from the caller-selected region before execution.
    ///
    /// # Errors
    /// Returns invalid replay policy or actual region, subscription, listener, replay, and metadata backing refusal.
    pub fn new_with_memory(
        options: PubSubOptions,
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        capacity: PubSubMemoryCapacity,
    ) -> Result<Self, PubSubError> {
        let options = options.validate()?;
        let subscribers = crate::memory::FixedVector::prepare(
            memory.allocator(region).map_err(PubSubError::Memory)?,
            capacity.subscriptions,
        )
        .map_err(PubSubError::Memory)?;
        let history_capacity = match options.replay {
            ReplayPolicy::None => 0,
            ReplayPolicy::Last(count) => count.get(),
        };
        let history = FixedRing::prepare(
            memory.allocator(region).map_err(PubSubError::Memory)?,
            history_capacity,
        )
        .map_err(PubSubError::Memory)?;
        let subscription_events = memory
            .slots(region, capacity.subscriptions, |_| {
                prepared_notification::Event::prepare(
                    memory,
                    region,
                    capacity.take_waiters_per_subscription,
                )
            })
            .map_err(PubSubError::Memory)?;
        let space_changed =
            prepared_notification::Event::prepare(memory, region, capacity.publication_waiters)
                .map_err(PubSubError::Memory)?;
        Ok(Self {
            inner: HubOwner::prepare(
                memory,
                region,
                Inner {
                    state: StateGate::Regional(MetadataLock::new(State {
                        closed: false,
                        next_id: Some(u64::default()),
                        subscribers: SubscriberRegistry::Regional(subscribers),
                        history: SubscriberBuffer::Prepared(history),
                        current: None,
                    })),
                    space_changed: SpaceEvent::Regional(space_changed),
                    subscription_events: Some(subscription_events),
                    options,
                    retain_current: false,
                },
            )
            .map_err(PubSubError::Memory)?,
        })
    }

    /// Create a `PubSub` through the declared Effect and environment capabilities.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + Sync + 'static`.
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `options` (`PubSubOptions`): Caller-selected bounds and behavior for this operation.
    ///
    /// # Returns
    /// Type: `Effect<Self, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn make<R: Send + Sync + 'static>(options: PubSubOptions) -> Effect<Self, PubSubError, R> {
        effect_try_sync! { body: move || Self::new(options), on_error: |error| error, }
    }

    /// A fresh subscription is registered on each execution. Replay history
    /// and registration are read under the same gate as publication.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Returns
    /// Type: `Effect<Subscription<A>, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn subscribe<R: Send + Sync + 'static>(&self) -> Effect<Subscription<A>, PubSubError, R> {
        let hub = match self.try_clone() {
            Ok(hub) => hub,
            Err(error) => return crate::effect_fail! {error: PubSubError::Memory(error),},
        };
        Effect::ready(move |_, _| match hub.subscribe_now() {
            Ok(subscription) => Exit::Success(subscription),
            Err(error) => Exit::Fail(error),
        })
    }

    /// Register a subscriber owned by the supplied scope.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `scope` (`&Scope<PubSubError>`): Owner that joins child work and releases resources at close.
    ///
    /// # Returns
    /// Type: `Effect<ResourceValue<Subscription<A>>, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn subscribe_scoped<R: Send + Sync + 'static>(
        &self,
        scope: &Scope<PubSubError>,
        storage: &crate::EffectConstruction<R, PubSubError>,
        cleanup: &crate::PreparedCleanupConfig<PubSubError>,
        subscriptions: &PubSubSubscriptionStorage<A>,
    ) -> Effect<ResourceValue<Subscription<A>>, PubSubError, R> {
        let acquire = self.subscribe_with_storage(storage, subscriptions);
        crate::effect_scope_acquire! {future;storage: storage,cleanup: cleanup,scope: scope,
            acquire: acquire,
            release: |subscription,_,_,_| {
                subscription.close_now();
                drop(subscription);
                std::future::ready(Exit::Success(()))
            },
        }
    }

    /// Provision exactly the caller's simultaneous subscription count, with the
    /// hub's existing per-subscriber capacity. No subscriber ID is consumed.
    ///
    /// # Errors
    /// Returns actual subscription buffer, frame, listener, or regional ownership admission refusal.
    pub fn prepare_subscriptions(
        &self,
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        subscriptions: usize,
    ) -> Result<PubSubSubscriptionStorage<A>, crate::memory::MemoryError> {
        let capacity = self.inner.options.capacity.get();
        let buffers = memory.slots(region, subscriptions, |_| {
            FixedRing::prepare(memory.allocator(region)?, capacity)
        })?;
        Ok(PubSubSubscriptionStorage {
            hub: self.inner.try_clone()?,
            buffers: SubscriptionBufferPool::Ring(buffers),
        })
    }

    /// Provision notification and retirement scratch for simultaneous publishers.
    /// Subscriber scratch and retained payload cells have independent physical
    /// capacities, separate from logical overflow policy and publisher count.
    ///
    /// # Errors
    /// Returns actual publication scratch, displaced-value, notification, payload, or region backing refusal.
    pub fn prepare_publications(
        &self,
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        capacity: PubSubPublicationCapacity,
    ) -> Result<PubSubPublicationStorage<A>, crate::memory::MemoryError> {
        PubSubPublicationMemory::prepare(memory, region, capacity)?.bind(self)
    }

    /// Binds caller-funded delivery buffers to this hub.
    pub(crate) fn bind_subscriptions(
        &self,
        buffers: &crate::memory::SlotPool<
            'static,
            crate::memory::FixedVector<'static, PubSubValue<A>>,
        >,
    ) -> Result<PubSubSubscriptionStorage<A>, crate::memory::MemoryError> {
        Ok(PubSubSubscriptionStorage {
            hub: self.inner.try_clone()?,
            buffers: SubscriptionBufferPool::Vector(buffers.try_clone()?),
        })
    }
    /// Reports the exact metadata frame layout for one subscription.
    pub(crate) const fn subscription_layout() -> std::alloc::Layout {
        std::alloc::Layout::new::<SubscriptionInner<A>>()
    }

    /// Builds a subscription effect with explicit metadata and delivery storage.
    pub(crate) fn subscribe_with_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
        subscriptions: &PubSubSubscriptionStorage<A>,
    ) -> Effect<Subscription<A>, PubSubError, R> {
        let metadata = match storage.recipes.try_clone() {
            Ok(pool) => pool,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let subscriptions = match subscriptions.try_clone() {
            Ok(subscriptions) => subscriptions,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let hub = match self.try_clone() {
            Ok(hub) => hub,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let on_capacity = storage.on_capacity;
        effect_try_sync! {storage: storage,body: move || {
            if !hub.inner.same_owner(&subscriptions.hub) {return Err(on_capacity(crate::memory::MemoryError::UnsupportedRunContract));}
            let metadata=metadata.reserve::<SubscriptionInner<A>>().map_err(on_capacity)?;
            let buffered=subscriptions.buffers.checkout().map_err(on_capacity)?;
            hub.subscribe_now_regional(metadata,buffered,on_capacity)
        },on_error: ::core::convert::identity,}
    }

    /// Convert one scoped subscription into a stream. A loss notification is
    /// a typed stream failure rather than a silently skipped element.
    #[must_use]
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Returns
    /// Type: `Stream<PubSubValue<A>, PubSubError, R>`.
    /// Returns a scoped stream with the declared item, error, and environment types.
    pub fn stream<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
        cleanup: &crate::PreparedCleanupConfig<PubSubError>,
        subscriptions: &PubSubSubscriptionStorage<A>,
    ) -> Stream<PubSubValue<A>, PubSubError, R> {
        let reads = match storage.try_clone() {
            Ok(reads) => reads,
            Err(error) => {
                return Stream::capacity_refused(error, storage.on_capacity);
            }
        };
        crate::stream! {pull_future;storage: storage,cleanup: cleanup,
            pull: self.subscribe_with_storage(storage,subscriptions),
            read: move |resource| {
                let selected = match reads.try_clone() {
                    Ok(selected) => selected,
                    Err(error) => return Effect::construction_refused(&reads, error),
                };
                crate::effect_future! {exit_with_context;storage: &reads,body: move |environment,native| {
                    let next = resource.with(|subscription| subscription.pull_chunk_with_storage(&selected));
                    async move { match next {
                        Ok(next) => native.run(next, environment).await,
                        Err(defect) => Exit::Die(defect),
                    }}
                },}
            },
            release: |subscription,_,_,_| {
                subscription.close_now();
                drop(subscription);
                std::future::ready(Exit::Success(()))
            },
        }
    }

    /// # Type parameters
    /// - `A`: Success or application-value type.
    ///
    /// # Returns
    /// Type: `Result<Subscription<A>, PubSubError>`.
    pub(crate) fn subscribe_now(&self) -> Result<Subscription<A>, PubSubError> {
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return Err(PubSubError::Shutdown);
        }
        state.subscribers.admit()?;
        let id = state.next_id.ok_or(PubSubError::SubscriptionIdExhausted)?;
        let inner_hub = self.inner.try_clone().map_err(PubSubError::Memory)?;
        let buffered = SubscriberBuffer::Ordinary(
            state
                .history
                .iter()
                .map(PubSubValue::try_clone)
                .collect::<Result<_, _>>()
                .map_err(PubSubError::Memory)?,
        );
        let changed = self
            .inner
            .subscription_changed()
            .map_err(PubSubError::Memory)?;
        let registered_changed = changed.try_clone().map_err(PubSubError::Memory)?;
        state.next_id = id.checked_add(NonZeroU64::MIN.get());
        state.subscribers.insert_reserved(
            id,
            Subscriber {
                buffered,
                dropped: usize::default(),
                changed: registered_changed,
            },
        );
        let subscription = Subscription {
            inner: SubscriptionOwner::Ordinary(Arc::new(SubscriptionInner {
                hub: inner_hub,
                id,
                changed,
            })),
        };
        drop(state);
        Ok(subscription)
    }

    /// Admit metadata and replay backing before the subscriber ID is advanced.
    fn subscribe_now_regional(
        &self,
        metadata: crate::memory::FrameReservation<'static, SubscriptionInner<A>>,
        buffered: RegionalBuffer<A>,
        on_capacity: fn(crate::memory::MemoryError) -> PubSubError,
    ) -> Result<Subscription<A>, PubSubError> {
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        self.register_regional_locked(&mut state, metadata, buffered, on_capacity)
    }
    /// Admits event owners and replay under the gate before publishing the registration.
    fn register_regional_locked(
        &self,
        state: &mut State<A>,
        metadata: crate::memory::FrameReservation<'static, SubscriptionInner<A>>,
        mut buffered: RegionalBuffer<A>,
        on_capacity: fn(crate::memory::MemoryError) -> PubSubError,
    ) -> Result<Subscription<A>, PubSubError> {
        if state.closed {
            return Err(PubSubError::Shutdown);
        }
        state.subscribers.admit()?;
        let id = state.next_id.ok_or(PubSubError::SubscriptionIdExhausted)?;
        let inner_hub = self.inner.try_clone().map_err(PubSubError::Memory)?;
        // Complete fallible event admission before retaining replay in a lease.
        // On refusal the caller's delivery slot must still be empty for reuse.
        let changed = self
            .inner
            .subscription_changed()
            .map_err(PubSubError::Memory)?;
        let owned_changed = changed.try_clone().map_err(PubSubError::Memory)?;
        for value in state.history.iter() {
            let value = match value.try_clone() {
                Ok(value) => value,
                Err(error) => {
                    buffered.clear();
                    return Err(PubSubError::Memory(error));
                }
            };
            buffered.push_reserved(value);
        }
        let inner = SubscriptionInner {
            hub: inner_hub,
            id,
            changed: owned_changed,
        };
        let subscription = Subscription {
            inner: SubscriptionOwner::Regional {
                owner: metadata.initialize_shared(inner),
                on_capacity,
            },
        };
        state.next_id = id.checked_add(NonZeroU64::MIN.get());
        state.subscribers.insert_reserved(
            id,
            Subscriber {
                buffered: SubscriberBuffer::Regional(buffered),
                dropped: 0,
                changed,
            },
        );
        Ok(subscription)
    }

    /// Registers a prepared subscription and samples the current value under one gate.
    pub(crate) fn subscribe_current_with_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
        metadata: &crate::memory::FramePool<'static>,
        subscriptions: &PubSubSubscriptionStorage<A>,
    ) -> Effect<(PubSubValue<A>, Subscription<A>), PubSubError, R> {
        let selected = metadata
            .try_clone()
            .and_then(|metadata| {
                subscriptions
                    .try_clone()
                    .map(|subscriptions| (metadata, subscriptions))
            })
            .and_then(|(metadata, subscriptions)| {
                self.try_clone().map(|hub| (hub, metadata, subscriptions))
            });
        let (hub, metadata, subscriptions) = match selected {
            Ok(selected) => selected,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let on_capacity = storage.on_capacity;
        effect_try_sync! {storage: storage,body: move || {
            if !hub.inner.same_owner(&subscriptions.hub) { return Err(on_capacity(crate::memory::MemoryError::UnsupportedRunContract)); }
            let metadata = metadata.reserve::<SubscriptionInner<A>>().map_err(on_capacity)?;
            let buffered = subscriptions.buffers.checkout().map_err(on_capacity)?;
            let mut state = hub.inner.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.closed { return Err(PubSubError::Shutdown); }
            let current = state.current.as_ref().ok_or(PubSubError::Shutdown)?.try_clone().map_err(on_capacity)?;
            let subscription = hub.register_regional_locked(&mut state,metadata,buffered,on_capacity)?;
            drop(state);
            Ok((current,subscription))
        },on_error: ::core::convert::identity,}
    }

    /// Register an ordinary subscription and take the current value under the same gate.
    pub(crate) fn subscribe_current_now(
        &self,
    ) -> Result<(PubSubValue<A>, Subscription<A>), PubSubError> {
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return Err(PubSubError::Shutdown);
        }
        let current = state
            .current
            .as_ref()
            .ok_or(PubSubError::Shutdown)?
            .try_clone()
            .map_err(PubSubError::Memory)?;
        state.subscribers.admit()?;
        let id = state.next_id.ok_or(PubSubError::SubscriptionIdExhausted)?;
        let inner_hub = self.inner.try_clone().map_err(PubSubError::Memory)?;
        let changed = self
            .inner
            .subscription_changed()
            .map_err(PubSubError::Memory)?;
        let registered_changed = changed.try_clone().map_err(PubSubError::Memory)?;
        state.next_id = id.checked_add(NonZeroU64::MIN.get());
        state.subscribers.insert_reserved(
            id,
            Subscriber {
                buffered: SubscriberBuffer::default(),
                dropped: usize::default(),
                changed: registered_changed,
            },
        );
        let subscription = Subscription {
            inner: SubscriptionOwner::Ordinary(Arc::new(SubscriptionInner {
                hub: inner_hub,
                id,
                changed,
            })),
        };
        drop(state);
        Ok((current, subscription))
    }

    /// # Type parameters
    /// - `A`: Success or application-value type.
    ///
    /// # Returns
    /// Type: `Result<PubSubValue<A>, PubSubError>`.
    pub(crate) fn current(&self) -> Result<PubSubValue<A>, PubSubError> {
        let state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return Err(PubSubError::Shutdown);
        }
        state
            .current
            .as_ref()
            .ok_or(PubSubError::Shutdown)?
            .try_clone()
            .map_err(PubSubError::Memory)
    }

    /// Consume one owned value on the first started execution. Re-running the
    /// recipe reports a typed consumed-value error instead of cloning payloads.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `value` (`A`): Value read, transformed, encoded, or stored by this operation.
    ///
    /// # Returns
    /// Type: `Effect<PublishReport, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn publish<R: Send + Sync + 'static>(
        &self,
        value: A,
    ) -> Effect<PublishReport, PubSubError, R> {
        let value = Mutex::new(Some(value));
        self.publish_candidate(
            move || {
                value
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take()
                    .ok_or(PubSubError::PublishValueConsumed)
            },
            None,
        )
    }

    /// Create one fresh owned value per execution, including after a prior run
    /// was cancelled or rejected. The factory runs once per started execution.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `factory` (`impl Fn() -> A + Send + Sync + 'static`): Factory invoked to create fresh data for an execution.
    ///
    /// # Returns
    /// Type: `Effect<PublishReport, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn publish_with<R: Send + Sync + 'static>(
        &self,
        factory: impl Fn() -> A + Send + Sync + 'static,
    ) -> Effect<PublishReport, PubSubError, R> {
        self.publish_candidate(move || Ok(factory()), None)
    }

    /// Commit related state while publication is admitted and before any
    /// subscriber can observe the value. The callback must not reenter this hub.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `value` (`A`): Value read, transformed, encoded, or stored by this operation.
    /// - `commit` (`impl Fn(&A) + Send + Sync + 'static`): The commit supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<PublishReport, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub(crate) fn publish_with_commit<R: Send + Sync + 'static>(
        &self,
        value: A,
        commit: impl Fn(&A) + Send + Sync + 'static,
    ) -> Effect<PublishReport, PubSubError, R> {
        let value = Mutex::new(Some(value));
        self.publish_candidate(
            move || {
                value
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take()
                    .ok_or(PubSubError::PublishValueConsumed)
            },
            Some(CommitHook::Ordinary(Arc::new(move |value| {
                commit(value);
                true
            }))),
        )
    }

    /// Use a trusted metadata-only guard after deciding capacity and before publication.
    ///
    /// False rejects without appending or replacing current state. The guard runs under
    /// the channel gate and must not invoke application callbacks, await or reenter the
    /// channel; notification and discarded-value destruction happen after unlocking.
    pub(crate) fn publish_with_guard<R: Send + Sync + 'static>(
        &self,
        value: A,
        guard: impl Fn(&A) -> bool + Send + Sync + 'static,
    ) -> Effect<PublishReport, PubSubError, R> {
        let value = Mutex::new(Some(value));
        self.publish_candidate(
            move || {
                value
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take()
                    .ok_or(PubSubError::PublishValueConsumed)
            },
            Some(CommitHook::Ordinary(Arc::new(guard))),
        )
    }
    ///
    /// # Type parameters
    /// - `R`: Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `factory` (`impl Fn() -> Result<A, PubSubError> + Send + Sync + 'static`): Factory invoked to create fresh data for an execution.
    /// - `commit` (`Option<CommitHook<A>>`): The commit supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<PublishReport, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn publish_candidate<R: Send + Sync + 'static>(
        &self,
        factory: impl Fn() -> Result<A, PubSubError> + Send + Sync + 'static,
        commit: Option<CommitHook<A>>,
    ) -> Effect<PublishReport, PubSubError, R> {
        let hub = match self.try_clone() {
            Ok(hub) => hub,
            Err(error) => return crate::effect_fail! {error: PubSubError::Memory(error),},
        };
        Effect::new(move |_, context, finish| {
            let hub = match hub.try_clone() {
                Ok(hub) => hub,
                Err(error) => {
                    return runtime::finish(finish, Exit::Fail(PubSubError::Memory(error)));
                }
            };
            let commit = match commit.as_ref().map(CommitHook::try_clone).transpose() {
                Ok(commit) => commit,
                Err(error) => {
                    return runtime::finish(finish, Exit::Fail(PubSubError::Memory(error)));
                }
            };
            let value = match catch_unwind(AssertUnwindSafe(&factory)) {
                Ok(Ok(value)) => PubSubValue::ordinary(value),
                Ok(Err(error)) => return runtime::finish(finish, Exit::Fail(error)),
                Err(panic) => return runtime::finish(finish, Exit::Die(Defect::from_panic(panic))),
            };
            let cancellation_masked = context.cancellation_is_masked();
            Step::suspended(Box::pin(async move {
                let outcome = AssertUnwindSafe(hub.inner.publish(
                    value,
                    context.cancellation,
                    commit,
                    None,
                    cancellation_masked,
                ))
                .catch_unwind()
                .await
                .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                runtime::finish(finish, outcome)
            }))
        })
    }

    /// Publish one owned value using caller-selected recipe/future and scratch
    /// storage. A refused scratch lease does not consume the one-shot value.
    pub fn publish_with_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
        publication: &PubSubPublicationStorage<A>,
        value: A,
    ) -> Effect<PublishReport, PubSubError, R> {
        let value = MetadataLock::new(Some(value));
        self.publish_candidate_with_storage(
            storage,
            publication,
            move || value.lock().take().ok_or(PubSubError::PublishValueConsumed),
            None,
        )
    }
    /// Create one value only after the publication work buffers are admitted.
    pub fn publish_factory_with_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
        publication: &PubSubPublicationStorage<A>,
        factory: impl Fn() -> A + Send + Sync + 'static,
    ) -> Effect<PublishReport, PubSubError, R> {
        self.publish_candidate_with_storage(storage, publication, move || Ok(factory()), None)
    }
    /// Publishes an owned value and runs the commit callback during successful commitment.
    pub(crate) fn publish_with_commit_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
        publication: &PubSubPublicationStorage<A>,
        value: A,
        commit: impl Fn(&A) + Send + Sync + 'static,
    ) -> Effect<PublishReport, PubSubError, R> {
        self.publish_with_guard_storage(storage, publication, value, move |value| {
            commit(value);
            true
        })
    }
    /// Publishes an owned value only if its prepared commit guard accepts it.
    pub(crate) fn publish_with_guard_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
        publication: &PubSubPublicationStorage<A>,
        value: A,
        guard: impl Fn(&A) -> bool + Send + Sync + 'static,
    ) -> Effect<PublishReport, PubSubError, R> {
        let commit = match CommitHook::prepare(storage, guard) {
            Ok(commit) => commit,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let value = MetadataLock::new(Some(value));
        self.publish_candidate_with_storage(
            storage,
            publication,
            move || value.lock().take().ok_or(PubSubError::PublishValueConsumed),
            Some(commit),
        )
    }
    /// Admits regional scratch and payload ownership before evaluating a publication factory.
    fn publish_candidate_with_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
        publication: &PubSubPublicationStorage<A>,
        factory: impl Fn() -> Result<A, PubSubError> + Send + Sync + 'static,
        commit: Option<CommitHook<A>>,
    ) -> Effect<PublishReport, PubSubError, R> {
        let publication = match publication.try_clone() {
            Ok(publication) => publication,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let hub = match self.try_clone() {
            Ok(hub) => hub,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        crate::effect_future! {exit_with_context;storage: storage,body: move |_,native| {
            let candidate = (|| {
                let cancellation_masked = native.cancellation_is_masked().map_err(PubSubError::Memory)?;
                let commit = commit.as_ref().map(CommitHook::try_clone).transpose().map_err(PubSubError::Memory)?;
                let cancellation = native.cancellation().and_then(crate::Cancellation::try_clone).map_err(PubSubError::Memory)?;
                let hub = hub.try_clone().map_err(PubSubError::Memory)?;
                let candidate = publication.candidate(&hub.inner, &factory)?;
                Ok::<_, PubSubError>((hub, cancellation, commit, candidate, cancellation_masked))
            })();
            async move {match candidate {
                Ok((hub,cancellation,commit,(value,buffers),cancellation_masked))=>hub.inner.publish(value,cancellation,commit,Some(buffers),cancellation_masked).await,
                Err(error)=>Exit::Fail(error),
            }}
        },}.with_empty_cleanup()
    }

    /// Prepare cleanup work storage before shutdown can commit the closed flag.
    ///
    /// # Errors
    /// Returns actual shutdown scratch, notification, displaced-value, or regional ownership admission refusal.
    pub fn prepare_shutdown(
        &self,
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        capacity: PubSubShutdownCapacity,
    ) -> Result<PubSubShutdownStorage<A>, crate::memory::MemoryError> {
        PubSubShutdownMemory::prepare(memory, region, capacity)?.bind(self)
    }
    /// Close through explicitly funded recipe and cleanup work storage.
    /// Shut down the hub using caller-provisioned notification and retirement storage.
    pub fn shutdown_with_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
        cleanup: &PubSubShutdownStorage<A>,
        mode: PubSubShutdown,
    ) -> Effect<bool, PubSubError, R> {
        let cleanup = match cleanup.try_clone() {
            Ok(cleanup) => cleanup,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let hub = match self.try_clone() {
            Ok(hub) => hub,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        effect_try_sync! {storage: storage,body: move || {
            cleanup.close(&hub.inner, mode)
        },on_error: ::core::convert::identity,}
    }

    /// Drain allows existing subscriber buffers to be read; discard removes
    /// them. Both reject new publications/subscriptions and wake pending work.
    /// The first shutdown policy wins; later calls return false.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + Sync + 'static`.
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `mode` (`PubSubShutdown`): Selected behavior for this operation.
    ///
    /// # Returns
    /// Type: `Effect<bool, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn shutdown<R: Send + Sync + 'static>(
        &self,
        mode: PubSubShutdown,
    ) -> Effect<bool, PubSubError, R> {
        let hub = match self.try_clone() {
            Ok(hub) => hub,
            Err(error) => return crate::effect_fail! {error: PubSubError::Memory(error),},
        };
        Effect::ready(move |_, _| match hub.inner.shutdown_now(mode, None) {
            Ok(changed) => Exit::Success(changed),
            Err(error) => Exit::Fail(error),
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// The state reported when publication closes and subscribers settle.
pub enum PubSubShutdown {
    /// Stop admission and wait for already accepted work.
    Drain,
    /// Drop the selected value under the configured overflow policy.
    Discard,
}

/// Variants of publish attempt used by pub sub.
///
/// # Type parameters
/// - `A`: Application value type.
enum PublishAttempt<A> {
    /// The publication must retry after subscriber space changes.
    Wait(/** Retained scratch buffers available for a retry. */ Option<PublicationBuffers<A>>),
    /// Publication committed, with retired values and pending observer events.
    Complete(
        /** Delivery and drop counts for this publication. */ PublishReport,
        /** Removed values awaiting retirement outside the gate. */ ScratchValues<PubSubValue<A>>,
        /** Observer notifications pending delivery outside the gate. */
        ScratchValues<Notification<A>>,
    ),
    /// The attempt failed before delivering the candidate.
    Failed(/** Typed refusal for the publication attempt. */ PubSubError),
}

impl<A: Send + Sync + 'static> Inner<A> {
    /// Commits closure and retires buffered state outside the gate according to the shutdown mode.
    fn shutdown_now(
        &self,
        mode: PubSubShutdown,
        buffers: Option<ShutdownBuffers<A>>,
    ) -> Result<bool, PubSubError> {
        let (discarded, notifications) = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.closed {
                return Ok(false);
            }
            if buffers.is_none() && self.subscription_events.is_some() {
                return Err(PubSubError::Memory(
                    crate::memory::MemoryError::MissingRuntimeStorage,
                ));
            }
            let mut retired = state
                .history
                .len()
                .checked_add(usize::from(state.current.is_some()))
                .ok_or(PubSubError::Memory(
                    crate::memory::MemoryError::ArithmeticOverflow,
                ))?;
            if matches!(mode, PubSubShutdown::Discard) {
                for subscriber in state.subscribers.values() {
                    retired = retired.checked_add(subscriber.buffered.len()).ok_or(
                        PubSubError::Memory(crate::memory::MemoryError::ArithmeticOverflow),
                    )?;
                }
            }
            let ShutdownBuffers {
                mut discarded,
                mut notifications,
            } = match buffers {
                Some(buffers) => buffers,
                None => ShutdownBuffers {
                    discarded: ScratchValues::Ordinary(Vec::with_capacity(retired)),
                    notifications: ScratchValues::Ordinary(Vec::with_capacity(
                        state.subscribers.len(),
                    )),
                },
            };
            if notifications
                .limit()
                .is_some_and(|limit| limit < state.subscribers.len())
                || discarded.limit().is_some_and(|limit| limit < retired)
            {
                return Err(PubSubError::Memory(crate::memory::MemoryError::NoSlot));
            }
            for subscriber in state.subscribers.values() {
                notifications.push(Notification {
                    changed: subscriber
                        .changed
                        .try_clone()
                        .map_err(PubSubError::Memory)?,
                    marker: std::marker::PhantomData,
                });
            }
            // Every fallible operation is complete before the closed flag or
            // any retained value is changed. User values drop after unlocking.
            state.closed = true;
            while let Some(value) = state.history.pop_front() {
                discarded.push(value);
            }
            discarded.extend_option(state.current.take());
            if matches!(mode, PubSubShutdown::Discard) {
                for subscriber in state.subscribers.values_mut() {
                    while let Some(value) = subscriber.buffered.pop_front() {
                        discarded.push(value);
                    }
                }
            }
            (discarded, notifications)
        };
        self.space_changed.notify_all();
        for notification in notifications {
            notification.notify_all();
        }
        drop(discarded);
        Ok(true)
    }
    /// Creates a native subscription event or checks out prepared event backing.
    fn subscription_changed(&self) -> Result<SubscriptionChanged, crate::memory::MemoryError> {
        self.subscription_events.as_ref().map_or_else(
            || Ok(SubscriptionChanged::Ordinary(Arc::new(Event::new()))),
            |events| {
                events
                    .checkout()
                    .map(|event| SubscriptionChanged::Regional(event.share()))
            },
        )
    }
    /// Reserves destination capacity before subscriber buffers or replay history are mutated.
    fn admit_publication_destinations(
        &self,
        state: &mut State<A>,
    ) -> Result<(), crate::memory::MemoryError> {
        for subscriber in state.subscribers.values_mut() {
            if subscriber.buffered.len() < self.options.capacity.get()
                && let Err(error) = subscriber.buffered.try_reserve_insert()
            {
                return Err(error);
            }
        }
        if matches!(self.options.replay, ReplayPolicy::Last(limit) if state.history.len() < limit.get())
            && let Err(error) = state.history.try_reserve_insert()
        {
            return Err(error);
        }
        Ok(())
    }

    /// Separates replay and snapshot owners from the admitted delivery owners.
    fn take_retained_publication(
        &self,
        recipients: &mut ScratchValues<PubSubValue<A>>,
        deliveries: usize,
    ) -> Result<RetainedPublication<A>, crate::memory::MemoryError> {
        let history_value = if matches!(self.options.replay, ReplayPolicy::Last(_)) {
            Some(
                recipients
                    .pop()
                    .ok_or(crate::memory::MemoryError::UnsupportedRunContract)?,
            )
        } else {
            None
        };
        let current_value = if self.retain_current {
            Some(
                recipients
                    .pop()
                    .ok_or(crate::memory::MemoryError::UnsupportedRunContract)?,
            )
        } else {
            None
        };
        if recipients.len() != deliveries {
            return Err(crate::memory::MemoryError::UnsupportedRunContract);
        }
        Ok((history_value, current_value))
    }

    /// Calculates ordinary scratch demand from live recipients and potential evictions.
    fn ordinary_publication_buffers(
        &self,
        state: &State<A>,
        retired: usize,
        full: usize,
    ) -> Result<PublicationBuffers<A>, crate::memory::MemoryError> {
        let discarded = usize::from(matches!(self.options.overflow, PubSubOverflow::DropOldest))
            * full
            + usize::from(
                matches!(self.options.replay, ReplayPolicy::Last(limit) if state.history.len() == limit.get()),
            )
            + usize::from(self.retain_current && state.current.is_some());
        PublicationBuffers::try_ordinary(state.subscribers.len(), retired, discarded)
    }

    /// Checks that explicit scratch can cover all delivery and retirement work under the gate.
    fn publication_retirement_limit(
        &self,
        state: &State<A>,
        buffers: Option<&PublicationBuffers<A>>,
    ) -> Result<usize, PubSubError> {
        // A regional subscriber can never select heap scratch implicitly.
        // Both leases were acquired outside this commit gate.
        if buffers.is_none()
            && (self.subscription_events.is_some()
                || state
                    .subscribers
                    .values()
                    .any(|subscriber| matches!(subscriber.buffered, SubscriberBuffer::Regional(_))))
        {
            return Err(PubSubError::Memory(
                crate::memory::MemoryError::MissingRuntimeStorage,
            ));
        }
        let Some(retired) = state.subscribers.len().checked_add(2) else {
            return Err(PubSubError::Memory(
                crate::memory::MemoryError::ArithmeticOverflow,
            ));
        };
        if buffers.as_ref().is_some_and(|buffers| {
            buffers
                .notifications
                .limit()
                .is_some_and(|limit| limit < state.subscribers.len())
                || buffers
                    .discarded
                    .limit()
                    .is_some_and(|limit| limit < retired)
                || buffers
                    .recipients
                    .limit()
                    .is_some_and(|limit| limit < retired)
        }) {
            return Err(PubSubError::Memory(crate::memory::MemoryError::NoSlot));
        }
        Ok(retired)
    }

    /// Commits admitted delivery owners and collects displaced values for deferred retirement.
    fn commit_publication(
        &self,
        state: &mut State<A>,
        buffers: PublicationBuffers<A>,
        retained: RetainedPublication<A>,
        full: usize,
    ) -> PublishAttempt<A> {
        let PublicationBuffers {
            recipients,
            mut discarded,
            notifications,
        } = buffers;
        let (history_value, current_value) = retained;
        for subscriber in state.subscribers.values_mut() {
            if subscriber.buffered.len() == self.options.capacity.get() {
                subscriber.dropped += NonZeroUsize::MIN.get();
                if matches!(self.options.overflow, PubSubOverflow::DropOldest) {
                    discarded.extend_option(subscriber.buffered.pop_front());
                }
            }
        }
        // The preflight counted every non-full destination, plus every
        // DropOldest destination. The loop above opens exactly those slots.
        // Under this same gate the zip therefore has precisely `deliveries`
        // pairs, each containing its already-admitted payload owner.
        let destinations = state
            .subscribers
            .values_mut()
            .filter(|subscriber| subscriber.buffered.len() < self.options.capacity.get());
        let mut delivered = 0;
        for (subscriber, value) in destinations.zip(recipients) {
            subscriber.buffered.push_back(value);
            delivered += 1;
        }
        if let (ReplayPolicy::Last(limit), Some(value)) = (self.options.replay, history_value) {
            if state.history.len() == limit.get() {
                discarded.extend_option(state.history.pop_front());
            }
            state.history.push_back(value);
        }
        if let Some(value) = current_value {
            discarded.extend_option(state.current.replace(value));
        }
        PublishAttempt::Complete(
            PublishReport {
                delivered,
                dropped: full,
            },
            discarded,
            notifications,
        )
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `value` (`PubSubValue<A>`): Value read, transformed, encoded, or stored by this operation.
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    /// - `commit` (`Option<CommitHook<A>>`): The commit supplied to this operation.
    ///
    /// # Returns
    /// Type: `Exit<PublishReport, PubSubError>`.
    /// Returns `Exit<PublishReport, PubSubError>`.
    fn publish_locked(
        &self,
        state: &mut State<A>,
        value: &PubSubValue<A>,
        commit: Option<&CommitHook<A>>,
        buffers: Option<PublicationBuffers<A>>,
    ) -> PublishAttempt<A> {
        let retired = match self.publication_retirement_limit(state, buffers.as_ref()) {
            Ok(retired) => retired,
            Err(error) => return PublishAttempt::Failed(error),
        };
        let full = state
            .subscribers
            .values()
            .filter(|subscriber| subscriber.buffered.len() == self.options.capacity.get())
            .count();
        if full > usize::default() && matches!(self.options.overflow, PubSubOverflow::Backpressure)
        {
            PublishAttempt::Wait(buffers)
        } else if state.subscribers.values().any(|subscriber| {
            subscriber.buffered.len() == self.options.capacity.get()
                && subscriber.dropped == usize::MAX
        }) {
            PublishAttempt::Failed(PubSubError::LagCountOverflow)
        } else {
            let PublicationBuffers {
                mut recipients,
                discarded,
                mut notifications,
            } = match buffers {
                Some(buffers) => buffers,
                None => match self.ordinary_publication_buffers(state, retired, full) {
                    Ok(buffers) => buffers,
                    Err(error) => return PublishAttempt::Failed(PubSubError::Memory(error)),
                },
            };
            for subscriber in state.subscribers.values() {
                let changed = match subscriber.changed.try_clone() {
                    Ok(changed) => changed,
                    Err(error) => return PublishAttempt::Failed(PubSubError::Memory(error)),
                };
                notifications.push(Notification {
                    changed,
                    marker: std::marker::PhantomData,
                });
            }
            let deliveries = match self.options.overflow {
                PubSubOverflow::DropNewest => state.subscribers.len() - full,
                PubSubOverflow::DropOldest | PubSubOverflow::Backpressure => {
                    state.subscribers.len()
                }
            };
            let shares = deliveries
                + usize::from(matches!(self.options.replay, ReplayPolicy::Last(_)))
                + usize::from(self.retain_current);
            for _ in 0..shares {
                match value.try_clone() {
                    Ok(value) => recipients.push(value),
                    Err(error) => return PublishAttempt::Failed(PubSubError::Memory(error)),
                }
            }
            // Select history/current owners and validate the complete delivery
            // batch before invoking a commit hook or touching public state.
            let (history_value, current_value) =
                match self.take_retained_publication(&mut recipients, deliveries) {
                    Ok(retained) => retained,
                    Err(error) => return PublishAttempt::Failed(PubSubError::Memory(error)),
                };
            if let Err(error) = self.admit_publication_destinations(state) {
                return PublishAttempt::Failed(PubSubError::Memory(error));
            }
            if commit.is_some_and(|commit| !commit.call(value)) {
                notifications.clear();
                recipients.clear();
                return PublishAttempt::Complete(
                    PublishReport {
                        delivered: 0,
                        dropped: 0,
                    },
                    discarded,
                    notifications,
                );
            }
            self.commit_publication(
                state,
                PublicationBuffers {
                    recipients,
                    discarded,
                    notifications,
                },
                (history_value, current_value),
                full,
            )
        }
    }

    /// Retries backpressured publication and signals observers after commitment.
    async fn publish(
        &self,
        value: PubSubValue<A>,
        cancellation: Cancellation,
        commit: Option<CommitHook<A>>,
        mut buffers: Option<PublicationBuffers<A>>,
        cancellation_masked: bool,
    ) -> Exit<PublishReport, PubSubError> {
        // Register a listener only after a blocked attempt. Recheck under the
        // commit gate after registration before awaiting, preventing lost wakes
        // while avoiding a native listener allocation on an immediate commit.
        let mut changed: Option<PubSubListener> = None;
        loop {
            let attempt = {
                let mut state = self
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if !cancellation_masked && cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                if state.closed {
                    return Exit::Fail(PubSubError::Shutdown);
                }
                let attempt = self.publish_locked(&mut state, &value, commit.as_ref(), buffers);
                drop(state);
                attempt
            };
            match attempt {
                PublishAttempt::Wait(admission) => {
                    buffers = admission;
                    if let Some(observed) = changed.take() {
                        if cancellation_masked {
                            observed.wait().await;
                            continue;
                        }
                        let cancellation_wait = match if matches!(
                            self.space_changed,
                            SpaceEvent::Regional(_) | SpaceEvent::Leased(_)
                        ) {
                            cancellation.reserve_prepared_wait_owned()
                        } else {
                            cancellation.reserve_wait_owned()
                        } {
                            Ok(wait) => wait,
                            Err(error) => return Exit::Fail(PubSubError::Memory(error)),
                        };
                        let observed = pin!(observed.wait());
                        let cancelled = pin!(cancellation_wait.wait());
                        let _ = select(observed, cancelled).await;
                    } else {
                        changed = match self.space_changed.listen() {
                            Ok(changed) => Some(changed),
                            Err(error) => return Exit::Fail(PubSubError::Memory(error)),
                        };
                    }
                }
                PublishAttempt::Complete(report, discarded, notifications) => {
                    for changed in notifications {
                        changed.notify_all();
                    }
                    drop(discarded);
                    return Exit::Success(report);
                }
                PublishAttempt::Failed(error) => return Exit::Fail(error),
            }
        }
    }
}

/// Typed subscription inner used by pub sub.
///
/// # Type parameters
/// - `A`: Application value type.
struct SubscriptionInner<A> {
    /// Hub to which this registration belongs.
    hub: HubOwner<A>,
    /// Stable identifier used for delivery and unregistration.
    id: u64,
    /// Event retained for pending takes on this registration.
    changed: SubscriptionChanged,
}

/// Unique subscription ownership. Dropping the handle unregisters it and
/// wakes pending takers and backpressured publishers; no payload is copied.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + Sync + 'static`.
enum SubscriptionOwner<A: Send + Sync + 'static> {
    /// Uses ordinary counted ownership of the registration.
    Ordinary(/** Counted native subscription metadata. */ Arc<SubscriptionInner<A>>),
    /// Uses a prepared metadata record and its typed capacity policy.
    Regional {
        /// Frame retaining the subscription metadata.
        owner: crate::memory::SharedFrameValue<SubscriptionInner<A>>,
        /// Maps a regional owner limit into the expected subscription error.
        on_capacity: fn(crate::memory::MemoryError) -> PubSubError,
    },
}
impl<A: Send + Sync + 'static> SubscriptionOwner<A> {
    /// Retains the registration and reports a raw memory refusal.
    fn retain(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(match self {
            Self::Ordinary(owner) => Self::Ordinary(Arc::clone(owner)),
            Self::Regional { owner, on_capacity } => Self::Regional {
                owner: owner.try_clone()?,
                on_capacity: *on_capacity,
            },
        })
    }
    /// Retains the registration using its selected capacity error policy.
    fn try_clone(&self) -> Result<Self, PubSubError> {
        self.retain().map_err(|error| match self {
            Self::Ordinary(_) => PubSubError::Memory(error),
            Self::Regional { on_capacity, .. } => on_capacity(error),
        })
    }
}
impl<A: Send + Sync + 'static> std::ops::Deref for SubscriptionOwner<A> {
    /// Metadata associated with this retained subscription.
    type Target = SubscriptionInner<A>;
    /// Borrows the registration through its active ownership policy.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(owner) => owner,
            Self::Regional { owner, .. } => owner.value(),
        }
    }
}
/// Owned subscriber handle retaining its hub registration and delivery buffer.
pub struct Subscription<A: Send + Sync + 'static> {
    /// Registration backing and policy for this subscription owner.
    inner: SubscriptionOwner<A>,
}

/// A delivered value or lifecycle event observed by a subscriber.
///
/// # Type parameters
/// - `A`: Application value type.
pub enum SubscriptionEvent<A> {
    /// Deliver one application item. Contains `PubSubValue<A>`.
    Item(/** Retained owner of the delivered value. */ PubSubValue<A>),
    /// The subscriber missed values and must resnapshot. Contains `NonZeroUsize`.
    Lagged(/** Number of publications lost since the last loss report. */ NonZeroUsize),
    /// The stream has no further items.
    End,
}

impl<A: Send + Sync + 'static> Subscription<A> {
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    pub(crate) fn close_now(&self) -> bool {
        self.inner.close()
    }

    /// Transfer the owned value out when the current state permits it.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Returns
    /// Type: `Effect<SubscriptionEvent<A>, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn take<R: Send + Sync + 'static>(&self) -> Effect<SubscriptionEvent<A>, PubSubError, R> {
        let subscription = match self.inner.try_clone() {
            Ok(subscription) => subscription,
            Err(error) => return crate::effect_fail! {error: error,},
        };
        Effect::new(move |_, context, finish| {
            let subscription = match subscription.try_clone() {
                Ok(subscription) => subscription,
                Err(error) => return runtime::finish(finish, Exit::Fail(error)),
            };
            let cancellation_masked = context.cancellation_is_masked();
            Step::suspended(Box::pin(async move {
                let outcome =
                    AssertUnwindSafe(subscription.take(context.cancellation, cancellation_masked))
                        .catch_unwind()
                        .await
                        .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                runtime::finish(finish, outcome)
            }))
        })
    }

    /// Construct a receive operation with caller-funded recipe and future
    /// storage. Checked metadata/cancellation ownership precedes any dequeue.
    pub fn take_with_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
    ) -> Effect<SubscriptionEvent<A>, PubSubError, R> {
        self.receive_with_storage(storage, Exit::Success)
    }
    /// Builds a prepared take operation and maps its delivered event.
    fn receive_with_storage<B: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
        map: fn(SubscriptionEvent<A>) -> Exit<B, PubSubError>,
    ) -> Effect<B, PubSubError, R> {
        let subscription = match self.inner.retain() {
            Ok(subscription) => subscription,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let on_capacity = storage.on_capacity;
        crate::effect_future! {exit_with_context;storage: storage,body: move |_,native| {
            let admitted = (|| {
                let cancellation_masked = native.cancellation_is_masked().map_err(on_capacity)?;
                let subscription = subscription.retain().map_err(on_capacity)?;
                let cancellation = native.cancellation().and_then(crate::Cancellation::try_clone).map_err(on_capacity)?;
                Ok::<_, PubSubError>((subscription, cancellation, cancellation_masked))
            })();
            async move { match admitted {
                Ok((subscription,cancellation,cancellation_masked)) => match subscription.take(cancellation,cancellation_masked).await {
                    Exit::Success(event) => map(event),
                    Exit::Fail(error) => Exit::Fail(error),
                    Exit::Die(defect) => Exit::Die(defect),
                    Exit::Interrupted => Exit::Interrupted,
                    Exit::FinalizationFailed(details) => Exit::FinalizationFailed(details),
                },
                Err(error) => Exit::Fail(error),
            }}
        },}
    }
    /// Pull one inline payload owner using the caller's recipe/future storage.
    /// No collection allocation separates delivery from the returned chunk.
    pub fn pull_chunk_with_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
    ) -> Effect<Chunk<PubSubValue<A>>, PubSubError, R> {
        self.receive_with_storage(storage, |event| match event {
            SubscriptionEvent::Item(value) => Exit::Success(Chunk::One(value)),
            SubscriptionEvent::Lagged(dropped) => Exit::Fail(PubSubError::Lagged { dropped }),
            SubscriptionEvent::End => Exit::Success(Chunk::End),
        })
    }

    /// Receive the next bounded batch of published values.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Returns
    /// Type: `Effect<Chunk<PubSubValue<A>>, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn pull_chunk<R: Send + Sync + 'static>(
        &self,
    ) -> Effect<Chunk<PubSubValue<A>>, PubSubError, R> {
        {
            let __dsl_program = self.take();
            effect! { let event = __dsl_program.clone()?; match event {
                SubscriptionEvent::Item(value) => effect_sync! { once; body: move || Chunk::One(value), },
                SubscriptionEvent::Lagged(dropped) => {
                    crate::effect_fail! { error: PubSubError::Lagged { dropped }, }
                }
                SubscriptionEvent::End => effect_sync! { body: || Chunk::End, },
            }? }
        }
    }

    /// Construct explicit-storage unsubscription; repeated executions report
    /// false after the first successful close, sharing the same cleanup path.
    pub fn unsubscribe_with_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
    ) -> Effect<bool, PubSubError, R> {
        let subscription = match self.inner.retain() {
            Ok(subscription) => subscription,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        effect_sync! {storage: storage,body: move || subscription.close(),}
    }

    /// Remove this subscriber and release its retained delivery state.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + Sync + 'static`.
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `Effect<bool, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn unsubscribe<R: Send + Sync + 'static>(&self) -> Effect<bool, PubSubError, R> {
        let subscription = match self.inner.try_clone() {
            Ok(subscription) => subscription,
            Err(error) => return crate::effect_fail! {error: error,},
        };
        effect_sync! {body: move ||subscription.close(),}
    }
}

impl<A: Send + Sync + 'static> Drop for Subscription<A> {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if let Err(payload) = catch_unwind(AssertUnwindSafe(|| self.inner.close())) {
            crate::defect::retire_panic_payload(payload);
        }
    }
}

impl<A: Send + Sync + 'static> SubscriptionInner<A> {
    ///
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    fn close(&self) -> bool {
        let removed = self
            .hub
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .subscribers
            .remove(self.id);
        let first = removed.is_some();
        if first {
            self.changed.notify_all();
            self.hub.space_changed.notify_all();
        }
        drop(removed);
        first
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `Exit<SubscriptionEvent<A>, PubSubError>`.
    /// Returns `Exit<SubscriptionEvent<A>, PubSubError>`.
    async fn take(
        &self,
        cancellation: Cancellation,
        cancellation_masked: bool,
    ) -> Exit<SubscriptionEvent<A>, PubSubError> {
        // Ready values need no waiter slot. After first observing an empty
        // buffer, register and recheck persisted state before awaiting.
        let mut changed: Option<PubSubListener> = None;
        loop {
            if !cancellation_masked && cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let (event, freed) = {
                let mut state = self
                    .hub
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if !cancellation_masked && cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                let closed = state.closed;
                match state.subscribers.get_mut(self.id) {
                    None => (Some(SubscriptionEvent::End), false),
                    Some(subscriber) => {
                        if let Some(dropped) =
                            NonZeroUsize::new(std::mem::take(&mut subscriber.dropped))
                        {
                            (Some(SubscriptionEvent::Lagged(dropped)), false)
                        } else if let Some(value) = subscriber.buffered.pop_front() {
                            (Some(SubscriptionEvent::Item(value)), true)
                        } else if closed {
                            (Some(SubscriptionEvent::End), false)
                        } else {
                            (None, false)
                        }
                    }
                }
            };
            if let Some(event) = event {
                if freed {
                    self.hub.space_changed.notify_all();
                }
                return Exit::Success(event);
            }
            if let Some(observed) = changed.take() {
                if cancellation_masked {
                    observed.wait().await;
                    continue;
                }
                let cancellation_wait =
                    match if matches!(self.changed, SubscriptionChanged::Regional(_)) {
                        cancellation.reserve_prepared_wait_owned()
                    } else {
                        cancellation.reserve_wait_owned()
                    } {
                        Ok(wait) => wait,
                        Err(error) => return Exit::Fail(PubSubError::Memory(error)),
                    };
                let observed = pin!(observed.wait());
                let cancelled = pin!(cancellation_wait.wait());
                let _ = select(observed, cancelled).await;
            } else {
                changed = match self.changed.listen() {
                    Ok(changed) => Some(changed),
                    Err(error) => return Exit::Fail(PubSubError::Memory(error)),
                };
            }
        }
    }
}

/// Full-buffer policy for synchronous callback publication; backpressure is deliberately unavailable.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CallbackOverflow {
    /// Discard the incoming publication when subscriber capacity is full.
    DropNewest,
    /// Evict the oldest buffered publication to admit the incoming one.
    DropOldest,
}
/// How synchronous publication responds when another operation owns the channel gate.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CallbackContention {
    /// Discard the incoming value if the channel gate is already held.
    DropNewest,
    /// Return `PubSubError::Contended` when the gate cannot be acquired immediately.
    Reject,
}
/// Explicit capacity, history, overflow and gate-contention settings for [`CallbackPubSub`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CallbackPubSubOptions {
    /// Maximum retained publication capacity; must also accommodate requested replay history.
    pub capacity: NonZeroUsize,
    /// Policy when publication buffers are full; neither choice waits for consumers.
    pub overflow: CallbackOverflow,
    /// Bounded publication history supplied to new subscriptions.
    pub replay: ReplayPolicy,
    /// Immediate drop or typed rejection when another operation owns the gate.
    pub contention: CallbackContention,
}
/// Why a synchronous callback publication discarded its incoming value.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CallbackDrop {
    /// The buffer policy dropped the incoming value; retains the publication counts.
    Full(/** Delivery and drop counts after the admission attempt. */ PublishReport),
    /// The callback publication could not acquire the channel gate.
    Contended,
}
/// Immediate callback publication result, distinct from typed channel errors.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CallbackPublish {
    /// Publication committed according to the buffer policy; inspect delivery/drop counts in the report.
    Accepted(/** Delivery and drop counts from the committed operation. */ PublishReport),
    /// The incoming value was discarded due to full buffers or gate contention.
    Dropped(/** Reason why the incoming payload was discarded. */ CallbackDrop),
    /// The channel has shut down; no value was published.
    Closed,
}
/// A synchronous publication facade over the scoped [`PubSub`] engine.
///
/// [`Self::try_publish`] uses `try_lock` and never waits for backpressure or the gate.
/// It may allocate and notify observers; it is not a hard real-time or wait-free
/// primitive. Clones share the channel, while subscriptions and streams retain
/// normal scope-owned cancellation and cleanup.
pub struct CallbackPubSub<A: Send + Sync + 'static> {
    /// Hub used for synchronous publication and scoped subscriptions.
    hub: PubSub<A>,
    /// Selected result when another operation holds the gate.
    contention: CallbackContention,
}
impl<A: Send + Sync + 'static> CallbackPubSub<A> {
    ///
    /// # Errors
    /// Returns the actual memory refusal if existing regional ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            hub: self.hub.try_clone()?,
            contention: self.contention,
        })
    }
}
impl<A: Send + Sync + 'static> CallbackPubSub<A> {
    /// Create a shared callback channel; replay larger than capacity returns `InvalidReplay`.
    ///
    /// # Errors
    /// Returns invalid callback replay policy or actual hub construction refusal.
    pub fn new(options: CallbackPubSubOptions) -> Result<Self, PubSubError> {
        Ok(Self {
            hub: PubSub::new(PubSubOptions {
                capacity: options.capacity,
                overflow: match options.overflow {
                    CallbackOverflow::DropNewest => PubSubOverflow::DropNewest,
                    CallbackOverflow::DropOldest => PubSubOverflow::DropOldest,
                },
                replay: options.replay,
            })?,
            contention: options.contention,
        })
    }
    /// Construct the callback facade with the same bounded registry used by
    /// ordinary and scoped subscription entry points.
    ///
    /// # Errors
    /// Returns invalid callback replay policy or actual regional registry/replay backing refusal.
    pub fn new_with_registry(
        options: CallbackPubSubOptions,
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        max_subscribers: usize,
    ) -> Result<Self, PubSubError> {
        Ok(Self {
            hub: PubSub::new_with_registry(
                PubSubOptions {
                    capacity: options.capacity,
                    overflow: match options.overflow {
                        CallbackOverflow::DropNewest => PubSubOverflow::DropNewest,
                        CallbackOverflow::DropOldest => PubSubOverflow::DropOldest,
                    },
                    replay: options.replay,
                },
                memory,
                region,
                max_subscribers,
            )?,
            contention: options.contention,
        })
    }
    /// Prepare callback and async subscription notification storage with
    /// independent, caller-selected waiter capacities.
    ///
    /// # Errors
    /// Returns invalid callback replay policy or actual regional subscription/listener/replay backing refusal.
    pub fn new_with_memory(
        options: CallbackPubSubOptions,
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        capacity: PubSubMemoryCapacity,
    ) -> Result<Self, PubSubError> {
        Ok(Self {
            hub: PubSub::new_with_memory(
                PubSubOptions {
                    capacity: options.capacity,
                    overflow: match options.overflow {
                        CallbackOverflow::DropNewest => PubSubOverflow::DropNewest,
                        CallbackOverflow::DropOldest => PubSubOverflow::DropOldest,
                    },
                    replay: options.replay,
                },
                memory,
                region,
                capacity,
            )?,
            contention: options.contention,
        })
    }
    /// Consume one value and attempt publication immediately, without waiting for capacity.
    ///
    /// Gate contention follows the configured drop/reject policy. A closed channel
    /// returns Closed; a full-buffer drop returns its report. Waking subscribers and
    /// destroying discarded values occur outside the channel gate.
    ///
    /// # Errors
    /// Returns actual publication memory refusal or the selected contention, capacity, or shutdown policy failure.
    pub fn try_publish(&self, value: A) -> Result<CallbackPublish, PubSubError> {
        self.try_publish_inner(value, None)
    }
    /// Lease both publication buffers before entering the callback commit gate.
    ///
    /// # Errors
    /// Returns actual caller-funded publication memory refusal before the commit gate, or the selected contention/capacity/shutdown policy failure.
    pub fn try_publish_with_storage(
        &self,
        storage: &PubSubPublicationStorage<A>,
        value: A,
    ) -> Result<CallbackPublish, PubSubError> {
        self.try_publish_inner(value, Some(storage))
    }
    /// Attempts publication under the gate without waiting for contention or subscriber capacity.
    fn try_publish_inner(
        &self,
        value: A,
        storage: Option<&PubSubPublicationStorage<A>>,
    ) -> Result<CallbackPublish, PubSubError> {
        let (value, buffers) = match storage {
            Some(storage) => {
                let (value, buffers) = storage.candidate(&self.hub.inner, || Ok(value))?;
                (value, Some(buffers))
            }
            None => (PubSubValue::ordinary(value), None),
        };
        let attempt = {
            let mut state = match self.hub.inner.state.try_lock() {
                Ok(state) => state,
                Err(std::sync::TryLockError::Poisoned(error)) => error.into_inner(),
                Err(std::sync::TryLockError::WouldBlock) => {
                    return match self.contention {
                        CallbackContention::DropNewest => {
                            Ok(CallbackPublish::Dropped(CallbackDrop::Contended))
                        }
                        CallbackContention::Reject => Err(PubSubError::Contended),
                    };
                }
            };
            if state.closed {
                return Ok(CallbackPublish::Closed);
            }
            let attempt = self
                .hub
                .inner
                .publish_locked(&mut state, &value, None, buffers);
            drop(state);
            attempt
        };
        match attempt {
            PublishAttempt::Complete(report, discarded, notifications) => {
                for changed in notifications {
                    changed.notify_all();
                }
                drop(discarded);
                Ok(if report.delivered == 0 && report.dropped > 0 {
                    CallbackPublish::Dropped(CallbackDrop::Full(report))
                } else {
                    CallbackPublish::Accepted(report)
                })
            }
            PublishAttempt::Failed(error) => Err(error),
            PublishAttempt::Wait(admission) => {
                drop(admission);
                Err(PubSubError::Contended)
            }
        }
    }
    /// Prepare publication scratch for this exact channel identity.
    ///
    /// # Errors
    /// Returns actual publication scratch, notification, payload, or regional backing refusal.
    pub fn prepare_publications(
        &self,
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        capacity: PubSubPublicationCapacity,
    ) -> Result<PubSubPublicationStorage<A>, crate::memory::MemoryError> {
        self.hub.prepare_publications(memory, region, capacity)
    }
    /// Lazily register a subscription whose unsubscription is owned by scope, using the same channel history.
    pub fn subscribe_scoped<R: Send + Sync + 'static>(
        &self,
        scope: &Scope<PubSubError>,
        storage: &crate::EffectConstruction<R, PubSubError>,
        cleanup: &crate::PreparedCleanupConfig<PubSubError>,
        subscriptions: &PubSubSubscriptionStorage<A>,
    ) -> Effect<ResourceValue<Subscription<A>>, PubSubError, R> {
        self.hub
            .subscribe_scoped(scope, storage, cleanup, subscriptions)
    }
    /// Provision delivery/replay storage for this channel's own history.
    ///
    /// # Errors
    /// Returns actual subscription buffer, frame, listener, or regional backing refusal.
    pub fn prepare_subscriptions(
        &self,
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        subscriptions: usize,
    ) -> Result<PubSubSubscriptionStorage<A>, crate::memory::MemoryError> {
        self.hub
            .prepare_subscriptions(memory, region, subscriptions)
    }
    /// Each opening retains caller-selected recipe, cleanup and delivery storage.
    #[must_use]
    pub fn stream<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
        cleanup: &crate::PreparedCleanupConfig<PubSubError>,
        subscriptions: &PubSubSubscriptionStorage<A>,
    ) -> Stream<PubSubValue<A>, PubSubError, R> {
        self.hub.stream(storage, cleanup, subscriptions)
    }
    ///
    /// # Errors
    /// Returns actual shutdown scratch, notification, displaced-value, or regional backing refusal.
    pub fn prepare_shutdown(
        &self,
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        capacity: PubSubShutdownCapacity,
    ) -> Result<PubSubShutdownStorage<A>, crate::memory::MemoryError> {
        self.hub.prepare_shutdown(memory, region, capacity)
    }
    /// Shut down this subscription hub using caller-provisioned operation storage.
    pub fn shutdown_with_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, PubSubError>,
        cleanup: &PubSubShutdownStorage<A>,
        mode: PubSubShutdown,
    ) -> Effect<bool, PubSubError, R> {
        self.hub.shutdown_with_storage(storage, cleanup, mode)
    }
    /// Lazily close the channel with the supplied drain/discard policy and settle subscriber notifications.
    pub fn shutdown<R: Send + Sync + 'static>(
        &self,
        mode: PubSubShutdown,
    ) -> Effect<bool, PubSubError, R> {
        self.hub.shutdown(mode)
    }
}

#[cfg(test)]
/// Tests regional registry admission, replay, and identifier commitment.
mod registry_tests {
    use super::*;
    use crate::memory::{Bytes, MemoryPlan, Partition, RegionId};

    /// Creates the bounded memory fixture used by registry tests.
    fn memory() -> Result<crate::memory::PreparedMemory<'static>, crate::memory::MemoryError> {
        let bytes = Bytes::new(64 * 1024);
        let region = RegionId(0);
        MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .prepare()
    }
    /// Builds the fixture's channel policy for registry tests.
    fn options() -> PubSubOptions {
        PubSubOptions {
            capacity: NonZeroUsize::MIN,
            overflow: PubSubOverflow::DropNewest,
            replay: ReplayPolicy::None,
        }
    }

    #[test]
    /// Checks that a refused registration leaves the identifier reusable.
    fn regional_registry_refuses_before_id_commit_and_reuses_closed_slot()
    -> Result<(), Box<dyn std::error::Error>> {
        let memory = memory()?;
        let hub = PubSub::<u8>::new_with_registry(options(), &memory, RegionId(0), 1)?;
        let subscription = hub.subscribe_now()?;
        assert!(matches!(
            hub.subscribe_now(),
            Err(PubSubError::Memory(crate::memory::MemoryError::NoSlot))
        ));
        {
            let state = hub
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            assert_eq!(state.next_id, Some(1));
            assert_eq!(state.subscribers.len(), 1);
        }
        drop(subscription);
        let next = hub.subscribe_now()?;
        assert_eq!(next.inner.id, 1);
        assert_eq!(
            hub.inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .subscribers
                .len(),
            1
        );
        drop(next);
        assert_eq!(
            hub.inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .subscribers
                .len(),
            0
        );
        Ok(())
    }

    #[test]
    /// Checks that bounded regional history preserves replay order.
    fn regional_history_retains_replay_order_at_its_fixed_bound()
    -> Result<(), Box<dyn std::error::Error>> {
        let memory = memory()?;
        let mut options = options();
        options.capacity = NonZeroUsize::new(2).ok_or(crate::memory::MemoryError::NoSlot)?;
        options.replay =
            ReplayPolicy::Last(NonZeroUsize::new(2).ok_or(crate::memory::MemoryError::NoSlot)?);
        let hub = PubSub::<u8>::new_with_registry(options, &memory, RegionId(0), 1)?;
        let publication = hub.prepare_publications(
            &memory,
            RegionId(0),
            PubSubPublicationCapacity {
                publishers: 1,
                subscribers: 1,
                retained_values: 2,
            },
        )?;
        for value in [1, 2, 3] {
            let buffers = publication.reserve(&hub.inner)?;
            let attempt = {
                let mut state = hub
                    .inner
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                hub.inner.publish_locked(
                    &mut state,
                    &PubSubValue::ordinary(value),
                    None,
                    Some(buffers),
                )
            };
            assert!(matches!(attempt, PublishAttempt::Complete(_, _, _)));
            drop(attempt);
        }
        let subscription = hub.subscribe_now()?;
        let state = hub
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        assert!(matches!(state.history, SubscriberBuffer::Prepared(_)));
        assert_eq!(state.history.len(), 2);
        let subscriber = state
            .subscribers
            .values()
            .next()
            .ok_or(crate::memory::MemoryError::NoSlot)?;
        let mut replay = subscriber.buffered.iter();
        assert_eq!(replay.next().map(|value| **value), Some(2));
        assert_eq!(replay.next().map(|value| **value), Some(3));
        assert!(replay.next().is_none());
        drop(replay);
        drop(state);
        drop(subscription);
        Ok(())
    }

    #[test]
    /// Checks that zero slots refuse without advancing the subscription identifier.
    fn zero_registry_capacity_is_typed_refusal_without_id_consumption()
    -> Result<(), Box<dyn std::error::Error>> {
        let memory = memory()?;
        let hub = PubSub::<u8>::new_with_registry(options(), &memory, RegionId(0), 0)?;
        assert!(matches!(
            hub.subscribe_now(),
            Err(PubSubError::Memory(crate::memory::MemoryError::NoSlot))
        ));
        assert_eq!(
            hub.inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .next_id,
            Some(0)
        );
        Ok(())
    }
}

#[cfg(test)]
/// Exercises notification order and wake delivery.
mod notification_tests;

#[cfg(test)]
/// Exercises shared payload ownership and retirement.
mod payload_tests;

#[cfg(test)]
/// Exercises closure, buffered delivery, and cleanup.
mod shutdown_tests;

#[cfg(test)]
/// Exercises ordinary and regional hub ownership.
mod ownership_tests;

#[cfg(test)]
/// Exercises service-backed publication and subscription.
mod service_tests;
