//! Startup-allocated retention owned by the actual connection and child futures.
//! Rust future destruction is the boundary tracked here, not external settlement.
use crate::Reply;
use effect::{
    LeasedRunResult, PreparedPayloadLink, PreparedPayloadPool, PreparedPayloadReservation,
    PreparedPayloadView,
    memory::{
        Admission, AdmissionBundle, CapacityUnit, FixedVector, FramePool, FrameReservation,
        MemoryError, PreparedMemory, RegionAllocator, RegionId, RegionalOwner, SharedSlot,
        SlotLease, SlotPool,
    },
};
use std::{
    future::Future,
    ops::Deref,
    pin::Pin,
    sync::{Arc, Mutex},
    task::{Context, Poll},
};

/// Leased endpoint result that retains its request origin through retirement.
type Guard<E, R> = LeasedRunResult<(), Reply<E, R>, E>;
/// Shared connection-owned slot for a request's retained result.
type RequestSlot<E, R> = SharedSlot<'static, Mutex<Option<Guard<E, R>>>>;
/// Wakes connection-capacity waiters after the matching slot owner drops.
struct WakeOnDrop(
    /// Shared notification slot used to wake a capacity waiter.
    SharedSlot<'static, futures_util::task::AtomicWaker>,
);
impl Drop for WakeOnDrop {
    /// Signal that dropping this owner may have made a connection slot reusable.
    fn drop(&mut self) {
        self.0.wake();
    }
}
/// Counted reference to a physical connection record.
type ConnectionSlot<E, R> = SharedSlot<'static, ConnectionRecord<E, R>>;
/// Counted connection owner with final-slot retirement logic.
type RetiringConnectionSlot<E, R> =
    std::mem::DropGuard<ConnectionSlot<E, R>, fn(ConnectionSlot<E, R>)>;

