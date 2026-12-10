//! Fixed context/listener records owned by one retained root generation. Node
//! references, generations and lifecycle—not bare indices—govern reuse.
use super::bridge::{Dispatch, Remote, View};
use crate::ClockTick;
use crate::memory::{FixedVector, MemoryError, PreparedMemory, RegionId};
use std::cell::UnsafeCell;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering, fence};
use std::task::Waker;

/// Slot and generation identifying a live context record.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Id {
    /// Position within the retained table of records.
    index: usize,
    /// Generation used to distinguish the current occupant from stale handles.
    generation: usize,
}
/// Relationship of a context to the invocation that owns it.
#[derive(Clone, Copy)]
pub(super) enum Kind {
    /// Context or owner for the root invocation.
    Root,
    /// Context inheriting cancellation from its parent.
    Child,
    /// Context that masks cancellation for the protected phase.
    Protected,
    /// Child context selected for parallel execution.
    Parallel,
}
// Selection aliases the supplied cancellation origin; inheritance owns a fresh
// local request flag while observing its parent. Failure/clock identity is separate.
/// Source from which a context observes or shares cancellation.
#[derive(Clone, Copy)]
enum CancellationLink {
    /// Create a new cancellation state with no inherited source.
    Fresh,
    /// Keep an independent request flag and observe the local parent.
    Inherit(#[doc = "Local parent identity observed for cancellation."] Id),
    /// Observe an explicitly selected local cancellation origin.
    Selected(#[doc = "Context identity whose request flag is shared."] Id),
    /// Own a local request state while observing a remote parent.
    RemoteInherit,
    /// Observe the selected remote cancellation origin directly.
    RemoteSelected,
}
impl CancellationLink {
    /// Return the local parent identity when the link is backed by a local record.
    const fn parent(self) -> Option<Id> {
        match self {
            Self::Fresh | Self::RemoteInherit | Self::RemoteSelected => None,
            Self::Inherit(id) | Self::Selected(id) => Some(id),
        }
    }
}
/// Generation, ownership count and execution state for one context slot.
struct Meta {
    /// Generation used to distinguish the current occupant from stale handles.
    generation: usize,
    /// Count of live references retaining this record.
    references: usize,
    /// State used to determine when this node can retire or be reused.
    lifecycle: Lifecycle,
    /// Current execution state.
    run: RunState,
    /// Clock authority or state used by this context.
    clock: ClockLink,
}
/// Flags tracking whether a context can release or be reused.
struct Lifecycle {
    /// Whether this record is currently being released.
    releasing: bool,
    /// Whether this record has completed retirement.
    retired: bool,
    /// Whether the record has closed to further work.
    closed: bool,
}
/// Cancellation and protection state retained by a context.
struct RunState {
    /// Whether cancellation has been recorded for this state.
    cancelled: bool,
    /// Whether the current failure arose in a protected region.
    protected: bool,
    /// Whether this run state belongs to a fiber.
    fiber: bool,
    /// Cancellation source or link selected for this operation.
    cancellation: CancellationLink,
}
/// Records where a context obtains and retains its clock authority.
struct ClockLink {
    /// Context identity supplying the inherited clock, if present.
    clock_parent: Option<Id>,
    /// Whether clock operations are forwarded to a remote context.
    remote_clock: bool,
    /// Whether the clock close sweep holds a loan that defers retirement.
    clock_borrowed: bool,
}
/// Active clock observations and spare backing used by the drainer.
struct Batches {
    /// Currently active batch or lane.
    active: FixedVector<'static, ClockTick>,
    /// Available backing used when the active storage is taken for processing.
    spare: Option<FixedVector<'static, ClockTick>>,
    /// Acknowledgment request the active drainer must observe.
    pending_ack: bool,
}
/// Mutex-protected clock observations that can be drained outside the lock.
struct ClockQueue {
    /// Whether any clock tick may be queued in `values.active`.
    has_ticks: AtomicBool,
    /// Values retained by this owner.
    values: Mutex<Batches>,
}
impl ClockQueue {
    /// Prepare the backing needed by this operation before it starts.
    fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        ticks: usize,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            has_ticks: AtomicBool::new(false),
            values: Mutex::new(Batches {
                active: FixedVector::prepare(memory.allocator(region)?, ticks)?,
                spare: Some(FixedVector::prepare(memory.allocator(region)?, ticks)?),
                pending_ack: false,
            }),
        })
    }
    /// Acknowledge the pending notification or batch.
    fn acknowledge(&self) {
        if !self.has_ticks.load(Ordering::Acquire) {
            return;
        }
        let batch = {
            let mut values = self
                .values
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            // An existing drainer must observe this request before restoring
            // spare. Publishing under the SAME gate closes the busy/restore race.
            values.pending_ack = true;
            let Some(mut spare) = values.spare.take() else {
                return;
            };
            std::mem::swap(&mut values.active, &mut spare);
            self.has_ticks.store(false, Ordering::Release);
            values.pending_ack = false;
            drop(values);
            spare
        };
        let mut returned = ReturnBatch {
            queue: self,
            batch: Some(batch),
        };
        returned.drain();
    }
}
/// Detached clock batch whose backing is restored after draining.
struct ReturnBatch<'a> {
    /// Queue owner used for the pending entries.
    queue: &'a ClockQueue,
    /// Batch of entries retained until the operation drains or transfers them.
    batch: Option<FixedVector<'static, ClockTick>>,
}
impl ReturnBatch<'_> {
    /// Process the queued work and retire entries as they complete.
    fn drain(&mut self) {
        loop {
            let Some(batch) = self.batch.as_mut() else {
                return;
            };
            // Tick/callback destruction is always outside the bookkeeping gate.
            // A single unwind resumes remaining ticks and requests through Drop.
            batch.clear();
            let mut values = self
                .queue
                .values
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if values.pending_ack {
                self.queue.has_ticks.store(false, Ordering::Release);
                values.pending_ack = false;
                std::mem::swap(&mut values.active, batch);
            } else {
                // Restore atomically with the final pending check: a racing
                // acknowledgment either requests this drainer or takes spare.
                let retired = std::mem::replace(&mut values.spare, self.batch.take());
                drop(values);
                drop(retired);
                return;
            }
        }
    }
}
impl Drop for ReturnBatch<'_> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        self.drain();
    }
}
/// Intrusive record retained until unlinking and retirement complete.
struct Node {
    // Immutable during every strong reference/clock loan. Only allocation and
    // last-reference retirement write this separate cell, never Meta reborrows.
    /// Link retaining the remotely selected context or operation.
    remote: UnsafeCell<Option<Remote>>,
    /// Metadata retained with the corresponding record.
    meta: Mutex<Meta>,
    /// Whether this live node delegates clock operations to a parent or remote node.
    delegates_clock: AtomicBool,
    /// Clock authority or state used by this context.
    clock: ClockQueue,
}
// SAFETY: remote publication/removal is serialized by Meta lifecycle; readers
// hold a node reference or the dedicated close loan. Remote payloads are Sync.
unsafe impl Sync for Node {}
/// Queue of admitted retirements awaiting release.
struct ReleaseQueue {
    /// Future retained until the active step can make progress.
    pending: FixedVector<'static, Id>,
    /// Whether cleanup or retirement is in progress.
    draining: bool,
}
/// Current registration and notification state of a listener.
struct ListenerState {
    /// Generation used to distinguish the current occupant from stale handles.
    generation: usize,
    /// Whether the record currently has an outstanding lease.
    leased: bool,
    /// Whether this record has completed retirement.
    retired: bool,
    /// Record referenced by this owner.
    node: Option<Id>,
    /// Task notification to deliver when the state changes.
    waker: Option<Waker>,
    /// Retained bridge connecting the operation to its other context.
    bridge: Option<Dispatch>,
}
/// Retained registration used to deliver cancellation notification.
struct Listener {
    /// Current runtime state protected by this owner.
    state: Mutex<ListenerState>,
}
/// Identity of a particular listener registration.
#[derive(Clone, Copy)]
pub(super) struct ListenerId {
    /// Position within the retained table of records.
    index: usize,
    /// Generation used to distinguish the current occupant from stale handles.
    generation: usize,
}
/// Termination of observation is not acknowledgment of any native operation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PreparedCancellationObservation {
    /// Cancellation has been requested for this prepared context.
    Requested,
    /// The selected owner has closed and cannot accept further work.
    Closed,
}
/// Owns the fixed context and listener tables for a root generation.
pub(super) struct Domain {
    /// Table of context records or queued nodes.
    nodes: FixedVector<'static, Node>,
    /// Cancellation listeners retained by the context domain.
    listeners: FixedVector<'static, Listener>,
    /// Release callback or reserved release state for the acquired value.
    release: Mutex<ReleaseQueue>,
    /// Count of currently leased listeners for lock-free empty checks in `notify`.
    active_listeners: AtomicUsize,
    /// Rotating start index for context-node allocation scans.
    node_cursor: AtomicUsize,
    /// Rotating start index for listener allocation scans.
    listener_cursor: AtomicUsize,
}
impl Domain {
    /// Access or size the payload associated with this owner.
    pub(super) fn payload(
        contexts: usize,
        listeners: usize,
        ticks: usize,
    ) -> Result<crate::memory::Bytes, MemoryError> {
        use crate::memory::Bytes;
        let nodes =
            std::alloc::Layout::array::<Node>(contexts).map_err(|_| MemoryError::InvalidLayout)?;
        let observers = std::alloc::Layout::array::<Listener>(listeners)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let queue =
            std::alloc::Layout::array::<Id>(contexts).map_err(|_| MemoryError::InvalidLayout)?;
        let tick = std::alloc::Layout::array::<ClockTick>(ticks)
            .map_err(|_| MemoryError::InvalidLayout)?;
        Bytes::new(nodes.size())
            .checked_add(Bytes::new(observers.size()))?
            .checked_add(Bytes::new(queue.size()))?
            .checked_add(
                Bytes::new(tick.size())
                    .checked_mul(contexts)?
                    .checked_mul(2)?,
            )
    }
    /// Prepare the backing needed by this operation before it starts.
    pub(super) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        contexts: usize,
        listeners: usize,
        ticks: usize,
    ) -> Result<Self, MemoryError> {
        if contexts == 0 {
            return Err(MemoryError::NoSlot);
        }
        let mut nodes = FixedVector::prepare(memory.allocator(region)?, contexts)?;
        for _ in 0..contexts {
            nodes.push_reserved(Node {
                remote: UnsafeCell::new(None),
                meta: Mutex::new(Meta {
                    generation: 0,
                    references: 0,
                    lifecycle: Lifecycle {
                        releasing: false,
                        retired: false,
                        closed: true,
                    },
                    run: RunState {
                        cancelled: false,
                        protected: false,
                        fiber: false,
                        cancellation: CancellationLink::Fresh,
                    },
                    clock: ClockLink {
                        clock_parent: None,
                        remote_clock: false,
                        clock_borrowed: false,
                    },
                }),
                delegates_clock: AtomicBool::new(false),
                clock: ClockQueue::prepare(memory, region, ticks)?,
            });
        }
        let mut slots = FixedVector::prepare(memory.allocator(region)?, listeners)?;
        for _ in 0..listeners {
            slots.push_reserved(Listener {
                state: Mutex::new(ListenerState {
                    generation: 0,
                    leased: false,
                    retired: false,
                    node: None,
                    waker: None,
                    bridge: None,
                }),
            });
        }
        Ok(Self {
            nodes,
            listeners: slots,
            release: Mutex::new(ReleaseQueue {
                pending: FixedVector::prepare(memory.allocator(region)?, contexts)?,
                draining: false,
            }),
            active_listeners: AtomicUsize::new(0),
            node_cursor: AtomicUsize::new(0),
            listener_cursor: AtomicUsize::new(0),
        })
    }
    /// Locate the node addressed by an identity minted by this context table.
    fn node(&self, id: Id) -> &Node {
        // SAFETY: Id is private and minted only by enumeration of this immutable
        // fixed array. Contexts retain the owning root; parent links retain node
        // generations. Cross-root selection is checked before accepting an Id.
        unsafe { self.nodes.as_slice().get_unchecked(id.index) }
    }
    /// Locate the listener record belonging to the retained root.
    fn listener_slot(&self, id: ListenerId) -> &Listener {
        // SAFETY: private ListenerId is minted only by enumeration of this fixed
        // root's listener array. Its owned waiter retains that root throughout.
        unsafe { self.listeners.as_slice().get_unchecked(id.index) }
    }
    /// Check that an identity names the current, retained, non-releasing record.
    const fn valid(meta: &Meta, id: Id) -> bool {
        meta.generation == id.generation && meta.references != 0 && !meta.lifecycle.releasing
    }
    /// Acquire ownership that keeps the backing alive.
    pub(super) fn retain(&self, id: Id) -> Result<(), MemoryError> {
        let mut meta = self
            .node(id)
            .meta
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !Self::valid(&meta, id) {
            return Err(MemoryError::Closed);
        }
        meta.references = meta
            .references
            .checked_add(1)
            .ok_or(MemoryError::OwnerLimit)?;
        drop(meta);
        Ok(())
    }
    /// Claim a vacant node from the fixed table using a rotating scan and initialize its links.
    fn claim_node(
        &self,
        kind: Kind,
        fiber: bool,
        clock_parent: Option<Id>,
        cancel_parent: Option<Id>,
        mut remote: Option<Remote>,
    ) -> Option<Id> {
        let nodes = self.nodes.as_slice();
        let len = nodes.len();
        if len == 0 {
            return None;
        }
        let start = self.node_cursor.load(Ordering::Relaxed) % len;
        let tail_len = len - start;
        for offset in 0..len {
            let index = if offset < tail_len {
                start + offset
            } else {
                offset - tail_len
            };
            let Some(node) = nodes.get(index) else {
                continue;
            };
            let mut meta = node
                .meta
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if meta.references != 0 || meta.lifecycle.releasing || meta.lifecycle.retired {
                continue;
            }
            let Some(generation) = meta.generation.checked_add(1) else {
                meta.lifecycle.retired = true;
                continue;
            };
            let id = Id { index, generation };
            if let Some(remote) = &mut remote {
                remote.attach(id);
            }
            let remote_present = remote.is_some();
            let remote_clock = remote_present && matches!(kind, Kind::Protected);
            // SAFETY: this node has zero references, no close loan and is not
            // Releasing. No projection into the old/new remote can exist.
            unsafe {
                *node.remote.as_mut_unchecked() = remote.take();
            }
            node.delegates_clock
                .store(clock_parent.is_some() || remote_clock, Ordering::Release);
            *meta = Meta {
                generation,
                references: 1,
                lifecycle: Lifecycle {
                    releasing: false,
                    retired: false,
                    closed: false,
                },
                run: RunState {
                    cancelled: false,
                    protected: false,
                    fiber,
                    cancellation: match cancel_parent {
                        _ if remote_present && matches!(kind, Kind::Parallel) => {
                            CancellationLink::RemoteSelected
                        }
                        _ if remote_present && matches!(kind, Kind::Child) => {
                            CancellationLink::RemoteInherit
                        }
                        Some(id) if matches!(kind, Kind::Parallel) => {
                            CancellationLink::Selected(id)
                        }
                        Some(id) => CancellationLink::Inherit(id),
                        None => CancellationLink::Fresh,
                    },
                },
                clock: ClockLink {
                    clock_parent,
                    remote_clock,
                    clock_borrowed: false,
                },
            };
            drop(meta);
            self.node_cursor.store(
                if index + 1 == len { 0 } else { index + 1 },
                Ordering::Relaxed,
            );
            return Some(Id { index, generation });
        }
        None
    }
    /// Allocate a context identity within the fixed table and establish its links.
    pub(super) fn create(
        &self,
        kind: Kind,
        parent: Option<Id>,
        cancellation: Option<Id>,
        remote: Option<Remote>,
    ) -> Result<Id, MemoryError> {
        let clock_parent = if matches!(kind, Kind::Protected) && remote.is_none() {
            parent.map(|id| {
                let origin = self.clock_origin(id);
                // Share the actual local frontier directly. A foreign frontier
                // stays retained by its existing typed bridge/parent owner.
                if std::ptr::eq(origin.domain, self) {
                    origin.id
                } else {
                    id
                }
            })
        } else {
            None
        };
        let cancel_parent = if matches!(kind, Kind::Child | Kind::Parallel) && remote.is_none() {
            cancellation.or(parent)
        } else {
            None
        };
        if let Some(id) = clock_parent {
            self.retain(id)?;
        }
        if let Some(id) = cancel_parent
            && let Err(error) = self.retain(id)
        {
            if let Some(clock) = clock_parent {
                self.release(clock);
            }
            return Err(error);
        }
        let fiber = matches!(kind, Kind::Child)
            || matches!(kind, Kind::Parallel) && parent.is_some_and(|id| self.flags(id).0);
        if let Some(id) = self.claim_node(kind, fiber, clock_parent, cancel_parent, remote) {
            return Ok(id);
        }
        if let Some(id) = cancel_parent {
            self.release(id);
        }
        if let Some(id) = clock_parent {
            self.release(id);
        }
        Err(MemoryError::NoSlot)
    }
    /// Release the retained ownership or start its cleanup.
    pub(super) fn release(&self, id: Id) {
        {
            let mut meta = self
                .node(id)
                .meta
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if !Self::valid(&meta, id) {
                return;
            }
            meta.references -= 1;
            if meta.references != 0 {
                return;
            }
            meta.lifecycle.releasing = true;
            meta.lifecycle.closed = true;
            if meta.clock.clock_borrowed {
                return;
            }
        }
        self.enqueue_release(id);
    }
    /// Queue a context whose final owner retired and start draining if necessary.
    fn enqueue_release(&self, id: Id) {
        let drain = {
            let mut release = self
                .release
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            // One Releasing entry per physical node; no node can be reused until
            // it is unlinked and cleared. Thus this fixed queue cannot grow.
            release.pending.push_reserved(id);
            if release.draining {
                false
            } else {
                release.draining = true;
                true
            }
        };
        if drain {
            self.drain();
        }
    }
    /// Clear a context slot's release flag once its retained contents have retired.
    pub(super) fn finish_releasing(&self, id: Id) {
        self.node(id)
            .meta
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .lifecycle
            .releasing = false;
    }
    /// Process the queued work and retire entries as they complete.
    fn drain(&self) {
        let mut guard = DrainGuard {
            domain: self,
            active: true,
        };
        loop {
            let next = {
                let mut release = self
                    .release
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let next = release.pending.pop();
                if next.is_none() {
                    release.draining = false;
                }
                next
            };
            let Some(id) = next else {
                guard.active = false;
                return;
            };
            let node = &self.node(id);
            let parents = {
                let mut meta = node
                    .meta
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                node.delegates_clock.store(false, Ordering::Release);
                (
                    std::mem::replace(&mut meta.run.cancellation, CancellationLink::Fresh).parent(),
                    meta.clock.clock_parent.take(),
                )
            };
            // SAFETY: last reference, no outstanding close loan; no remote
            // projection survives. The terminal frame now owns its settlement.
            let remote = unsafe { node.remote.replace(None) };
            let _released = ReturnNode {
                domain: self,
                id,
                parents,
                remote,
            };
            node.clock.acknowledge();
        }
    }
    /// Borrow the bridge retained by the linked context, if any.
    fn remote(&self, id: Id) -> Option<&Remote> {
        // SAFETY: callers retain the start node (direct context, held listener
        // gate, or close loan). Each local/remote link retains its ancestor, so
        // the immutable chain cannot be removed/reused during this traversal.
        unsafe { self.node(id).remote.as_ref_unchecked().as_ref() }
    }
    /// Observe cancellation through the node's local or remote origin chain.
    pub(super) fn cancelled(&self, id: Id) -> bool {
        let mut current = View { domain: self, id };
        loop {
            let link = {
                let meta = current
                    .domain
                    .node(current.id)
                    .meta
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if !Self::valid(&meta, current.id) || meta.run.cancelled {
                    return true;
                }
                meta.run.cancellation
            };
            match link {
                CancellationLink::Fresh => return false,
                CancellationLink::Inherit(id) | CancellationLink::Selected(id) => current.id = id,
                CancellationLink::RemoteInherit | CancellationLink::RemoteSelected => {
                    let Some(remote) = current.domain.remote(current.id) else {
                        return true;
                    };
                    current = remote.view();
                }
            }
        }
    }
    /// Check cancellation (walking ancestors) and local closure while locking `id`'s metadata once.
    fn observation(&self, id: Id) -> Option<PreparedCancellationObservation> {
        let (closed, link) = {
            let meta = self
                .node(id)
                .meta
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if !Self::valid(&meta, id) || meta.run.cancelled {
                return Some(PreparedCancellationObservation::Requested);
            }
            (meta.lifecycle.closed, meta.run.cancellation)
        };
        let parent_cancelled = match link {
            CancellationLink::Fresh => false,
            CancellationLink::Inherit(parent) | CancellationLink::Selected(parent) => {
                self.cancelled(parent)
            }
            CancellationLink::RemoteInherit | CancellationLink::RemoteSelected => {
                let Some(remote) = self.remote(id) else {
                    return Some(PreparedCancellationObservation::Requested);
                };
                let view = remote.view();
                view.domain.cancelled(view.id)
            }
        };
        if parent_cancelled {
            Some(PreparedCancellationObservation::Requested)
        } else if closed {
            Some(PreparedCancellationObservation::Closed)
        } else {
            None
        }
    }
    /// Check whether the context is closed or no longer identifies a live record.
    fn closed(&self, id: Id) -> bool {
        let meta = self
            .node(id)
            .meta
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        !Self::valid(&meta, id) || meta.lifecycle.closed
    }
    /// Read the node's fiber and protection flags under its metadata gate.
    pub(super) fn flags(&self, id: Id) -> (bool, bool) {
        let meta = self
            .node(id)
            .meta
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        (meta.run.fiber, meta.run.protected)
    }
    /// Set the protection flag associated with this record's current failure.
    pub(super) fn protected_failure(&self, id: Id, failed: bool) {
        self.node(id)
            .meta
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .run
            .protected = failed;
    }
    /// Register a request against the retained state.
    pub(super) fn request(&self, id: Id) -> bool {
        let mut current = View { domain: self, id };
        loop {
            let link = {
                let meta = current
                    .domain
                    .node(current.id)
                    .meta
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if !Self::valid(&meta, current.id) {
                    return false;
                }
                meta.run.cancellation
            };
            match link {
                CancellationLink::Selected(id) => current.id = id,
                CancellationLink::RemoteSelected => {
                    let Some(remote) = current.domain.remote(current.id) else {
                        return false;
                    };
                    current = remote.view();
                }
                CancellationLink::Fresh
                | CancellationLink::Inherit(_)
                | CancellationLink::RemoteInherit => break,
            }
        }
        let inherited = current.domain.cancelled(current.id);
        let first = {
            let mut meta = current
                .domain
                .node(current.id)
                .meta
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let first = !meta.run.cancelled && !inherited;
            meta.run.cancelled = true;
            first
        };
        if first {
            current.domain.notify();
        }
        first
    }
    /// Follow the context links to the source of its clock observations.
    fn clock_origin(&self, id: Id) -> View<'_> {
        let mut current = View { domain: self, id };
        loop {
            let (parent, remote) = {
                let meta = current
                    .domain
                    .node(current.id)
                    .meta
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                (meta.clock.clock_parent, meta.clock.remote_clock)
            };
            if let Some(id) = parent {
                current.id = id;
            } else if remote {
                let Some(parent) = current.domain.remote(current.id) else {
                    return current;
                };
                current = parent.view();
            } else {
                return current;
            }
        }
    }
    /// Acknowledge the pending notification or batch.
    pub(super) fn acknowledge(&self, id: Id) {
        let node = self.node(id);
        if !node.delegates_clock.load(Ordering::Acquire) {
            node.clock.acknowledge();
            return;
        }
        let origin = self.clock_origin(id);
        origin.domain.node(origin.id).clock.acknowledge();
    }
    /// Retain a tick at the selected clock origin or return the original tick on refusal.
    pub(super) fn retain_tick(
        &self,
        id: Id,
        tick: ClockTick,
    ) -> Result<(), (MemoryError, ClockTick)> {
        if self.closed(id) {
            return Err((MemoryError::Closed, tick));
        }
        let origin = self.clock_origin(id);
        let clock = &origin.domain.node(origin.id).clock;
        let mut values = clock
            .values
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        clock.has_ticks.store(true, Ordering::Release);
        if self.closed(id) || origin.domain.closed(origin.id) {
            if values.active.is_empty() {
                clock.has_ticks.store(false, Ordering::Release);
            }
            return Err((MemoryError::Closed, tick));
        }
        let result = match values.active.push(tick) {
            Ok(()) => Ok(()),
            Err(tick) => {
                if values.active.is_empty() {
                    clock.has_ticks.store(false, Ordering::Release);
                }
                Err((MemoryError::NoSlot, tick))
            }
        };
        drop(values);
        result
    }
    /// Reserve a listener slot linked to the supplied context identity.
    pub(super) fn listener(&self, id: Id) -> Result<ListenerId, MemoryError> {
        let listeners = self.listeners.as_slice();
        let len = listeners.len();
        if len == 0 {
            return Err(MemoryError::NoSlot);
        }
        let start = self.listener_cursor.load(Ordering::Relaxed) % len;
        let tail_len = len - start;
        for offset in 0..len {
            let index = if offset < tail_len {
                start + offset
            } else {
                offset - tail_len
            };
            let Some(slot) = listeners.get(index) else {
                continue;
            };
            let mut state = slot
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.leased || state.retired {
                continue;
            }
            let Some(generation) = state.generation.checked_add(1) else {
                state.retired = true;
                continue;
            };
            self.active_listeners.fetch_add(1, Ordering::Release);
            state.generation = generation;
            state.leased = true;
            state.node = Some(id);
            drop(state);
            fence(Ordering::SeqCst);
            self.listener_cursor.store(
                if index + 1 == len { 0 } else { index + 1 },
                Ordering::Relaxed,
            );
            return Ok(ListenerId { index, generation });
        }
        Err(MemoryError::NoSlot)
    }
    /// Install the bridge notification on the selected listener.
    pub(super) fn bind_bridge(&self, id: ListenerId, bridge: Dispatch) {
        let retired = self
            .listener_slot(id)
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .bridge
            .replace(bridge);
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| drop(retired));
        failures.capture(|| self.notify());
        failures.finish();
    }
    /// Register a waker or return the cancellation state already visible to the listener.
    pub(super) fn observe(
        &self,
        id: Id,
        listener: ListenerId,
        waker: &Waker,
    ) -> Option<PreparedCancellationObservation> {
        let needs_install = {
            let state = self
                .listener_slot(listener)
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            !state
                .waker
                .as_ref()
                .is_some_and(|existing| existing.will_wake(waker))
        };
        if needs_install {
            // Clone/drop/wake are external executor callbacks: never under a gate.
            let next = waker.clone();
            let old = {
                let mut state = self
                    .listener_slot(listener)
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                state.waker.replace(next)
            };
            drop(old);
        }
        self.observation(id)
    }
    /// Detach the entry from the owning list.
    pub(super) fn unlink(&self, id: ListenerId) {
        let old = {
            let mut state = self
                .listener_slot(id)
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.generation != id.generation || !state.leased {
                return;
            }
            state.leased = false;
            state.node = None;
            self.active_listeners.fetch_sub(1, Ordering::Release);
            (state.waker.take(), state.bridge.take())
        };
        let (waker, bridge) = old;
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| drop(waker));
        failures.capture(|| drop(bridge));
        failures.finish();
    }
    /// Notify observers after the corresponding state changes.
    pub(super) fn notify(&self) {
        fence(Ordering::SeqCst);
        if self.active_listeners.load(Ordering::Acquire) == 0 {
            return;
        }
        let mut failures = WakeFailures {
            first: None,
            propagate: !std::thread::panicking(),
        };
        for slot in self.listeners.as_slice() {
            let (waker, bridge) = {
                let mut state = slot
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                // Unregister takes this gate before dropping its context, so
                // the query retains the same node/remote ancestry as before.
                state.node.map_or_else(
                    || (None, None),
                    |id| {
                        let observation = self.observation(id);
                        let waker = if observation.is_some() {
                            state.waker.take()
                        } else {
                            None
                        };
                        let bridge = if matches!(
                            observation,
                            Some(PreparedCancellationObservation::Requested)
                        ) {
                            state.bridge.take()
                        } else {
                            None
                        };
                        (waker, bridge)
                    },
                )
            };
            // Both owners survive outside the preceding callback's catch.
            // Bridge delivery precedes this listener's local wake.
            if let Some(bridge) = bridge {
                failures.capture(|| bridge.fire());
            }
            if let Some(waker) = waker {
                failures.capture(|| waker.wake());
            }
        }
        failures.finish();
    }
    /// Close the domain's records to further admission.
    pub(super) fn close(&self) {
        for node in self.nodes.as_slice() {
            node.meta
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .lifecycle
                .closed = true;
        }
        let mut clocks = CloseClocks {
            domain: self,
            next: 0,
        };
        self.notify();
        clocks.run();
    }
    /// Reset the context table only when no records remain retained or releasing.
    pub(super) fn reset(&mut self) -> Result<(), MemoryError> {
        for node in self.nodes.as_mut_slice() {
            let meta = node
                .meta
                .get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if meta.references != 0 || meta.lifecycle.releasing {
                return Err(MemoryError::Busy);
            }
            meta.run.cancelled = false;
            meta.run.protected = false;
            meta.run.fiber = false;
            meta.lifecycle.closed = true;
            meta.run.cancellation = CancellationLink::Fresh;
            meta.clock.clock_parent = None;
            meta.clock.remote_clock = false;
            if meta.clock.clock_borrowed {
                return Err(MemoryError::Busy);
            }
            *node.delegates_clock.get_mut() = false;
            let clock = node
                .clock
                .values
                .get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            clock.active.clear();
            if let Some(spare) = &mut clock.spare {
                spare.clear();
            } else {
                return Err(MemoryError::Busy);
            }
            clock.pending_ack = false;
            *node.clock.has_ticks.get_mut() = false;
        }
        for listener in self.listeners.as_mut_slice() {
            let state = listener
                .state
                .get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.leased {
                return Err(MemoryError::Busy);
            }
            drop(state.waker.take());
            drop(state.bridge.take());
            state.node = None;
        }
        *self.active_listeners.get_mut() = 0;
        *self.node_cursor.get_mut() = 0;
        *self.listener_cursor.get_mut() = 0;
        Ok(())
    }
}
/// Panic diagnostics retained from failed wake callbacks.
struct WakeFailures {
    /// First admitted component in execution order.
    first: Option<Box<dyn std::any::Any + Send>>,
    /// Whether to propagate the selected request or result.
    propagate: bool,
}
impl WakeFailures {
    /// Catch a callback panic and retain the first panic selected for propagation.
    fn capture(&mut self, callback: impl FnOnce()) {
        if let Err(payload) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(callback)) {
            if self.propagate && self.first.is_none() {
                self.first = Some(payload);
            } else {
                crate::defect::retire_panic_payload(payload);
            }
        }
    }
    /// Complete this phase and transfer its outcome or backing.
    fn finish(self) {
        if let Some(payload) = self.first {
            std::panic::resume_unwind(payload);
        }
    }
}
/// Retains clock queues that need to be closed for this transition.
struct CloseClocks<'a> {
    /// Domain owning the corresponding context or listener records.
    domain: &'a Domain,
    /// Continuation or linked record reached after this state.
    next: usize,
}
impl CloseClocks<'_> {
    /// Execute the work retained by this state.
    fn run(&mut self) {
        while let Some(node) = self.domain.nodes.as_slice().get(self.next) {
            let index = self.next;
            self.next += 1;
            if !node.delegates_clock.load(Ordering::Acquire)
                && !node.clock.has_ticks.load(Ordering::Acquire)
            {
                continue;
            }
            let borrowed = {
                let mut meta = node
                    .meta
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if meta.references != 0 && !meta.lifecycle.releasing {
                    // Exactly one close sweep per admitted root generation. This
                    // physical loan bit defers last-reference retirement; no
                    // fallible reference-counter clone is attempted at shutdown.
                    meta.clock.clock_borrowed = true;
                    Some(Id {
                        index,
                        generation: meta.generation,
                    })
                } else {
                    None
                }
            };
            if let Some(id) = borrowed {
                let _loan = CloseLoan {
                    domain: self.domain,
                    id,
                };
                self.domain.acknowledge(id);
            } else {
                node.clock.acknowledge();
            }
        }
    }
}
/// Returns checked-out close backing after the operation retires.
struct CloseLoan<'a> {
    /// Domain owning the corresponding context or listener records.
    domain: &'a Domain,
    /// Identity of the context or listener retained by this state.
    id: Id,
}
impl Drop for CloseLoan<'_> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        let release = {
            let mut meta = self
                .domain
                .node(self.id)
                .meta
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            meta.clock.clock_borrowed = false;
            meta.references == 0 && meta.lifecycle.releasing
        };
        if release {
            self.domain.enqueue_release(self.id);
        }
    }
}
impl Drop for CloseClocks<'_> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        self.run();
    }
}
/// Completes drain bookkeeping when the ordinary drainer leaves.
struct DrainGuard<'a> {
    /// Domain owning the corresponding context or listener records.
    domain: &'a Domain,
    /// Whether dropping this guard must finish the drain bookkeeping.
    active: bool,
}
impl Drop for DrainGuard<'_> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        if self.active {
            let resume = {
                let mut release = self
                    .domain
                    .release
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let resume = !release.pending.is_empty();
                release.draining = resume;
                resume
            };
            if resume {
                self.domain.drain();
            }
        }
    }
}
/// Owner that returns a context record after its contents retire.
struct ReturnNode<'a> {
    /// Domain owning the corresponding context or listener records.
    domain: &'a Domain,
    /// Identity of the context or listener retained by this state.
    id: Id,
    /// Parent records retained by this owner.
    parents: (Option<Id>, Option<Id>),
    /// Link retaining the remotely selected context or operation.
    remote: Option<Remote>,
}
impl Drop for ReturnNode<'_> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        if let Some(mut remote) = self.remote.take() {
            remote.retire();
            drop(remote);
        } else {
            self.domain.finish_releasing(self.id);
        }
        if let Some(id) = self.parents.0 {
            self.domain.release(id);
        }
        if let Some(id) = self.parents.1 {
            self.domain.release(id);
        }
    }
}

