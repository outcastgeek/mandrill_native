//! Finite terminal-origin ownership for prepared host outcomes.
use crate::Reply;
use effect::{
    LeasedRunResult,
    memory::{
        Admission, AdmissionBundle, CapacityUnit, FixedVector, FramePool, MemoryError,
        PreparedMemory, RegionId, RetainedValue, RetainedValueReservation, SharedSlot, SlotPool,
    },
};
use std::{
    future::Future,
    ops::Deref,
    pin::Pin,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    task::{Context, Poll},
};

/// Concrete endpoint or connection result origin retained by a terminal entry.
enum Origin<E: Send + 'static, R: Send + Sync + 'static> {
    /// Retains an endpoint result and its prepared reply.
    Endpoint(
        /// Lease for the endpoint execution and its returned reply.
        LeasedRunResult<(), Reply<E, R>, E>,
    ),
    /// Retains a completed connection's host outcome.
    Connection(
        /// Lease for the connection execution through terminal retirement.
        LeasedRunResult<(), (), E>,
    ),
}
/// Mutable origin and admission permit guarded under one record lock.
struct EntryState<E: Send + 'static, R: Send + Sync + 'static> {
    /// Installed origin, taken once by the request retirement or group drain.
    origin: Option<Origin<E, R>>,
    /// Admission permit released after the origin and entry slot retire.
    quota: Option<AdmissionBundle<'static, 1>>,
}
/// One terminal result origin and quota retained independently of its host list entry.
struct EntryPayload<E: Send + 'static, R: Send + Sync + 'static> {
    /// Installed origin and admission permit guarded under one record lock.
    state: Mutex<EntryState<E, R>>,
    /// Current position in `Inner::entries` while retained, or `usize::MAX` when absent.
    index: AtomicUsize,
}
/// Shared regional slot retaining a terminal entry payload.
type EntrySlot<E, R> = SharedSlot<'static, EntryPayload<E, R>>;
/// Entry slot whose final drop follows ordered origin and quota retirement.
type RetiringEntrySlot<E, R> = std::mem::DropGuard<EntrySlot<E, R>, fn(EntrySlot<E, R>)>;