/// Return the physical slot and then its admission claim when the final reference retires.
fn retire_group_slot<E: Send + 'static, R: Send + Sync + 'static>(slot: ConnectionSlot<E, R>) {
    if let Some(mut slot) = slot.into_last() {
        let quota = slot
            .quota
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(|| drop(slot));
        failures.capture(|| drop(quota));
        failures.finish();
    }
}
// The mandatory slot guard drops before WakeOnDrop, including on unwind.
/// Retains the physical connection and signals availability after release.
struct Group<E: Send + 'static, R: Send + Sync + 'static> {
    /// Connection record and its mandatory retirement callback.
    slot: RetiringConnectionSlot<E, R>,
    /// Capacity wake owner dropped after the slot, including during unwind.
    wake: WakeOnDrop,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Group<E, R> {
    /// Retain both the connection slot and the wake owner before publishing a clone.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        let slot = self.slot.try_clone()?;
        let wake = self.wake.0.try_clone()?;
        Ok(Self {
            slot: std::mem::DropGuard::new(slot, retire_group_slot::<E, R>),
            wake: WakeOnDrop(wake),
        })
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Deref for Group<E, R> {
    /// Prepared record shared by every owner in this connection.
    type Target = ConnectionRecord<E, R>;
    /// Borrow the retained connection record.
    fn deref(&self) -> &Self::Target {
        &self.slot
    }
}
#[derive(Clone, Copy)]
/// Prepared capacity or provider refusal retained as a connection terminal condition.
pub enum ConnectionRefusal {
    /// Prepared memory or ownership capacity was refused.
    Memory(
        /// Prepared allocation or owner retention error.
        MemoryError,
    ),
    /// Selected prepared task provider refused native work.
    Provider(
        /// Reason the native provider refused the task.
        effect::prepared_provider::ProviderRefusal,
    ),
}
/// Mutable lifecycle, timing, and admitted-work state of one connection.
struct ConnectionState<E: Send + 'static, R: Send + Sync + 'static> {
    /// Whether new native child and request admission has stopped.
    closed: bool,
    /// Whether a finalizer is currently draining retained request records.
    draining: bool,
    /// Number of guards held by the connection future and its active children.
    active: usize,
    /// Number of admitted request slots whose retention handles are still pending.
    pending: usize,
    /// First recorded refusal that stopped admission.
    refusal: Option<ConnectionRefusal>,
    /// Time at which the native socket was accepted.
    accepted_at: Option<tokio::time::Instant>,
    /// Last observed activity within the configured idle window.
    last_activity: Option<tokio::time::Instant>,
    /// Initially observed request head, retained for first-head deadline checks.
    first_head: Option<tokio::time::Instant>,
    /// Bounded list of request-result slots held until release or connection draining.
    records: FixedVector<'static, RequestSlot<E, R>>,
}
/// Startup-backed record retained by the connection and all admitted child work.
struct ConnectionRecord<E: Send + 'static, R: Send + Sync + 'static> {
    /// Optional connection quota returned after physical retirement.
    quota: Mutex<Option<AdmissionBundle<'static, 1>>>,
    /// Lifecycle state guarded during admission, activity, and retirement.
    state: Mutex<ConnectionState<E, R>>,
    /// Physical slots for the connection's retained endpoint results.
    requests: SlotPool<'static, Mutex<Option<Guard<E, R>>>>,
    /// Physical admission slots for native child futures.
    children: SlotPool<'static, ()>,
    /// Wakes the connection when a native admission refusal closes it.
    refusal_notify: tokio::sync::Notify,
    /// Wakes pending retirement checks when a request or child leaves.
    retirement_notify: tokio::sync::Notify,
    #[cfg_attr(not(feature = "http2"), allow(dead_code))]
    /// Physical request capacity represented in the HTTP/2 stream settings type.
    http2_max_streams: u32,
}
/// Regional strong owner of the startup connection-retention pool.
pub type ConnectionRetentionPoolOwner<E, R> =
    RegionalOwner<ConnectionRetentionPool<E, R>, RegionAllocator<'static>>;

/// Startup-backed connection, request-result and native-child retention capacity.
pub struct ConnectionRetentionPool<E: Send + 'static, R: Send + Sync + 'static> {
    /// Fixed pool from which physical connection records are checked out.
    connections: SlotPool<'static, ConnectionRecord<E, R>>,
    /// Shared waker registered by callers waiting for a vacant connection slot.
    available: SharedSlot<'static, futures_util::task::AtomicWaker>,
    /// Pool backing the guards shared by child futures and provider retirement.
    child_guards: PreparedPayloadPool<NativeGuard<E, R>>,
    /// Optional slot quota applied in addition to the physical pool.
    admission: Option<Admission<'static, 1>>,
}
/// Unique pre-admission of both references to one actual child guard.
pub struct PreparedChildReservation<E: Send + 'static, R: Send + Sync + 'static> {
    /// Uninitialized backing for the actual native child guard.
    payload: PreparedPayloadReservation<NativeGuard<E, R>>,
    /// Second reference reserved for the provider's retirement lease.
    link: PreparedPayloadLink<NativeGuard<E, R>>,
    /// Prepared frame that retains the provider's reference after submission.
    post: FrameReservation<'static, PreparedPayloadView<NativeGuard<E, R>>>,
}
/// Footer retained through the concrete future and its prepared descendants.
pub struct PreparedChildFooter<E: Send + 'static, R: Send + Sync + 'static>(
    /// Prepared view keeping the child guard alive until the future footer retires.
    PreparedPayloadView<NativeGuard<E, R>>,
);
/// Paired child footer and provider retirement lease for one admitted native child.
pub struct PreparedChildOwners<E: Send + 'static, R: Send + Sync + 'static> {
    /// Reference retained until the child future and its prepared descendants are dropped.
    pub(crate) footer: PreparedChildFooter<E, R>,
    /// Reference retained through native provider retirement.
    pub(crate) post: effect::prepared_provider::PreparedExecutionLease,
}
/// This owner is held only by an actual connection or child future wrapper.
struct NativeGuard<E: Send + 'static, R: Send + Sync + 'static> {
    /// Connection record held until this native guard retires.
    group: Group<E, R>,
    /// Whether this guard belongs to the connection future rather than a child.
    connection: bool,
    /// Physical child admission slot returned before signaling retirement.
    child: Option<SlotLease<'static, ()>>,
}
/// F is declared first so its destructor completes before the native guard retires.
pub struct TrackedNative<F, E: Send + 'static, R: Send + Sync + 'static> {
    /// Native operation structurally pinned by the wrapper.
    future: F,
    /// Guard dropped after the concrete future's destructor completes.
    guard: NativeGuard<E, R>,
}
/// Shared connection identity used to track activity, refusals and child retirement.
pub struct ConnectionHandle<E: Send + 'static, R: Send + Sync + 'static> {
    /// Counted connection record shared by lifecycle observers.
    group: Group<E, R>,
}
/// Admitted connection guard paired with its shared lifecycle handle.
pub struct ConnectionTicket<E: Send + 'static, R: Send + Sync + 'static> {
    /// Guard transferred into the connection future wrapper by startup.
    guard: NativeGuard<E, R>,
    /// Observed connection state used to build and track the native future.
    handle: ConnectionHandle<E, R>,
}
/// One connection-bound request-result slot, retained through scoped result retirement.
/// The record slot returns before the connection group can be reused.
pub struct RequestRetention<E: Send + 'static, R: Send + Sync + 'static> {
    // Return the request slot before the final group release can wake reuse.
    /// Physical request slot returned before releasing the connection record.
    record: Option<RequestSlot<E, R>>,
    /// Connection owner that retains the pending request admission.
    group: Group<E, R>,
    /// Whether drop must remove the request slot and decrement pending work.
    pending: bool,
}
impl<E: Send + 'static, R: Send + Sync + 'static> ConnectionRetentionPool<E, R> {
    /// Compute exact fresh-partition bytes, alignment, and allocation count for preparing
    /// a `ConnectionRetentionPoolOwner`.
    pub(crate) fn partition_demand(
        connections: usize,
        requests: usize,
        children: usize,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        use crate::partition_demand::{
            fixed_vector_demand, prepared_payload_demand, regional_owner_demand, slot_pool_demand,
        };
        let _ = Self::storage_bytes(connections, requests, children)?;
        let guard_capacity = connections
            .checked_mul(children)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let per_connection = slot_pool_demand::<Mutex<Option<Guard<E, R>>>>(requests)?
            .checked_add(slot_pool_demand::<()>(children)?)?
            .checked_add(fixed_vector_demand::<RequestSlot<E, R>>(requests)?)?;
        slot_pool_demand::<ConnectionRecord<E, R>>(connections)?
            .checked_add(per_connection.checked_mul(connections)?)?
            .checked_add(prepared_payload_demand::<NativeGuard<E, R>>(
                guard_capacity,
            )?)?
            .checked_add(slot_pool_demand::<futures_util::task::AtomicWaker>(1)?)?
            .checked_add(regional_owner_demand::<Self>()?)
    }

    /// Calculate startup storage for connection records, child guards, regional owner, and associated pools.
    pub(crate) fn storage_bytes(
        connections: usize,
        requests: usize,
        children: usize,
    ) -> Result<effect::memory::Bytes, MemoryError> {
        use effect::memory::Bytes;
        let request_list = std::alloc::Layout::array::<RequestSlot<E, R>>(requests)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let per_connection = SlotPool::<Mutex<Option<Guard<E, R>>>>::storage_bytes(requests)?
            .checked_add(SlotPool::<()>::storage_bytes(children)?)?
            .checked_add(Bytes::new(request_list.size()))?;
        SlotPool::<ConnectionRecord<E, R>>::storage_bytes(connections)?
            .checked_add(per_connection.checked_mul(connections)?)?
            .checked_add(Self::child_guard_storage_bytes(connections, children)?)?
            .checked_add(SlotPool::<futures_util::task::AtomicWaker>::storage_bytes(
                1,
            )?)?
            .checked_add(ConnectionRetentionPoolOwner::<E, R>::storage_bytes())
    }

    /// Prepare fixed slots and their regional pool owner in the selected region.
    pub(crate) fn prepare_owner(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        connections: usize,
        requests: usize,
        children: usize,
    ) -> Result<ConnectionRetentionPoolOwner<E, R>, MemoryError> {
        let pool = Self::prepare(memory, region, connections, requests, children)?;
        RegionalOwner::try_new_in(pool, memory.allocator(region)?)
    }

    /// Prepare fixed slots, rejecting a request capacity that cannot fit HTTP/2 settings.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        connections: usize,
        requests: usize,
        children: usize,
    ) -> Result<Self, MemoryError> {
        // The native H2 SETTINGS value has a narrower representation than a
        // physical pool count. Reject rather than truncate before allocation.
        let http2_max_streams =
            u32::try_from(requests).map_err(|_| MemoryError::ArithmeticOverflow)?;
        let guard_capacity = connections
            .checked_mul(children)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let child_guards = PreparedPayloadPool::prepare(memory, region, guard_capacity)?;
        let connections = memory.slots(region, connections, |_| {
            Ok(ConnectionRecord {
                quota: Mutex::new(None),
                state: Mutex::new(ConnectionState {
                    closed: true,
                    draining: false,
                    active: 0,
                    pending: 0,
                    refusal: None,
                    accepted_at: None,
                    last_activity: None,
                    first_head: None,
                    records: FixedVector::prepare(memory.allocator(region)?, requests)?,
                }),
                requests: memory.slots(region, requests, |_| Ok(Mutex::new(None)))?,
                children: memory.slots(region, children, |_| Ok(()))?,
                refusal_notify: tokio::sync::Notify::new(),
                retirement_notify: tokio::sync::Notify::new(),
                http2_max_streams,
            })
        })?;
        Ok(Self {
            connections,
            child_guards,
            admission: None,
            available: memory
                .slots(region, 1, |_| Ok(futures_util::task::AtomicWaker::new()))?
                .checkout()?
                .share(),
        })
    }
    /// Install the optional slot quota after verifying its capacity unit.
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
    /// Reserve one quota claim for the admitted connection when configured.
    pub(crate) fn admit_quota(&self, ticket: &ConnectionTicket<E, R>) -> Result<(), MemoryError> {
        if let Some(admission) = &self.admission {
            let quota = admission.reserve([1], [0])?;
            *ticket
                .handle
                .group
                .quota
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(quota);
        }
        Ok(())
    }
    /// Report the layout of the provider's child-retirement frame.
    pub(crate) const fn child_post_frame_layout() -> std::alloc::Layout {
        std::alloc::Layout::new::<PreparedPayloadView<NativeGuard<E, R>>>()
    }
    /// Calculate shared child-guard backing for every connection's child capacity.
    pub(crate) fn child_guard_storage_bytes(
        connections: usize,
        children: usize,
    ) -> Result<effect::memory::Bytes, MemoryError> {
        let count = connections
            .checked_mul(children)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        PreparedPayloadPool::<NativeGuard<E, R>>::storage_bytes(count)
    }
    /// Both actual payload owners and the post-retirement frame are admitted
    /// before constructing a `NativeGuard` or initializing its future.
    pub(crate) fn reserve_child_owners(
        &self,
        frames: &FramePool<'static>,
    ) -> Result<PreparedChildReservation<E, R>, MemoryError> {
        let payload = self.child_guards.reserve()?;
        let link = payload.try_link()?;
        let post = frames.reserve::<PreparedPayloadView<NativeGuard<E, R>>>()?;
        Ok(PreparedChildReservation {
            payload,
            link,
            post,
        })
    }
    /// Wait for a physical slot to return, propagating refusals other than an exhausted pool.
    pub(crate) async fn reserve_when_available(
        &self,
    ) -> Result<ConnectionTicket<E, R>, MemoryError> {
        std::future::poll_fn(|cx| {
            self.available.register(cx.waker());
            match self.reserve_connection() {
                Err(MemoryError::NoSlot) => Poll::Pending,
                result => Poll::Ready(result),
            }
        })
        .await
    }
    /// Reserve the connection record before constructing its future.
    pub(crate) fn reserve_connection(&self) -> Result<ConnectionTicket<E, R>, MemoryError> {
        let group = Group {
            slot: std::mem::DropGuard::new(
                self.connections.checkout()?.share(),
                retire_group_slot::<E, R>,
            ),
            wake: WakeOnDrop(self.available.try_clone()?),
        };
        let handle = ConnectionHandle {
            group: group.try_clone()?,
        };
        {
            let mut state = group
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if !state.records.is_empty()
                || state.active != 0
                || state.pending != 0
                || state.draining
            {
                return Err(MemoryError::Busy);
            }
            state.closed = false;
            state.refusal = None;
            state.accepted_at = None;
            state.last_activity = None;
            state.first_head = None;
            state.active = 1;
        }
        Ok(ConnectionTicket {
            guard: NativeGuard {
                group,
                connection: true,
                child: None,
            },
            handle,
        })
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> PreparedChildReservation<E, R> {
    /// Bind both reserved owners to the same actual child guard before submission.
    pub(crate) fn publish(
        self,
        connection: &ConnectionHandle<E, R>,
    ) -> Result<PreparedChildOwners<E, R>, MemoryError> {
        let Self {
            payload,
            link,
            post,
        } = self;
        let guard = connection.reserve_child_guard()?;
        let first = payload.publish(guard).map_err(|(payload, guard)| {
            drop(guard);
            drop(payload);
            MemoryError::ConstructionUnbound
        })?;
        let second = link.into_view().map_err(|link| {
            drop(link);
            MemoryError::ConstructionUnbound
        })?;
        Ok(PreparedChildOwners {
            footer: PreparedChildFooter(first),
            post: effect::prepared_provider::PreparedExecutionLease::new(post, second),
        })
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> ConnectionTicket<E, R> {
    /// Set the initial accepted and last-activity times from the same observation.
    pub(crate) fn accepted(&self, now: tokio::time::Instant) {
        let mut state = self
            .handle
            .group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.accepted_at = Some(now);
        state.last_activity = Some(now);
    }
    /// Retain another independently counted handle to the admitted connection.
    pub(crate) fn try_handle(&self) -> Result<ConnectionHandle<E, R>, MemoryError> {
        self.handle.try_clone()
    }
    /// The factory runs only after the physical connection reservation.
    pub(crate) fn start<F: Future>(
        self,
        factory: impl FnOnce(&ConnectionHandle<E, R>) -> F,
    ) -> (TrackedNative<F, E, R>, ConnectionHandle<E, R>) {
        let future = factory(&self.handle);
        (
            TrackedNative {
                future,
                guard: self.guard,
            },
            self.handle,
        )
    }
}

impl<E: Send + 'static, R: Send + Sync + 'static> ConnectionHandle<E, R> {
    /// Compare physical connection slots without relying on the address of a handle.
    pub(crate) fn same_connection(&self, other: &Self) -> bool {
        self.group.slot.same_slot(&other.group.slot)
    }
    /// Record activity unless the previous idle window has already expired.
    pub(crate) fn activity(&self, idle: Option<std::time::Duration>) {
        let now = tokio::time::Instant::now();
        let mut state = self
            .group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        // Once idle has expired, later I/O cannot restart that deadline.
        if let (Some(last), Some(timeout)) = (state.last_activity, idle)
            && last
                .checked_add(timeout)
                .is_none_or(|deadline| now >= deadline)
        {
            return;
        }
        state.last_activity = Some(now);
    }
    /// Record the first head once and report whether first-head or idle time expired.
    pub(crate) fn first_head(
        &self,
        first: Option<std::time::Duration>,
        idle: Option<std::time::Duration>,
    ) -> bool {
        let now = tokio::time::Instant::now();
        let mut state = self
            .group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let observed = *state.first_head.get_or_insert(now);
        let first_expired = match (state.accepted_at, first) {
            (Some(start), Some(timeout)) => start
                .checked_add(timeout)
                .is_none_or(|deadline| observed >= deadline),
            (None, Some(_)) => true,
            _ => false,
        };
        let idle_expired = match (state.last_activity, idle) {
            (Some(last), Some(timeout)) => last
                .checked_add(timeout)
                .is_none_or(|deadline| now >= deadline),
            (None, Some(_)) => true,
            _ => false,
        };
        drop(state);
        first_expired || idle_expired
    }
    /// Read accept, activity, and first-head observations under the same lock.
    pub(crate) fn progress(
        &self,
    ) -> Option<(
        tokio::time::Instant,
        tokio::time::Instant,
        Option<tokio::time::Instant>,
    )> {
        let state = self
            .group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        Some((state.accepted_at?, state.last_activity?, state.first_head))
    }
    #[cfg(feature = "http2")]
    /// Read the admitted HTTP/2 request-stream limit.
    pub(crate) fn http2_max_streams(&self) -> u32 {
        self.group.http2_max_streams
    }
    /// Retain another observer of this connection and its capacity wake owner.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            group: self.group.try_clone()?,
        })
    }
    /// Clone for Hyper only while open; record any true pre-close refusal atomically.
    fn try_tracked_clone(&self) -> Result<Self, MemoryError> {
        let mut state = self
            .group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return Err(MemoryError::Closed);
        }
        match self.group.try_clone() {
            Ok(group) => Ok(Self { group }),
            Err(error) => {
                state.closed = true;
                if state.refusal.is_none() {
                    state.refusal = Some(ConnectionRefusal::Memory(error));
                }
                drop(state);
                self.group.refusal_notify.notify_one();
                Err(error)
            }
        }
    }
    /// Close admission and publish the first refusal while the connection is open.
    pub(crate) fn refuse(&self, error: ConnectionRefusal) {
        let mut state = self
            .group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return;
        }
        state.closed = true;
        state.refusal.get_or_insert(error);
        drop(state);
        self.group.refusal_notify.notify_one();
    }
    /// Create a waiter for changes in native task or request retirement.
    pub(crate) fn tasks_changed(&self) -> impl Future<Output = ()> + '_ {
        self.group.retirement_notify.notified()
    }
    /// Notify a waiter that the task retirement predicate might have changed.
    pub(crate) fn signal_tasks(&self) {
        self.group.retirement_notify.notify_one();
    }
    /// Test whether the connection still admits child or request work.
    pub(crate) fn is_closed(&self) -> bool {
        self.group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .closed
    }
    /// Stop future admission without replacing the recorded terminal refusal.
    pub(crate) fn close(&self) {
        self.group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .closed = true;
    }
    /// Read the retained admission refusal, if one has been published.
    pub(crate) fn refusal(&self) -> Option<ConnectionRefusal> {
        self.group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .refusal
    }
    /// Check whether all children and pending requests have retired.
    pub(crate) fn children_are_retired(&self) -> bool {
        let state = self
            .group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.active <= 1 && state.pending == 0
    }
    /// Wait for the child and pending request counts to reach retirement.
    pub(crate) async fn children_retired(&self) {
        loop {
            let notified = self.group.retirement_notify.notified();
            let done = {
                let state = self
                    .group
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                state.active <= 1 && state.pending == 0
            };
            if done {
                return;
            }
            notified.await;
        }
    }
    /// Wait for a refusal published by the native connection or child admission path.
    pub(crate) async fn refused(&self) -> ConnectionRefusal {
        loop {
            let notified = self.group.refusal_notify.notified();
            let refusal = self
                .group
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .refusal;
            if let Some(error) = refusal {
                return error;
            }
            notified.await;
        }
    }
    /// Reserve physical request record and list position before endpoint admission.
    pub(crate) fn reserve_request(&self) -> Result<RequestRetention<E, R>, MemoryError> {
        let group = &self.group;
        let mut state = group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return Err(MemoryError::Closed);
        }
        let pending = state
            .pending
            .checked_add(1)
            .ok_or(MemoryError::OwnerLimit)?;
        let owner = group.try_clone()?;
        let record = match group.requests.checkout() {
            Ok(record) => record.share(),
            Err(error) => {
                drop(state);
                drop(owner);
                return Err(error);
            }
        };
        let retained = match record.try_clone() {
            Ok(retained) => retained,
            Err(error) => {
                drop(state);
                drop(record);
                drop(owner);
                return Err(error);
            }
        };
        if let Err(retained) = state.records.push(retained) {
            drop(state);
            drop(retained);
            drop(record);
            drop(owner);
            return Err(MemoryError::NoSlot);
        }
        state.pending = pending;
        drop(state);
        Ok(RequestRetention {
            group: owner,
            record: Some(record),
            pending: true,
        })
    }
    /// Reserve the actual child guard before native submission.
    fn reserve_child_guard(&self) -> Result<NativeGuard<E, R>, MemoryError> {
        let group = &self.group;
        let mut state = group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return Err(MemoryError::Closed);
        }
        let Some(active) = state.active.checked_add(1) else {
            let error = MemoryError::OwnerLimit;
            state.closed = true;
            state
                .refusal
                .get_or_insert(ConnectionRefusal::Memory(error));
            drop(state);
            group.refusal_notify.notify_one();
            return Err(error);
        };
        let child = match group.children.checkout() {
            Ok(child) => child,
            Err(error) => {
                state.closed = true;
                state
                    .refusal
                    .get_or_insert(ConnectionRefusal::Memory(error));
                drop(state);
                group.refusal_notify.notify_one();
                return Err(error);
            }
        };
        let owner = match group.try_clone() {
            Ok(owner) => owner,
            Err(error) => {
                state.closed = true;
                state
                    .refusal
                    .get_or_insert(ConnectionRefusal::Memory(error));
                drop(state);
                drop(child);
                group.refusal_notify.notify_one();
                return Err(error);
            }
        };
        state.active = active;
        drop(state);
        Ok(NativeGuard {
            group: owner,
            connection: false,
            child: Some(child),
        })
    }
    /// Ordinary executor wrapper retains its native child guard until retirement.
    pub(crate) fn wrap_child<C: Future>(
        &self,
        future: C,
    ) -> Result<TrackedNative<C, E, R>, (MemoryError, C)> {
        match self.reserve_child_guard() {
            Ok(guard) => Ok(TrackedNative { future, guard }),
            Err(error) => Err((error, future)),
        }
    }
}
impl<F: Future, E: Send + 'static, R: Send + Sync + 'static> Future for TrackedNative<F, E, R> {
    /// Output returned by the wrapped native future.
    type Output = F::Output;
    /// Poll the structurally pinned future with its native retirement guard retained.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        // SAFETY: future is structurally pinned and never moved until wrapper drop.
        unsafe { self.map_unchecked_mut(|this| &mut this.future) }.poll(cx)
    }
}
/// Panic-resuming drain of request records after the final native guard leaves.
struct Drain<'a, E: Send + 'static, R: Send + Sync + 'static> {
    /// Connection holding the request records selected for final retirement.
    group: &'a Group<E, R>,
    /// Whether an unfinished drain must resume from its drop implementation.
    active: bool,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drain<'_, E, R> {
    /// Remove each record before dropping its guard, then clear the drain flag.
    fn run(&mut self) {
        loop {
            // Advance the list before user destruction, so Drop continues it on unwind.
            let record = self
                .group
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .records
                .pop();
            let Some(record) = record else {
                break;
            };
            let guard = record
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            drop(guard);
            drop(record);
        }
        self.group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .draining = false;
        self.active = false;
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for Drain<'_, E, R> {
    /// Resume any unfinished drain after unwinding from a retired request guard.
    fn drop(&mut self) {
        if self.active {
            self.run();
        }
    }
}
/// Claim the drain once the closed connection has no live guards or pending requests.
fn drain_if_retired<E: Send + 'static, R: Send + Sync + 'static>(group: &Group<E, R>) {
    {
        let mut state = group
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !state.closed || state.active != 0 || state.pending != 0 || state.draining {
            return;
        }
        state.draining = true;
    }
    Drain {
        group,
        active: true,
    }
    .run();
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for NativeGuard<E, R> {
    /// Return the child slot, update lifecycle counts, and attempt final draining.
    fn drop(&mut self) {
        drop(self.child.take());
        {
            let mut state = self
                .group
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if self.connection {
                state.closed = true;
            }
            state.active -= 1;
        }
        self.group.retirement_notify.notify_one();
        drain_if_retired(&self.group);
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> RequestRetention<E, R> {
    /// Retire the duplicate root and return its pre-admission record after the
    /// execution, body and terminal owners have been installed independently.
    pub(crate) fn handoff_duplicate(self, guard: Guard<E, R>) {
        drop(guard);
        drop(self);
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for RequestRetention<E, R> {
    /// Remove the pending request slot and notify retirement after both slot owners drop.
    fn drop(&mut self) {
        if self.pending {
            let Some(record) = self.record.take() else {
                return;
            };
            let removed = {
                let mut state = self
                    .group
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let index = state
                    .records
                    .as_slice()
                    .iter()
                    .position(|retained| retained.same_slot(&record));
                let removed = index.and_then(|index| {
                    let last = state.records.len() - 1;
                    state.records.as_mut_slice().swap(index, last);
                    state.records.pop()
                });
                drop(state);
                removed
            };
            drop(removed);
            drop(record);
            // Keep retirement conservative until both physical slot owners are gone.
            self.group
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .pending -= 1;
            self.group.retirement_notify.notify_one();
            drain_if_retired(&self.group);
        }
    }
}

/// Hyper requires infallible Clone. Saturation returns a permanently refused
/// adapter after publishing the actual error on the original group.
pub struct TrackedExecutor<E: Send + 'static, R: Send + Sync + 'static> {
    /// Admission handle, absent after a clone cannot retain the connection.
    handle: Option<ConnectionHandle<E, R>>,
    /// Reactor used for child polling and for dropping refused futures.
    reactor: tokio::runtime::Handle,
    /// Prepared native-task dispatcher selected for configured startup execution.
    tasks: Option<Arc<dyn crate::prepared_native_task::NativeTaskDispatch<E, R>>>,
    /// Pool backing child guards and their post-retirement owners.
    retention: Option<ConnectionRetentionPoolOwner<E, R>>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> TrackedExecutor<E, R> {
    /// Record the first head on a live handle and report whether a deadline expired.
    pub(crate) fn first_head(
        &self,
        first: Option<std::time::Duration>,
        idle: Option<std::time::Duration>,
    ) -> bool {
        self.handle
            .as_ref()
            .is_some_and(|handle| handle.first_head(first, idle))
    }
    /// Retain a live connection handle, recording a capacity refusal on failure.
    pub(crate) fn try_handle(&self) -> Result<ConnectionHandle<E, R>, MemoryError> {
        let Some(handle) = &self.handle else {
            return Err(MemoryError::Closed);
        };
        handle.try_tracked_clone()
    }
    /// Create a native executor sharing the admitted connection and selected reactor.
    pub(crate) fn new(
        handle: ConnectionHandle<E, R>,
        reactor: tokio::runtime::Handle,
        tasks: Option<Arc<dyn crate::prepared_native_task::NativeTaskDispatch<E, R>>>,
        retention: ConnectionRetentionPoolOwner<E, R>,
    ) -> Self {
        Self {
            handle: Some(handle),
            reactor,
            tasks,
            retention: Some(retention),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for TrackedExecutor<E, R> {
    /// Retain the connection if possible, otherwise return a permanently refused clone.
    fn clone(&self) -> Self {
        let retention = self
            .retention
            .as_ref()
            .and_then(|pool| match pool.try_clone() {
                Ok(pool) => Some(pool),
                Err(error) => {
                    if let Some(handle) = &self.handle {
                        handle.refuse(ConnectionRefusal::Memory(error));
                    }
                    None
                }
            });
        let handle = if retention.is_some() {
            self.handle
                .as_ref()
                .and_then(|handle| handle.try_tracked_clone().ok())
        } else {
            None
        };
        Self {
            handle,
            reactor: self.reactor.clone(),
            tasks: self.tasks.clone(),
            retention,
        }
    }
}
impl<F, E, R> hyper::rt::Executor<F> for TrackedExecutor<E, R>
where
    F: Future<Output = ()> + Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Admit and submit a native child, or retire it under the reactor on refusal.
    fn execute(&self, future: F) {
        let (Some(handle), Some(retention)) = (&self.handle, &self.retention) else {
            let _entered = self.reactor.enter();
            drop(future);
            return;
        };
        if let Some(tasks) = &self.tasks {
            let reservation = match effect::memory::PreparedScopedUnitFutureReservation::<
                F,
                crate::prepared_native_task::TokioNativeContext,
                PreparedChildFooter<E, R>,
            >::reserve(tasks.frames())
            {
                Ok(value) => value,
                Err(error) => {
                    let _entered = self.reactor.enter();
                    drop(future);
                    handle.refuse(ConnectionRefusal::Memory(error));
                    return;
                }
            };
            let child = match retention.reserve_child_owners(tasks.frames()) {
                Ok(value) => value,
                Err(error) => {
                    let _entered = self.reactor.enter();
                    drop(future);
                    handle.refuse(ConnectionRefusal::Memory(error));
                    return;
                }
            };
            let owner = match handle.try_clone() {
                Ok(value) => value,
                Err(error) => {
                    let _entered = self.reactor.enter();
                    drop(future);
                    handle.refuse(ConnectionRefusal::Memory(error));
                    return;
                }
            };
            let owners = match child.publish(handle) {
                Ok(value) => value,
                Err(error) => {
                    let _entered = self.reactor.enter();
                    drop(future);
                    handle.refuse(ConnectionRefusal::Memory(error));
                    return;
                }
            };
            let future = reservation.initialize(
                future,
                crate::prepared_native_task::TokioNativeContext(self.reactor.clone()),
                owners.footer,
            );
            if let Err(error) = tasks.submit(owner, future, owners.post, self.reactor.clone()) {
                handle.refuse(ConnectionRefusal::Provider(error));
            }
            return;
        }
        match handle.wrap_child(future) {
            Ok(child) => {
                drop(self.reactor.spawn(child));
            }
            Err((_error, future)) => {
                // Closed rejects late submissions without replacing the original outcome.
                drop(future);
            }
        }
    }
}