/// Cancellation notification checks that exercise panicking observers.
#[cfg(test)]
mod wake_dispatch_tests {
    use super::*;
    use crate::memory::{Bytes, MemoryPlan, Partition};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::task::Wake;

    /// Reference-counted wake backing kept alive across raw waker transfers.
    struct CountedWake {
        /// Number of invocations observed by the fixture.
        calls: Arc<AtomicUsize>,
        /// Error or diagnostic retained for publication.
        failure: Option<&'static str>,
    }
    impl Wake for CountedWake {
        /// Notify the retained observer that it can check for progress.
        fn wake(self: Arc<Self>) {
            self.calls.fetch_add(1, Ordering::SeqCst);
            if let Some(failure) = self.failure {
                std::panic::resume_unwind(Box::new(failure));
            }
        }
    }

    /// Verify that notification attempts each waker before propagating the first panic.
    #[test]
    fn domain_notify_preserves_first_panic_after_attempting_all_wakers() -> Result<(), MemoryError>
    {
        let region = RegionId(0);
        let bytes = Bytes::new(64 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = MemoryPlan::new(bytes, &partitions)?
            .metadata(region)?
            .prepare()?;
        let domain = Domain::prepare(&memory, region, 1, 3, 0)?;
        let root = domain.create(Kind::Root, None, None, None)?;
        let first = domain.listener(root)?;
        let second = domain.listener(root)?;
        let healthy = domain.listener(root)?;
        let first_calls = Arc::new(AtomicUsize::new(0));
        let second_calls = Arc::new(AtomicUsize::new(0));
        let healthy_calls = Arc::new(AtomicUsize::new(0));
        let first_waker = Waker::from(Arc::new(CountedWake {
            calls: Arc::clone(&first_calls),
            failure: Some("first context wake panic"),
        }));
        let second_waker = Waker::from(Arc::new(CountedWake {
            calls: Arc::clone(&second_calls),
            failure: Some("second context wake panic"),
        }));
        let healthy_waker = Waker::from(Arc::new(CountedWake {
            calls: Arc::clone(&healthy_calls),
            failure: None,
        }));
        assert!(domain.observe(root, first, &first_waker).is_none());
        assert!(domain.observe(root, second, &second_waker).is_none());
        assert!(domain.observe(root, healthy, &healthy_waker).is_none());
        let failure =
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| domain.request(root)));
        assert!(matches!(failure, Err(payload)
            if payload.downcast_ref::<&str>() == Some(&"first context wake panic")));
        assert_eq!(first_calls.load(Ordering::SeqCst), 1);
        assert_eq!(second_calls.load(Ordering::SeqCst), 1);
        assert_eq!(healthy_calls.load(Ordering::SeqCst), 1);
        for listener in [first, second, healthy] {
            assert!(matches!(
                domain.observe(root, listener, Waker::noop()),
                Some(PreparedCancellationObservation::Requested)
            ));
            domain.unlink(listener);
        }
        domain.release(root);
        let reused = domain.create(Kind::Root, None, None, None)?;
        assert_ne!(reused, root);
        domain.release(reused);
        Ok(())
    }
}