/// On the final slot owner, drop the origin and slot before releasing quota.
/// Capture destructor unwinds so each retained owner gets its retirement path.
fn retire_terminal_entry<E: Send + 'static, R: Send + Sync + 'static>(slot: EntrySlot<E, R>) {
    // Quota outlives the unique slot and any remaining origin on unwind.
    let quota;
    let Some(mut slot) = slot.into_last() else {
        return;
    };
    let state = slot
        .state
        .get_mut()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    quota = state.quota.take();
    let origin = state.origin.take();
    let mut failures = effect::__private::CleanupUnwinds::new();
    failures.capture(|| drop(origin));
    failures.capture(|| drop(slot));
    failures.capture(|| drop(quota));
    failures.finish();
}
/// Terminal entry owner with last-slot retirement attached to its drop guard.
struct Entry<E: Send + 'static, R: Send + Sync + 'static>(
    /// Shared payload slot with ordered retirement on the last owner.
    RetiringEntrySlot<E, R>,
);
impl<E: Send + 'static, R: Send + Sync + 'static> Entry<E, R> {
    /// Attach ordered terminal-entry retirement to this shared slot.
    fn new(slot: EntrySlot<E, R>) -> Self {
        Self(std::mem::DropGuard::new(
            slot,
            retire_terminal_entry::<E, R>,
        ))
    }
    /// Retain the same terminal entry without duplicating its installed result origin.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        self.0.try_clone().map(Self::new)
    }
    /// Compare terminal entry identity by physical shared-slot identity.
    fn same_slot(&self, other: &Self) -> bool {
        self.0.same_slot(&other.0)
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Deref for Entry<E, R> {
    /// Terminal payload protected by the shared entry slot.
    type Target = EntryPayload<E, R>;
    /// Borrow the payload while this entry retains its regional slot.
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}
/// Shared host terminal state retained by requests and result-origin footers.
type Group<E, R> = SharedSlot<'static, State<E, R>>;
// Field order is deliberate: cancellation destroys the actual in-flight host
// future and any outcomes it owns before releasing terminal-origin authority.
/// Pinned future and terminal owner with explicit destruction order.
/// Cancellation destroys the future before releasing terminal authority.
struct OrderedHost<F, O> {
    /// Pinned host future, dropped before the terminal owner.
    future: Option<F>,
    /// Terminal owner transferred only after the pinned future finishes.
    owner: Option<O>,
}
impl<F: Future, O> Future for OrderedHost<F, O> {
    /// Host completion paired with its still-live terminal owner.
    type Output = (F::Output, O);
    /// Poll the pinned host future and destroy it in place before returning its
    /// output alongside the still-retained terminal owner.
    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Self::Output> {
        // SAFETY: `future` is never moved after this wrapper is pinned; `owner`
        // is not structurally pinned and may be taken only after readiness.
        let this = unsafe { self.get_unchecked_mut() };
        if this.owner.is_none() {
            return Poll::Pending;
        }
        // SAFETY: the field remains at the same address for the pinned lifetime.
        let mut future = unsafe { Pin::new_unchecked(&mut this.future) };
        let Some(pinned) = future.as_mut().as_pin_mut() else {
            return Poll::Pending;
        };
        match pinned.poll(context) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(output) => {
                // Destroy the completed pinned future in place before transferring
                // the owner alongside its still-guarded outcome.
                future.set(None);
                this.owner
                    .take()
                    .map_or_else(|| Poll::Pending, |owner| Poll::Ready((output, owner)))
            }
        }
    }
}
/// Prepared terminal entry pool and serialized host admission/retirement state.
struct State<E: Send + 'static, R: Send + Sync + 'static> {
    /// Regional storage for terminal records checked out by requests.
    records: SlotPool<'static, EntryPayload<E, R>>,
    /// Serializes changes to admission, list membership, and drain ownership.
    inner: Mutex<Inner<E, R>>,
}
/// Bounded live-entry index with pending-admission, seal and drain bookkeeping.
struct Inner<E: Send + 'static, R: Send + Sync + 'static> {
    /// Retained terminal entries indexed by their physical slots.
    entries: FixedVector<'static, Entry<E, R>>,
    /// Count of admitted requests that have yet to retire their reservation.
    pending: usize,
    /// Whether the host accepts no further terminal reservations.
    sealed: bool,
    /// Whether the last result footer has requested origin release.
    released: bool,
    /// Whether a drainer currently owns list retirement.
    draining: bool,
}
/// All record/list storage is prepared in the selected region before serving.
pub struct TerminalPool<E: Send + 'static, R: Send + Sync + 'static> {
    /// Regional slot pool from which host terminal groups are reserved.
    hosts: SlotPool<'static, State<E, R>>,
    /// Optional shared request quota carried into each host terminal handle.
    admission: Option<Admission<'static, 1>>,
}
/// Host terminal origin owner keeping retained result descendants alive.
pub struct TerminalOwner<E: Send + 'static, R: Send + Sync + 'static> {
    /// Authority returned with the finished host or dropped on abandonment.
    origins: TerminalOrigins<E, R>,
}
/// Shared host terminal admission handle and its optional per-request quota.
pub struct TerminalHandle<E: Send + 'static, R: Send + Sync + 'static> {
    /// The particular host terminal group available for request reservations.
    group: Group<E, R>,
    /// Optional per-request admission quota checked out alongside a terminal entry.
    admission: Option<Admission<'static, 1>>,
}
/// Reserved terminal entry retaining its host group until installation or retirement.
pub struct TerminalRequest<E: Send + 'static, R: Send + Sync + 'static> {
    // Return the entry before its owning host group can be checked out again.
    /// Regional entry released before the associated group can be reused.
    entry: Entry<E, R>,
    /// Host group retained through the entry's entire reservation.
    group: Group<E, R>,
    /// Whether the entry contains an installed result origin.
    installed: bool,
    /// Whether the host group still counts this reservation as pending.
    pending: bool,
}
/// Terminal entry after its concrete result origin has been installed.
pub struct InstalledTerminalRequest<E: Send + 'static, R: Send + Sync + 'static> {
    /// Reservation whose entry now contains an installed result origin.
    request: TerminalRequest<E, R>,
}
/// Footer authority retained until the host outcome and its prepared descendants retire.
pub struct TerminalOrigins<E: Send + 'static, R: Send + Sync + 'static> {
    /// Host group sealed and released when this footer is destroyed.
    group: Group<E, R>,
}
/// Host outcome with borrow-only access and an origin footer. No raw Exit is detached.
pub struct PreparedHostResult<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Host exit retained together with its terminal-origin footer.
    outcome: RetainedValue<effect::Exit<A, E>, TerminalOrigins<E, R>>,
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Deref
    for PreparedHostResult<A, E, R>
{
    /// The exit value borrowed through the retained result frame.
    type Target = effect::Exit<A, E>;
    /// Borrows the exit while keeping its terminal origins alive.
    fn deref(&self) -> &Self::Target {
        &self.outcome
    }
}
/// A result frame is reserved before host work, then receives the actual terminal outcome.
pub struct TerminalResultReservation<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>
{
    /// Reserved regional frame for the exit and its origin footer.
    frame: RetainedValueReservation<effect::Exit<A, E>, TerminalOrigins<E, R>>,
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>
    TerminalResultReservation<A, E, R>
{
    /// Return the actual retained host-outcome frame layout used for result admission.
    pub(crate) const fn layout() -> std::alloc::Layout {
        RetainedValueReservation::<effect::Exit<A, E>, TerminalOrigins<E, R>>::layout()
    }
    /// Reserve the host-result frame before host work may produce an outcome.
    pub(crate) fn reserve(frames: &FramePool<'static>) -> Result<Self, MemoryError> {
        Ok(Self {
            frame: RetainedValueReservation::reserve(frames)?,
        })
    }
    /// Move the actual host Exit and terminal-origin footer into the reserved result frame.
    pub(crate) fn publish(
        self,
        exit: effect::Exit<A, E>,
        origins: TerminalOrigins<E, R>,
    ) -> PreparedHostResult<A, E, R> {
        PreparedHostResult {
            outcome: self.frame.publish(exit, origins),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> TerminalPool<E, R> {
    /// Compute per-host terminal slots and bounded list backing with checked arithmetic.
    fn storage_bytes(hosts: usize, records: usize) -> Result<effect::memory::Bytes, MemoryError> {
        use effect::memory::Bytes;
        let list = std::alloc::Layout::array::<Entry<E, R>>(records)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let per_host = SlotPool::<EntryPayload<E, R>>::storage_bytes(records)?
            .checked_add(Bytes::new(list.size()))?;
        SlotPool::<State<E, R>>::storage_bytes(hosts)?.checked_add(per_host.checked_mul(hosts)?)
    }

    /// Prepare independent terminal states and their empty entry registries in the selected region.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        hosts: usize,
        records: usize,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            hosts: memory.slots(region, hosts, |_| {
                Ok(State {
                    records: memory.slots(region, records, |_| {
                        Ok(EntryPayload {
                            state: Mutex::new(EntryState {
                                origin: None,
                                quota: None,
                            }),
                            index: AtomicUsize::new(usize::MAX),
                        })
                    })?,
                    inner: Mutex::new(Inner {
                        entries: FixedVector::prepare(memory.allocator(region)?, records)?,
                        pending: 0,
                        sealed: true,
                        released: false,
                        draining: false,
                    }),
                })
            })?,
            admission: None,
        })
    }
    /// Install a terminal-entry slot quota; other capacity units are unsupported.
    fn install_admission(&mut self, admission: Admission<'static, 1>) -> Result<(), MemoryError> {
        if admission.capacities()[0].unit != CapacityUnit::Slots {
            return Err(MemoryError::UnsupportedRunContract);
        }
        self.admission = Some(admission);
        Ok(())
    }
    #[allow(clippy::type_complexity)]
    /// Acquire an idle host state and reopen admission, returning owner and handle together.
    /// Dirty pending, retained-entry or draining state is refused as Busy.
    pub(crate) fn reserve(
        &self,
    ) -> Result<(TerminalOwner<E, R>, TerminalHandle<E, R>), MemoryError> {
        let admission = self
            .admission
            .as_ref()
            .map(Admission::try_clone)
            .transpose()?;
        let group = self.hosts.checkout()?.share();
        let handle = group.try_clone()?;
        {
            let mut inner = group
                .inner
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if inner.pending != 0 || !inner.entries.is_empty() || inner.draining {
                return Err(MemoryError::Busy);
            }
            inner.sealed = false;
            inner.released = false;
        }
        Ok((
            TerminalOwner {
                origins: TerminalOrigins { group },
            },
            TerminalHandle {
                group: handle,
                admission,
            },
        ))
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> TerminalHandle<E, R> {
    /// Retain both the same host terminal group and its optional admission authority.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            group: self.group.try_clone()?,
            admission: self
                .admission
                .as_ref()
                .map(Admission::try_clone)
                .transpose()?,
        })
    }
    /// Reserve the physical record and list position before any request work.
    pub(crate) fn reserve_request(&self) -> Result<TerminalRequest<E, R>, MemoryError> {
        let mut inner = self
            .group
            .inner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if inner.sealed {
            return Err(MemoryError::Closed);
        }
        let pending = inner
            .pending
            .checked_add(1)
            .ok_or(MemoryError::OwnerLimit)?;
        let group = self.group.try_clone()?;
        let entry = match self.group.records.checkout() {
            Ok(slot) => Entry::new(slot.share()),
            Err(error) => {
                drop(inner);
                drop(group);
                return Err(error);
            }
        };
        let retained = match entry.try_clone() {
            Ok(retained) => retained,
            Err(error) => {
                drop(inner);
                drop(entry);
                drop(group);
                return Err(error);
            }
        };
        let position = inner.entries.len();
        if let Err(retained) = inner.entries.push(retained) {
            drop(inner);
            drop(retained);
            drop(entry);
            drop(group);
            return Err(MemoryError::NoSlot);
        }
        entry.index.store(position, Ordering::Relaxed);
        inner.pending = pending;
        let request = TerminalRequest {
            group,
            entry,
            installed: false,
            pending: true,
        };
        drop(inner);
        if let Some(admission) = &self.admission {
            let quota = admission.reserve([1], [0])?;
            request
                .entry
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .quota = Some(quota);
        }
        Ok(request)
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> TerminalOwner<E, R> {
    /// Stop admissions and transfer terminal origin authority to the host result.
    pub(crate) fn finish(self) -> TerminalOrigins<E, R> {
        self.origins
            .group
            .inner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .sealed = true;
        self.origins
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> TerminalRequest<E, R> {
    /// Consume the unique vacant ticket; the private record cannot be installed twice.
    pub(crate) fn install(
        self,
        origin: LeasedRunResult<(), Reply<E, R>, E>,
    ) -> InstalledTerminalRequest<E, R> {
        self.install_origin(Origin::Endpoint(origin))
    }
    /// Consume the vacant terminal ticket by installing the connection's actual result origin.
    pub(crate) fn install_connection(
        self,
        origin: LeasedRunResult<(), (), E>,
    ) -> InstalledTerminalRequest<E, R> {
        self.install_origin(Origin::Connection(origin))
    }
    /// Install one concrete result origin and mark the unique ticket as installed.
    fn install_origin(mut self, origin: Origin<E, R>) -> InstalledTerminalRequest<E, R> {
        let retired = self
            .entry
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .origin
            .replace(origin);
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(|| drop(retired));
        failures.finish();
        self.installed = true;
        InstalledTerminalRequest { request: self }
    }
    /// Settles pending admission and removes the entry when its origin can retire.
    fn retire(&mut self, release: bool) {
        let (removed, should_drain) = {
            let mut inner = self
                .group
                .inner
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if self.pending {
                inner.pending -= 1;
                self.pending = false;
            }
            let removed = if release || !self.installed {
                let index = self.entry.index.load(Ordering::Relaxed);
                if inner
                    .entries
                    .as_slice()
                    .get(index)
                    .is_some_and(|entry| entry.same_slot(&self.entry))
                {
                    let last = inner.entries.len() - 1;
                    if index != last {
                        inner.entries.as_mut_slice().swap(index, last);
                        if let Some(moved) = inner.entries.as_slice().get(index) {
                            moved.index.store(index, Ordering::Relaxed);
                        }
                    }
                    let popped = inner.entries.pop();
                    self.entry.index.store(usize::MAX, Ordering::Relaxed);
                    popped
                } else {
                    None
                }
            } else {
                None
            };
            let should_drain = inner.released
                && inner.pending == 0
                && !inner.draining
                && !inner.entries.is_empty();
            drop(inner);
            (removed, should_drain)
        };
        // If releasing this origin unwinds, the last pending request must still
        // resume any terminal drain that an abandoned host already requested.
        let continuation = DrainAfterRetire {
            group: &self.group,
            should_drain,
        };
        let mut failures = effect::__private::CleanupUnwinds::new();
        if let Some(entry) = removed {
            let origin = entry
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .origin
                .take();
            failures.capture(|| drop(origin));
            failures.capture(|| drop(entry));
        }
        failures.capture(|| drop(continuation));
        failures.finish();
    }
}
/// Resumes a requested drain after the last pending request retires.
struct DrainAfterRetire<'a, E: Send + 'static, R: Send + Sync + 'static> {
    /// Host group whose released entries may be ready to drain.
    group: &'a Group<E, R>,
    /// Whether the host group was already released and ready to drain on retire.
    should_drain: bool,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for DrainAfterRetire<'_, E, R> {
    /// Tries to resume origin retirement even when dropping an entry unwinds.
    fn drop(&mut self) {
        if self.should_drain {
            drain_if_released(self.group);
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> InstalledTerminalRequest<E, R> {
    /// Mark this installed request no longer pending while retaining its origin
    /// for the enclosing host terminal result and descendants.
    pub(crate) fn retain_terminal(mut self) {
        self.request.retire(false);
    }
    /// # Safety
    /// The moved outcome and all its descendants must already have retired or
    /// independently retained their actual origins before this call.
    pub(crate) unsafe fn release_handled(mut self) {
        self.request.retire(true);
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for TerminalRequest<E, R> {
    /// Retires a pending reservation and preserves any installed origin in the host list.
    fn drop(&mut self) {
        if self.pending {
            self.retire(false);
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for TerminalOrigins<E, R> {
    /// Seals the host, requests origin release, and starts draining when admission settles.
    fn drop(&mut self) {
        {
            let mut inner = self
                .group
                .inner
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            inner.sealed = true;
            inner.released = true;
        }
        drain_if_released(&self.group);
    }
}
/// Exclusive guard for draining released terminal origins outside the host lock.
struct Drain<'a, E: Send + 'static, R: Send + Sync + 'static> {
    /// Group whose entries this guard is draining.
    group: &'a Group<E, R>,
    /// Whether this guard still owns the drain and must finish it on drop.
    active: bool,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drain<'_, E, R> {
    /// Retires each origin outside the lock before returning the entry and releasing the drain.
    fn run(&mut self) {
        let mut failures = effect::__private::CleanupUnwinds::new();
        loop {
            let entry = {
                let mut inner = self
                    .group
                    .inner
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let entry = inner.entries.pop();
                if entry.is_none() {
                    inner.draining = false;
                }
                entry
            };
            let Some(entry) = entry else {
                break;
            };
            entry.index.store(usize::MAX, Ordering::Relaxed);
            let origin = entry
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .origin
                .take();
            failures.capture(|| drop(origin));
            failures.capture(|| drop(entry));
        }
        self.active = false;
        failures.finish();
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for Drain<'_, E, R> {
    /// Finishes an active drain when its guard is dropped.
    fn drop(&mut self) {
        if self.active {
            self.run();
        }
    }
}
/// Claims and drains a released group after its final pending request settles.
fn drain_if_released<E: Send + 'static, R: Send + Sync + 'static>(group: &Group<E, R>) {
    {
        let mut inner = group
            .inner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !inner.released || inner.pending != 0 || inner.draining || inner.entries.is_empty() {
            return;
        }
        inner.draining = true;
    }
    Drain {
        group,
        active: true,
    }
    .run();
}

/// Explicit startup capacities for one host's endpoint and lifecycle records.
/// Hyper parser/storage and Tokio task allocation remain ordinary native allocations.
#[derive(Clone, Copy, Debug)]
pub struct PreparedHostCapacity {
    /// Simultaneously admitted native connections.
    pub connections: usize,
    /// Simultaneously reserved request-admission records per connection. For prepared HTTP/2
    /// hosting this also selects the maximum concurrent peer-initiated streams;
    /// zero permits no new HTTP/2 streams. The admission record is returned after
    /// independent execution, body and terminal origin owners are installed.
    pub requests_per_connection: usize,
    /// Simultaneously tracked native executor children per connection.
    pub children_per_connection: usize,
    /// Concurrent requests plus terminal outcomes retained by the host result.
    pub terminal_origins: usize,
}
/// Explicit per-request native control capacities; no values are selected by default.
#[derive(Clone, Copy, Debug)]
pub struct PreparedRequestControlCapacity {
    /// Simultaneous inner response channels for reentrant dispatch.
    pub inner_responses: usize,
    /// Classification watch listener capacity per request.
    pub classification_receivers: usize,
    /// Classification watch retained version capacity per request.
    pub classification_versions: usize,
    /// Selection watch listener capacity per request.
    pub selection_receivers: usize,
    /// Selection watch retained version capacity per request.
    pub selection_versions: usize,
    /// Total independently owned body completion records for this host.
    /// Front admission reserves the outer body and two host error-render sites;
    /// each inner dispatch reserves its endpoint and recovery body sites.
    pub body_records: usize,
    /// Physical completion waiters per body record. The outer body admits one
    /// host waiter and an additional waiter for each concurrent inner dispatch.
    pub body_listeners: usize,
}
/// Prepared graph and fixed driver backing for selected connection tasks.
pub struct PreparedConnectionTaskDemand {
    /// Graph frame, root, provider and operation demand; provider backing is selected by R.
    pub graph: effect::__private::prepared_graph::Demand,
    /// Selected-region fixed driver vector payload, excluding allocator overhead.
    pub driver_bytes: effect::memory::Bytes,
    /// Startup System Arc controls for the selected plan and selection owner.
    pub startup_arc_controls: usize,
    /// Arc payload sizes only; standard-library headers and allocator overhead are additional.
    pub startup_arc_payload_bytes: effect::memory::Bytes,
}
/// One-shot companion for prepared endpoints and finite lifecycle records.
///
/// This does not bound Hyper parser storage or Tokio task allocations. Arbitrary
/// detached work hidden in opaque native responses is outside tracked ownership.
pub struct PreparedServer<E: Send + 'static, R: Send + Sync + 'static> {
    /// Server with its prepared endpoint hosting reservations selected.
    server: crate::Server<E, R>,
    /// Finite set of host terminal groups and their request entries.
    terminal: TerminalPool<E, R>,
    /// Caller-selected frame pool for retaining published host results.
    result_frames: FramePool<'static>,
    /// Shared prepared configuration for request cleanup.
    cleanup: Arc<effect::PreparedCleanupConfig<E>>,
    /// Selected dispatch for prepared native request tasks, when provisioned.
    native_tasks: Option<Arc<dyn crate::prepared_native_task::NativeTaskDispatch<E, R>>>,
    /// Selected prepared connection-task configuration, when provisioned.
    connection_tasks: Option<Arc<crate::host::PreparedConnectionSelection<E, R>>>,
    /// Terminal origin count selected when the server was prepared.
    terminal_capacity: usize,
    /// Whether a nonzero connection count requires prepared connection resources.
    needs_connection_capacity: bool,
    /// Whether the selected connection, request, and terminal counts admit native request work.
    needs_request_capacity: bool,
}
impl<E, R> PreparedServer<E, R>
where
    E: Send + 'static,
    R: crate::HasTokio + effect::HasCancellation + effect::HasTaskSpawner + Send + Sync + 'static,
{
    /// Exact post-retirement frame layout for each simultaneously admitted child.
    #[must_use]
    pub const fn native_child_post_frame_layout() -> std::alloc::Layout {
        crate::prepared_connection_retention::ConnectionRetentionPool::<E, R>::child_post_frame_layout()
    }
    /// Region payload for shared actual native-child guard owners. Footer
    /// frame backing is accounted separately in the caller's selected frame pool.
    ///
    /// # Errors
    ///
    /// Propagates layout or arithmetic failure when the selected connection and
    /// child-guard storage demand cannot be represented.
    pub fn native_child_guard_region_bytes(
        capacity: PreparedHostCapacity,
    ) -> Result<effect::memory::Bytes, MemoryError> {
        crate::prepared_connection_retention::ConnectionRetentionPool::<E, R>::child_guard_storage_bytes(capacity.connections, capacity.children_per_connection)
    }
    /// Region payload for native extension loans, including complete regional
    /// strong-owner headers. Region allocator rounding/padding is additional.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout when the selected native
    /// slot and regional owner storage cannot be represented.
    pub fn native_slot_region_bytes(
        capacity: PreparedHostCapacity,
    ) -> Result<effect::memory::Bytes, MemoryError> {
        let count = capacity
            .connections
            .checked_mul(capacity.requests_per_connection)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        crate::prepared_native_slot::NativeSlotRegistry::<E, R>::storage_bytes(count)?.checked_add(
            crate::prepared_native_slot::NativeSlotRegistryOwner::<E, R>::storage_bytes(),
        )
    }
    /// Required alignment for the allocator-owned native-slot control headers.
    #[must_use]
    pub fn native_slot_control_alignment() -> usize {
        crate::prepared_native_slot::NativeSlotRegistry::<E, R>::control_alignment()
    }
    /// Native-slot registry and records now have no System Arc control demand.
    ///
    /// # Errors
    ///
    /// Propagates validation of native-slot region demand before returning the
    /// zero System Arc control count.
    pub fn native_slot_startup_arc_controls(
        capacity: PreparedHostCapacity,
    ) -> Result<usize, MemoryError> {
        Self::native_slot_region_bytes(capacity)?;
        Ok(0)
    }
    /// Region payload for outer response and context-gate request controls.
    /// Allocator headers/padding and System Arc controls are additional.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout when the selected request
    /// and context-control storage cannot be represented.
    pub fn request_control_region_bytes(
        capacity: PreparedHostCapacity,
    ) -> Result<effect::memory::Bytes, MemoryError> {
        let count = capacity
            .connections
            .checked_mul(capacity.requests_per_connection)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        crate::prepared_request_control::RequestControlPool::<E, R>::storage_bytes(count)
    }
    /// Region payload including selected inner, middleware run and watch controls.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout when the selected request,
    /// inner-channel, middleware or watch-control demand cannot be represented.
    pub fn request_control_region_bytes_with(
        capacity: PreparedHostCapacity,
        controls: PreparedRequestControlCapacity,
    ) -> Result<effect::memory::Bytes, MemoryError> {
        let count = capacity
            .connections
            .checked_mul(capacity.requests_per_connection)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        crate::prepared_request_control::RequestControlPool::<E, R>::storage_bytes_with(
            count,
            Some(controls),
        )
    }
    /// Startup System Arc controls including inner responses and two controls
    /// per prepared middleware run cell.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow if the selected request and middleware
    /// System Arc control count cannot be represented.
    pub fn request_control_startup_arc_controls_with(
        capacity: PreparedHostCapacity,
        controls: PreparedRequestControlCapacity,
    ) -> Result<usize, MemoryError> {
        capacity
            .connections
            .checked_mul(capacity.requests_per_connection)
            .and_then(|count| {
                controls
                    .inner_responses
                    .checked_mul(3)
                    .and_then(|inner| inner.checked_add(2))
                    .and_then(|per_request| count.checked_mul(per_request))
            })
            .and_then(|count| count.checked_add(1))
            .ok_or(MemoryError::ArithmeticOverflow)
    }
    /// Region payload for the host's independently owned body controls.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout when the selected startup
    /// System Arc payload demand cannot be represented.
    pub fn body_control_region_bytes(
        controls: PreparedRequestControlCapacity,
    ) -> Result<effect::memory::Bytes, MemoryError> {
        crate::prepared_body_completion::BodyPool::storage_bytes(
            controls.body_records,
            controls.body_listeners,
        )?
        .checked_add(crate::prepared_body_completion::BodyPoolOwner::storage_bytes())
    }
    /// Required alignment for the regional body pool and record control headers.
    #[must_use]
    pub fn body_control_alignment() -> usize {
        crate::prepared_body_completion::BodyPool::control_alignment()
    }
    /// Startup System Arc controls for the body pool and records (now zero).
    ///
    /// # Errors
    ///
    /// Propagates selected-region allocation, layout, capacity and retained
    /// ownership failures from preparing the host's request and cleanup controls.
    pub fn body_control_startup_arc_controls(
        controls: PreparedRequestControlCapacity,
    ) -> Result<usize, MemoryError> {
        Self::body_control_region_bytes(controls)?;
        Ok(0)
    }
    /// Payload layout of each independent request/body loan gate Arc.
    #[must_use]
    pub const fn control_loan_gate_arc_payload_layout() -> std::alloc::Layout {
        std::alloc::Layout::new::<std::sync::Mutex<usize>>()
    }
    /// Complete regional record-control/header layout; allocator rounding is separate.
    #[must_use]
    pub const fn body_control_arc_payload_layout() -> std::alloc::Layout {
        crate::prepared_body_completion::BodyPool::control_payload_layout()
    }
    /// Complete regional host-pool control/header layout; allocator rounding is separate.
    #[must_use]
    pub const fn body_pool_arc_payload_layout() -> std::alloc::Layout {
        crate::prepared_body_completion::BodyPool::pool_payload_layout()
    }
    /// Region payload for one batch per configured simultaneous request.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout if the selected request
    /// and observer batch storage cannot be represented.
    pub fn observer_batch_region_bytes(
        capacity: PreparedHostCapacity,
        server: &crate::Server<E, R>,
    ) -> Result<effect::memory::Bytes, MemoryError> {
        let count = capacity
            .connections
            .checked_mul(capacity.requests_per_connection)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        crate::prepared_observers::ObserverBatchPool::<E, R>::storage_bytes(
            count,
            server.observer_count(),
        )
    }
    /// One startup System Arc is used for the host observer-batch pool.
    #[must_use]
    pub const fn observer_batch_startup_arc_controls() -> usize {
        1
    }
    /// Pool Arc payload layout, excluding its Arc header and allocator rounding.
    #[must_use]
    pub const fn observer_batch_arc_payload_layout() -> std::alloc::Layout {
        crate::prepared_observers::ObserverBatchPool::<E, R>::arc_payload_layout()
    }
    /// Startup System Arc controls for the request-control registry and records.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow if the selected request-control System Arc
    /// count cannot be represented.
    pub fn request_control_startup_arc_controls(
        capacity: PreparedHostCapacity,
    ) -> Result<usize, MemoryError> {
        capacity
            .connections
            .checked_mul(capacity.requests_per_connection)
            .and_then(|count| count.checked_mul(2))
            .and_then(|count| count.checked_add(1))
            .ok_or(MemoryError::ArithmeticOverflow)
    }
    /// Exact result-frame layout for this host's chosen successful value.
    #[must_use]
    pub const fn result_frame_layout<A: Send + 'static>() -> std::alloc::Layout {
        TerminalResultReservation::<A, E, R>::layout()
    }
    /// Region payload for the host tables created by `prepare_with_request_controls`.
    /// Additional request storage, body buffers, result/cleanup frames and allocator
    /// metadata have their own demand.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout if any selected host table,
    /// request, observer, connection or terminal-control demand cannot be represented.
    pub fn host_region_bytes_with_request_controls(
        capacity: PreparedHostCapacity,
        controls: PreparedRequestControlCapacity,
        observers: usize,
    ) -> Result<effect::memory::Bytes, MemoryError> {
        let requests = capacity
            .connections
            .checked_mul(capacity.requests_per_connection)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        Self::native_slot_region_bytes(capacity)?
            .checked_add(Self::request_control_region_bytes_with(capacity, controls)?)?
            .checked_add(Self::body_control_region_bytes(controls)?)?
            .checked_add(crate::prepared_observers::ObserverBatchPool::<E, R>::storage_bytes(requests, observers)?)?
            .checked_add(crate::prepared_connection_retention::ConnectionRetentionPool::<E, R>::storage_bytes(
                capacity.connections, capacity.requests_per_connection, capacity.children_per_connection,
            )?)?
            .checked_add(TerminalPool::<E, R>::storage_bytes(1, capacity.terminal_origins)?)
    }
    /// Prepare finite lifecycle and terminal storage before running the host.
    /// `cleanup` supplies physical buffers with caller-selected capacity; request,
    /// connection, serving, and host admission reserve their actual buffers before work.
    /// This compatibility entrypoint retains ordinary inner-response and watch
    /// controls. Use `prepare_with_request_controls` to select their capacities.
    ///
    /// # Errors
    ///
    /// Propagates selected-region layout, allocation, capacity and retained
    /// ownership failures from preparing host and cleanup controls.
    pub fn prepare(
        server: crate::Server<E, R>,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedHostCapacity,
        result_frames: FramePool<'static>,
        cleanup: effect::PreparedCleanupConfig<E>,
    ) -> Result<Self, MemoryError> {
        Self::prepare_inner(
            server,
            memory,
            region,
            capacity,
            result_frames,
            cleanup,
            None,
        )
    }
    /// Prepare request controls with explicit inner-channel and watch capacities.
    ///
    /// # Errors
    ///
    /// Propagates selected-region layout, allocation, capacity and retained
    /// ownership failures, including the selected inner-channel and watch controls.
    pub fn prepare_with_request_controls(
        server: crate::Server<E, R>,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedHostCapacity,
        result_frames: FramePool<'static>,
        cleanup: effect::PreparedCleanupConfig<E>,
        controls: PreparedRequestControlCapacity,
    ) -> Result<Self, MemoryError> {
        Self::prepare_inner(
            server,
            memory,
            region,
            capacity,
            result_frames,
            cleanup,
            Some(controls),
        )
    }
    /// Prepares endpoint hosting and terminal retention before accepting requests.
    fn prepare_inner(
        server: crate::Server<E, R>,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedHostCapacity,
        result_frames: FramePool<'static>,
        cleanup: effect::PreparedCleanupConfig<E>,
        controls: Option<PreparedRequestControlCapacity>,
    ) -> Result<Self, MemoryError> {
        let server = server.with_prepared_endpoint_hosting(
            memory,
            region,
            capacity.connections,
            capacity.requests_per_connection,
            capacity.children_per_connection,
            controls,
        )?;
        let terminal = TerminalPool::prepare(memory, region, 1, capacity.terminal_origins)?;
        Ok(Self {
            server,
            terminal,
            result_frames,
            cleanup: Arc::new(cleanup),
            native_tasks: None,
            connection_tasks: None,
            terminal_capacity: capacity.terminal_origins,
            needs_connection_capacity: capacity.connections != 0,
            needs_request_capacity: capacity.connections != 0
                && capacity.requests_per_connection != 0
                && capacity.terminal_origins != 0,
        })
    }
    /// Select accept-to-first-head and network idle deadlines for tracked HTTP.
    /// Native Tokio timer backing and separately upgraded sessions are not bounded here.
    #[must_use]
    pub const fn with_http_timeouts(mut self, timeouts: crate::PreparedHttpTimeouts) -> Self {
        self.server.select_http_timeouts(timeouts);
        self
    }
    /// Park parsed request heads in the caller's finite FIFO while all permits
    /// are in use. A queued request does not poll its incoming body or reserve
    /// a native request record until it receives a permit. The permit remains
    /// held through cleanup and transport data retirement.
    ///
    /// Select a positive wait. Expiry and queue saturation use the existing
    /// overload reply. Native head, runtime and protocol buffering remain
    /// subject to the selected transport limits.
    #[must_use]
    pub fn with_request_queue(
        mut self,
        gate: Arc<effect::PreparedSemaphore>,
        wait: std::time::Duration,
    ) -> Self {
        self.server.select_request_queue(gate, wait);
        self
    }
    /// Select per-head, per-frame and per-trailer native response ingestion limits.
    /// Header byte totals exclude protocol framing and preexisting backing allocations.
    #[must_use]
    pub const fn with_response_limits(mut self, limits: crate::PreparedResponseLimits) -> Self {
        self.server.select_response_limits(limits);
        self
    }
    /// Select native HTTP parser and flow-control limits for prepared serving.
    /// Adaptive HTTP/2 windows are disabled for the selected finite windows.
    ///
    /// # Errors
    ///
    /// Propagates validation errors for unsupported or incompatible selected
    /// HTTP parser and flow-control limits.
    pub fn with_http_limits(
        mut self,
        limits: crate::PreparedHttpLimits,
    ) -> Result<Self, crate::ServerError> {
        self.server.select_http_limits(limits)?;
        Ok(self)
    }
    /// Select HTTP/2 reset-retention counts without changing the ordinary host defaults.
    ///
    /// # Errors
    ///
    /// Propagates validation errors for unsupported selected HTTP/2 reset limits.
    pub fn with_http2_reset_limits(
        mut self,
        limits: crate::PreparedHttp2ResetLimits,
    ) -> Result<Self, crate::ServerError> {
        self.server.select_http2_reset_limits(limits)?;
        Ok(self)
    }
    /// Calculate channel backing using this server's selected body policy.
    ///
    /// # Errors
    ///
    /// Propagates layout, arithmetic and body-policy demand failures for the
    /// selected streaming channel capacities.
    pub fn body_channel_demand(
        &self,
        capacity: crate::PreparedBodyChannelCapacity,
    ) -> Result<crate::PreparedBodyChannelDemand, MemoryError> {
        self.server.body_channel_demand(capacity)
    }
    /// Install independently prepared streaming channels before host execution.
    ///
    /// # Errors
    ///
    /// Propagates selected-region layout, allocation, retained cleanup/diagnostic
    /// ownership or channel-pool preparation failures.
    pub fn with_body_channels(
        mut self,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: crate::PreparedBodyChannelCapacity,
        cleanup: &effect::PreparedCleanupConfig<effect::QueueError>,
        panics: &effect::PreparedPanicPool,
    ) -> Result<Self, MemoryError> {
        self.server
            .install_body_channels(memory, region, capacity, cleanup, panics)?;
        Ok(self)
    }
    /// Select finite startup-native backing for prepared blocking codec copies.
    /// Configure body channels first; unselected copies retain ordinary native behavior.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if prepared body channels are missing or their
    /// native-byte backing cannot be configured exclusively.
    pub fn with_native_bytes_pool(
        mut self,
        pool: crate::PreparedNativeBytesPool,
    ) -> Result<Self, MemoryError> {
        self.server.install_native_bytes_pool(pool)?;
        Ok(self)
    }
    /// Select actual prepared JSON writer and sink-frame backing for body codecs.
    /// Install prepared body channels first; writer capacity and sink frames are caller-owned.
    /// Use [`Self::json_writer_sink_layout`] to size the supplied writer frame pool.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if prepared body channels are missing or their
    /// JSON writer backing cannot be configured exclusively.
    pub fn with_json_writer_pool(
        mut self,
        pool: Arc<effect::PreparedJsonWriterPool>,
    ) -> Result<Self, MemoryError> {
        self.server.install_json_writers(pool)?;
        Ok(self)
    }
    /// Exact concrete frame layout needed for one prepared native JSON sink.
    #[must_use]
    pub const fn json_writer_sink_layout() -> std::alloc::Layout {
        effect::PreparedJsonWriterPool::sink_layout::<crate::body::NativeJsonSink>()
    }
    /// Select a caller-prepared native task pool. Native executor integration
    /// uses the caller's prepared provider and working-set budget.
    #[must_use]
    pub fn with_native_tasks<D: effect::prepared_provider::ProviderWorkingSet>(
        mut self,
        pool: Arc<crate::PreparedNativeTaskPool<E, R, D>>,
    ) -> Self {
        self.native_tasks = Some(pool);
        self
    }
    /// Calculate the graph and driver demand for an explicit connection capacity.
    ///
    /// # Errors
    ///
    /// Returns layout or arithmetic failure if the selected connection graph
    /// and driver demand cannot be represented.
    pub fn connection_task_demand(
        capacity: usize,
        contract: effect::DynamicRunContract,
    ) -> Result<PreparedConnectionTaskDemand, MemoryError>
    where
        R: effect::prepared_provider::HasPreparedProvider<
                (),
                E,
                effect::prepared_provider::TaskProvider,
            >,
    {
        crate::host::connection_task_demand::<E, R>(capacity, contract)
    }
    /// Select independently prepared request-base and metadata snapshot backing.
    ///
    /// # Errors
    ///
    /// Returns `NoSlot` when this host requires request storage but the supplied
    /// pool has no root capacity or fewer than four builtin snapshots.
    pub fn with_request_storage(
        mut self,
        pool: crate::PreparedRequestStorageOwner,
    ) -> Result<Self, MemoryError> {
        let capacity = pool.capacity();
        if self.needs_request_capacity && (capacity.requests == 0 || capacity.snapshots < 4) {
            return Err(MemoryError::NoSlot);
        }
        self.server.install_request_storage(pool);
        Ok(self)
    }
    /// Check whether the selected host uses prepared request and routing snapshots.
    #[must_use]
    pub const fn has_prepared_request_storage(&self) -> bool {
        self.server.has_prepared_request_storage()
    }
    /// Admit shared body, decoded or output byte backing before routing.
    ///
    /// # Errors
    ///
    /// Returns `UnsupportedRunContract` when prepared request storage has not
    /// been selected. The supplied byte pools are otherwise transferred without
    /// allocating new backing.
    pub fn with_request_byte_pools(
        mut self,
        pools: Arc<crate::PreparedEndpointBytePools>,
    ) -> Result<Self, MemoryError> {
        if !self.has_prepared_request_storage() {
            return Err(MemoryError::UnsupportedRunContract);
        }
        self.server.install_request_byte_pools(pools);
        Ok(self)
    }
    /// Couple each physically admitted request-control slot to one work unit.
    /// This accounts for that slot only, not headers, transport or application owners.
    ///
    /// # Errors
    ///
    /// Propagates admission-unit validation or exclusive configuration refusal
    /// from the selected request controls.
    pub fn with_request_control_admission(
        mut self,
        admission: effect::memory::Admission<'static, 1>,
    ) -> Result<Self, MemoryError> {
        self.server.install_request_control_admission(admission)?;
        Ok(self)
    }
    /// Couple each actual body completion record to one work slot. This does
    /// not account for channels, native bytes or network settlement.
    ///
    /// # Errors
    ///
    /// Propagates admission-unit validation or exclusive configuration refusal
    /// from the selected body-completion controls.
    pub fn with_body_completion_admission(
        mut self,
        admission: effect::memory::Admission<'static, 1>,
    ) -> Result<Self, MemoryError> {
        self.server.install_body_completion_admission(admission)?;
        Ok(self)
    }
    /// Couple each admitted connection record to one work slot.
    ///
    /// # Errors
    ///
    /// Propagates admission-unit validation or exclusive configuration refusal
    /// from the selected connection-retention controls.
    pub fn with_connection_admission(
        mut self,
        admission: effect::memory::Admission<'static, 1>,
    ) -> Result<Self, MemoryError> {
        self.server.install_connection_admission(admission)?;
        Ok(self)
    }
    /// Couple each prepared observer batch vector to one Slots work unit.
    /// Observer captures and their allocations remain separate.
    ///
    /// # Errors
    ///
    /// Propagates admission-unit validation or exclusive configuration refusal
    /// from the selected observer-batch controls.
    pub fn with_observer_batch_admission(
        mut self,
        admission: effect::memory::Admission<'static, 1>,
    ) -> Result<Self, MemoryError> {
        self.server.install_observer_batch_admission(admission)?;
        Ok(self)
    }
    /// Couple each actual terminal-origin record to one Slots work unit.
    ///
    /// # Errors
    ///
    /// Propagates admission-unit validation or exclusive terminal-control
    /// configuration refusal.
    pub fn with_terminal_admission(
        mut self,
        admission: Admission<'static, 1>,
    ) -> Result<Self, MemoryError> {
        self.terminal.install_admission(admission)?;
        Ok(self)
    }
    /// Select the opt-in startup response-header controls for request admission.
    #[must_use]
    pub fn with_response_headers_pool(
        mut self,
        pool: Arc<crate::PreparedResponseHeadersPool>,
    ) -> Self {
        self.server.install_response_headers(pool);
        self
    }
    /// Select caller-backed prepared provider execution for connection tasks.
    #[allow(clippy::too_many_arguments)] // Each caller-selected owner is independent.
    ///
    /// # Errors
    ///
    /// Returns `NoSlot` for required zero connection/terminal capacity, or
    /// propagates graph, layout, selected-region and retained-owner preparation failures.
    pub fn with_connection_tasks(
        mut self,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
        frames: FramePool<'static>,
        contract: effect::DynamicRunContract,
        cleanup: effect::PreparedCleanupConfig<E>,
        panics: effect::PreparedPanicPool,
    ) -> Result<Self, MemoryError>
    where
        R: effect::prepared_provider::HasPreparedProvider<
                (),
                E,
                effect::prepared_provider::TaskProvider,
            >,
    {
        if self.needs_connection_capacity && (capacity == 0 || self.terminal_capacity == 0) {
            return Err(MemoryError::NoSlot);
        }
        self.connection_tasks = Some(Arc::new(crate::host::PreparedConnectionSelection::prepare(
            memory, region, capacity, frames, contract, cleanup, panics,
        )?));
        Ok(self)
    }
    /// The outer Effect succeeds with the complete guarded Exit, including E.
    #[allow(clippy::type_complexity)]
    ///
    /// # Errors
    ///
    /// Propagates result-frame, terminal-origin, cleanup-buffer and cleanup-wait
    /// admission refusals before constructing the host-use effect.
    pub fn with_host<A: Send + 'static>(
        self,
        storage: &effect::EffectConstruction<R, E>,
        execution: &effect::PreparedScopedExecution<E>,
        use_host: impl Fn(crate::ServerHost) -> effect::Effect<A, E, R> + Send + Sync + 'static,
    ) -> Result<effect::Effect<PreparedHostResult<A, E, R>, std::convert::Infallible, R>, MemoryError>
    {
        let result = TerminalResultReservation::reserve(&self.result_frames)?;
        let (owner, handle) = self.terminal.reserve()?;
        let serving_cleanup = [
            self.cleanup.reserve_failures()?,
            self.cleanup.reserve_failures()?,
        ];
        let host_cleanup = self.cleanup.reserve_failures()?;
        let cleanup_waiter = self.cleanup.subscribe_returns()?;
        if self.needs_connection_capacity {
            // Host controls are already held. Check the configured connection
            // transition, and the request transition only when it is enabled.
            let connection = cleanup_waiter.try_reserve_pair()?;
            if self.needs_request_capacity {
                let request = cleanup_waiter.try_reserve_pair()?;
                drop(request);
            }
            drop(connection);
        }
        let host = self.server.with_host_terminal(
            storage,
            execution,
            use_host,
            crate::host::HostInvocation {
                startup: crate::host::HostStartup {
                    terminal: Some(handle),
                    serving_cleanup: Some(serving_cleanup),
                    host_cleanup: Some(host_cleanup),
                    cleanup_waiter: Some(cleanup_waiter),
                },
                cleanup: Some(self.cleanup),
                native_tasks: self.native_tasks,
                connection_tasks: self.connection_tasks,
            },
        );
        Ok(crate::endpoint::native_once(
            move |environment, context| async move {
                let (exit, owner) = OrderedHost {
                    future: Some(effect::effect! {
                        run_in_context;
                        context: context,
                        program: host,
                        environment: environment,
                    }),
                    owner: Some(owner),
                }
                .await;
                effect::Exit::Success(result.publish(exit, owner.finish()))
            },
        ))
    }
}
