//! Cancellation state and notifications for Effect execution.

use crate::internal::destruction::{FlatDrop, MetadataGuard, MetadataLock};
use crate::internal::notification::notify_all;
use crate::memory::prepared_notification;
use crate::memory::{
    Bytes, FixedVector, MemoryError, MemoryPlan, Partition, PreparedMemory, RegionAllocator,
    RegionId, SharedSlot, SlotLease, SlotPool, SlotPoolUsage, WeakSlot,
};
use event_listener::Event;
use std::alloc::{Global, Layout};
use std::mem::ManuallyDrop;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::{
    future::Future,
    ops::{Deref, DerefMut},
};

// Parent pointers retain their existing native or selected gate.
/// Selects an ordinary mutex or a prepared metadata gate for shared state.
enum Gate<T> {
    /// Serializes access through a native mutex.
    Ordinary(/** Native mutex guarding the value. */ Mutex<T>),
    /// Serializes access through the prepared metadata gate.
    Prepared(/** Prepared lock guarding the value. */ MetadataLock<T>),
}
impl<T> Gate<T> {
    /// Wraps the initial state in the selected gate.
    const fn new(value: T, prepared: bool) -> Self {
        if prepared {
            Self::Prepared(MetadataLock::new(value))
        } else {
            Self::Ordinary(Mutex::new(value))
        }
    }
    /// Locks either gate, recovering ordinary mutex contents after a poison error.
    fn lock(&self) -> GateGuard<'_, T> {
        match self {
            Self::Ordinary(gate) => GateGuard::Ordinary(
                gate.lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner),
            ),
            Self::Prepared(gate) => GateGuard::Prepared(gate.lock()),
        }
    }
}
/// Retains exclusive access through either gate representation.
enum GateGuard<'a, T> {
    /// Holds an ordinary mutex lock.
    Ordinary(/** Held native mutex guard. */ std::sync::MutexGuard<'a, T>),
    /// Holds a prepared metadata lock.
    Prepared(/** Held prepared metadata guard. */ MetadataGuard<'a, T>),
}
impl<T> Deref for GateGuard<'_, T> {
    /// State protected by the selected gate.
    type Target = T;
    /// Borrows the protected state while the guard is held.
    fn deref(&self) -> &T {
        match self {
            Self::Ordinary(guard) => guard,
            Self::Prepared(guard) => guard,
        }
    }
}
impl<T> DerefMut for GateGuard<'_, T> {
    /// Borrows the protected state exclusively while the guard is held.
    fn deref_mut(&mut self) -> &mut T {
        match self {
            Self::Ordinary(guard) => guard,
            Self::Prepared(guard) => guard,
        }
    }
}

/// One generation of cancellation state, observers, and tree links.
struct State {
    /// Sticky request bit for this generation.
    requested: AtomicBool,
    /// Ordinary notification event for registered waiters.
    changed: Event,
    /// Selected observer backing, when available.
    observers: Option<prepared_notification::Event>,
    /// Child registrations protected by the propagation gate.
    children: MetadataLock<Children>,
    /// Retained parent connection for this generation.
    parent: ParentLink,
    // Only the invocation that first marks this state may link it.
    /// Intrusive work link owned by the first request traversal.
    work: MetadataLock<Option<Cancellation>>,
}

impl Default for State {
    /// Creates an unrequested, detached state with no prepared observers.
    fn default() -> Self {
        Self {
            requested: AtomicBool::new(false),
            changed: Event::new(),
            observers: None,
            children: MetadataLock::new(Children::default()),
            parent: ParentLink::Detached,
            work: MetadataLock::new(None),
        }
    }
}

/// Lease for a bounded vector of weak child registrations.
type PreparedChildren = SlotLease<'static, FixedVector<'static, Link>>;

#[derive(Default)]
/// Child registrations sharing a parent's propagation gate.
struct Children {
    /// Weak links allocated by ordinary child creation.
    ordinary: Vec<Link>,
    /// Caller-funded weak link vector for prepared children.
    prepared: Option<PreparedChildren>,
    /// Returns a borrowed vector after its final prepared child unregisters.
    return_when_empty: bool,
}

/// Weak child handle tagged with its node storage policy.
enum Child {
    /// Tracks a child allocated by ordinary construction.
    Ordinary(/** Weak handle to the ordinary state slot. */ WeakSlot<'static, State>),
    /// Tracks a child checked out from a prepared pool.
    Prepared(/** Weak handle to the selected state slot. */ WeakSlot<'static, State>),
}

/// Weak child registration indexed by its state address.
struct Link {
    /// Stable child address used to remove the registration.
    address: usize,
    /// Weak ownership that can be reclaimed by propagation.
    child: Child,
}

impl Link {
    /// Consumes the registration and returns the child if its generation is live.
    fn upgrade(self) -> Option<Cancellation> {
        match self.child {
            Child::Ordinary(child) => child.into_shared().map(|state| Cancellation {
                state: Node::ordinary(state),
            }),
            Child::Prepared(child) => child.into_shared().map(|state| Cancellation {
                state: Node::prepared(state),
            }),
        }
    }
}

/// Retained owner used to remove a child registration from its parent.
enum Parent {
    /// Keeps ordinary parent retirement on the flat drop path.
    Ordinary(/** Retained parent on the ordinary retirement path. */ FlatDrop<Cancellation>),
    // Selected children retain their parent directly, including when the
    // parent is a loader's startup anchor.
    /// Directly retains the parent of a selected node.
    Anchor(/** Direct parent handle retained by a selected child. */ Cancellation),
}

#[derive(Default)]
/// Records whether this state generation can have a parent.
enum ParentLink {
    /// This generation can never be attached to a parent.
    #[default]
    Detached,
    /// Protects the optional retained parent of a linkable generation.
    Linked(/** Gate for the retained parent owner. */ Gate<Option<Parent>>),
}

impl Parent {
    /// Borrows the retained parent without changing the registration.
    const fn node(&self) -> Option<&Cancellation> {
        match self {
            Self::Ordinary(parent) => parent.as_ref(),
            Self::Anchor(anchor) => Some(anchor),
        }
    }
}

/// Owns a shared state slot under the selected cancellation policy.
enum Node {
    /// Owns a state slot allocated by ordinary construction.
    Ordinary(
        /** Counted ordinary slot taken explicitly at drop. */
        ManuallyDrop<SharedSlot<'static, State>>,
    ),
    /// Owns a state slot checked out from selected storage.
    Prepared(
        /** Counted prepared slot taken explicitly at drop. */
        ManuallyDrop<SharedSlot<'static, State>>,
    ),
}
impl Node {
    /// Wraps an ordinary slot for iterative retirement.
    const fn ordinary(state: SharedSlot<'static, State>) -> Self {
        Self::Ordinary(ManuallyDrop::new(state))
    }

    /// Wraps a prepared slot for iterative retirement.
    const fn prepared(state: SharedSlot<'static, State>) -> Self {
        Self::Prepared(ManuallyDrop::new(state))
    }
}
impl Deref for Node {
    /// Cancellation state retained by this node.
    type Target = State;
    /// Borrows the state shared by all handles to the generation.
    fn deref(&self) -> &State {
        match self {
            Self::Ordinary(state) | Self::Prepared(state) => state,
        }
    }
}
impl Drop for Node {
    /// Releases the slot and iteratively detaches uniquely held prepared ancestors.
    fn drop(&mut self) {
        let (Self::Ordinary(state) | Self::Prepared(state)) = self;
        // SAFETY: this destructor exclusively owns its live slot and takes it
        // once. ManuallyDrop prevents the field from being dropped afterward.
        let mut last = unsafe { ManuallyDrop::take(state) }.into_last();
        while let Some(state) = last {
            let parent = state.detach();
            // Clear any remaining prepared child-link vector and expired weak links
            // before resetting the recycled slot for reuse.
            let remaining_children = std::mem::take(&mut *state.children.lock());
            drop(remaining_children);
            state.requested.store(false, Ordering::Relaxed);
            drop(state);
            // Direct links can form a chain of selected states. Transfer the
            // parent's retained slot instead of recursing through its Drop.
            match parent {
                Some(Parent::Anchor(parent)) if matches!(&parent.state, Self::Prepared(_)) => {
                    let mut node = ManuallyDrop::new(parent.state);
                    let (Self::Ordinary(state) | Self::Prepared(state)) = &mut *node;
                    // SAFETY: the prepared parent's whole Node is held in
                    // ManuallyDrop; its destructor will not run and take this slot again.
                    // This transfers its one counted owner into the next step.
                    last = unsafe { ManuallyDrop::take(state) }.into_last();
                }
                other => {
                    drop(other);
                    return;
                }
            }
        }
    }
}

/// Invocation-owned intrusive lists. Every linked state has won its only
/// false-to-true transition; the flag never resets, so no other propagation
/// invocation may use its work link. Pending is LIFO and changed is FIFO.
struct Propagation {
    /// Stack of requested nodes whose children have not been visited.
    pending: Option<Cancellation>,
    /// Requested nodes awaiting observer notification.
    changed: Option<Cancellation>,
}
impl Propagation {
    /// Starts a traversal with no pending visits or notifications.
    const fn new() -> Self {
        Self {
            pending: None,
            changed: None,
        }
    }
    /// Pushes a requested node onto the intrusive visit stack.
    fn push_pending(&mut self, state: Cancellation) {
        let next = self.pending.take();
        let displaced = {
            let mut link = state.state.work.lock();
            std::mem::replace(&mut *link, next)
        };
        drop(displaced);
        self.pending = Some(state);
    }
    /// Removes the next visit and clears its intrusive work link.
    fn pop_pending(&mut self) -> Option<Cancellation> {
        let state = self.pending.take()?;
        let next = state.state.work.lock().take();
        self.pending = next;
        Some(state)
    }
    /// Records a visited node for subsequent notification.
    fn push_changed(&mut self, state: Cancellation) {
        let next = self.changed.take();
        let displaced = std::mem::replace(&mut *state.state.work.lock(), next);
        drop(displaced);
        self.changed = Some(state);
    }
    /// Removes the next notification candidate and clears its work link.
    fn pop_changed(&mut self) -> Option<Cancellation> {
        let state = self.changed.take()?;
        self.changed = state.state.work.lock().take();
        Some(state)
    }
    /// Changes the notification list from stack order to visitation order.
    fn reverse_changed(&mut self) {
        let mut reversed = None;
        while let Some(state) = self.pop_changed() {
            let displaced = std::mem::replace(&mut *state.state.work.lock(), reversed);
            drop(displaced);
            reversed = Some(state);
        }
        self.changed = reversed;
    }
    /// Drains child links and queues each newly requested live descendant.
    fn visit(&mut self, state: &State) {
        let Children {
            ordinary, prepared, ..
        } = std::mem::take(&mut *state.children.lock());
        let mut prepared =
            prepared.map(|links| std::mem::DropGuard::new(links, |mut links| links.clear()));
        let selected = prepared
            .as_mut()
            .into_iter()
            .flat_map(|links| links.drain());
        for child in ordinary
            .into_iter()
            .chain(selected)
            .filter_map(Link::upgrade)
        {
            if !child.state.requested.swap(true, Ordering::AcqRel) {
                // Prepared anchors no longer need to retain their parent once this
                // parent's child links have been drained for propagation.
                if let ParentLink::Linked(gate) = &child.state.parent {
                    let mut guard = gate.lock();
                    if matches!(*guard, Some(Parent::Anchor(_))) {
                        let parent = guard.take();
                        drop(guard);
                        drop(parent);
                    }
                }
                self.push_pending(child);
            }
        }
    }
    /// Retires retained work from both lists even if a destructor panics.
    fn drain(&mut self) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        while let Some(state) = self.pop_pending() {
            failures.capture(|| drop(state));
        }
        while let Some(state) = self.pop_changed() {
            failures.capture(|| drop(state));
        }
        failures.finish();
    }
}
impl Drop for Propagation {
    /// Clears remaining intrusive links when propagation exits early.
    fn drop(&mut self) {
        self.drain();
    }
}

impl State {
    /// Creates an unrequested linkable generation with the supplied observer backing.
    const fn new(
        parent: Option<Parent>,
        prepared: Option<PreparedChildren>,
        observers: Option<prepared_notification::Event>,
    ) -> Self {
        let selected = prepared.is_some() || observers.is_some();
        Self {
            requested: AtomicBool::new(false),
            changed: Event::new(),
            observers,
            children: MetadataLock::new(Children {
                ordinary: Vec::new(),
                prepared,
                return_when_empty: false,
            }),
            parent: ParentLink::Linked(Gate::new(parent, selected)),
            work: MetadataLock::new(None),
        }
    }

    /// Returns the address used to identify this state's child registration.
    fn address(&self) -> usize {
        std::ptr::from_ref(self).addr()
    }

    /// Removes the parent registration and releases the retained parent.
    fn unlink(&self) {
        drop(self.detach());
    }

    /// Unregisters this child and returns its parent owner after releasing the gates.
    fn detach(&self) -> Option<Parent> {
        let ParentLink::Linked(parent) = &self.parent else {
            return None;
        };
        let parent = parent.lock().take();
        let removed = parent.as_ref().and_then(Parent::node).map_or_else(
            || (None, None, None),
            |parent| {
                let address = self.address();
                let mut children = parent.state.children.lock();
                let ordinary = children
                    .ordinary
                    .iter()
                    .position(|link| link.address == address)
                    .map(|index| children.ordinary.swap_remove(index));
                let prepared = children.prepared.as_mut().and_then(|links| {
                    links
                        .as_slice()
                        .iter()
                        .position(|link| link.address == address)
                        .and_then(|index| links.swap_remove(index))
                });
                let empty = if children.return_when_empty
                    && children
                        .prepared
                        .as_ref()
                        .is_some_and(|links| links.is_empty())
                {
                    children.return_when_empty = false;
                    children.prepared.take()
                } else {
                    None
                };
                (ordinary, prepared, empty)
            },
        );
        // Weak links may own the final registry reference. Retire them and the
        // parent only after releasing both registration metadata gates.
        drop(removed);
        parent
    }

    /// Notifies both observer paths, retaining unwind handling across them.
    fn notify(&self) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        if let Some(observers) = &self.observers {
            failures.capture(|| observers.notify_all());
        }
        failures.capture(|| {
            // Pair with registration-before-flag checks. A late listener
            // observes the persisted flag without allocating event backing here.
            std::sync::atomic::fence(Ordering::SeqCst);
            if self.changed.total_listeners() != 0 {
                notify_all(&self.changed);
            }
        });
        failures.finish();
    }
}
impl Drop for State {
    /// Unregisters the generation from its parent on final retirement.
    fn drop(&mut self) {
        self.unlink();
    }
}

/// Executor-independent, persistent cancellation request with broadcast notification.
#[derive(crate::EffectEnvironment)]
#[effect_environment(cancellation = self)]
pub struct Cancellation {
    /// Shared state and storage policy for this cancellation source.
    state: Node,
}
impl Cancellation {
    /// Reserve an ordinary detached cancellation source before starting work.
    ///
    /// # Errors
    /// Returns a memory error if the ordinary cancellation state cannot be laid out, allocated or retained.
    pub fn try_new() -> Result<Self, MemoryError> {
        let state = Self::ordinary_state(State::default())?;
        Ok(Self {
            state: Node::ordinary(state),
        })
    }

    /// Allocates a one-slot region for an ordinary cancellation generation.
    fn ordinary_state(value: State) -> Result<SharedSlot<'static, State>, MemoryError> {
        /// Partition identifier for an ordinary cancellation slot.
        const REGION: RegionId = RegionId::named("cancellation.ordinary");
        let layout = SlotPool::<State>::storage_layout(1)?;
        let initial = [Partition {
            id: REGION,
            capacity: Bytes::new(0),
        }];
        let control = MemoryPlan::new(Bytes::new(0), &initial)?.control_layout_in::<Global>()?;
        let alignment = layout.align().max(control.align());
        let metadata = Layout::from_size_align(control.size(), alignment)
            .map_err(|_| MemoryError::InvalidLayout)?
            .pad_to_align()
            .size();
        let total =
            Bytes::new(metadata).checked_add(RegionAllocator::fresh_partition_capacity(layout)?)?;
        let partitions = [Partition {
            id: REGION,
            capacity: total,
        }];
        let memory = MemoryPlan::new(total, &partitions)?
            .metadata(REGION)?
            .alignment(alignment)?
            .prepare_in(Global)?;
        let mut value = Some(value);
        let pool = memory.slots(REGION, 1, |_| value.take().ok_or(MemoryError::NoSlot))?;
        Ok(pool.checkout()?.share())
    }

    /// Retain this cancellation state with checked regional owner admission.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the state's shared ownership limit is reached.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let state = match &self.state {
            Node::Ordinary(state) => Node::ordinary(state.try_clone()?),
            Node::Prepared(state) => Node::prepared(state.try_clone()?),
        };
        Ok(Self { state })
    }

    /// Attach a derived request source only after its state and parent link can
    /// both be retained. Parent requests reach descendants; requesting this child
    /// does not request its parent or siblings. Dropping the child unregisters
    /// its weak link and destroys unretained ancestors iteratively.
    ///
    /// # Errors
    /// Returns a memory error if retaining the parent, allocating the child state or registering its parent link fails.
    pub fn try_child(&self) -> Result<Self, MemoryError> {
        self.ordinary_child(None)
    }

    /// Allocates a child and links it only if the parent is still unrequested.
    fn ordinary_child(&self, prepared: Option<PreparedChildren>) -> Result<Self, MemoryError> {
        let state = Self::ordinary_state(State::new(
            Some(Parent::Ordinary(FlatDrop::new(self.try_clone()?))),
            prepared,
            None,
        ))?;
        let requested = {
            let mut children = self.state.children.lock();
            if self.is_requested() {
                true
            } else {
                children
                    .ordinary
                    .try_reserve(1)
                    .map_err(|_| MemoryError::BackingAllocationFailed)?;
                children.ordinary.push(Link {
                    address: state.address(),
                    child: Child::Ordinary(state.downgrade()?),
                });
                false
            }
        };
        let child = Self {
            state: Node::ordinary(state),
        };
        if requested {
            let _ = child.request();
        }
        Ok(child)
    }

    /// Returns true only for the first request. Every registered waiter wakes.
    #[must_use]
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    pub fn request(&self) -> bool {
        let first = !self.state.requested.swap(true, Ordering::AcqRel);
        if !first {
            return false;
        }
        let mut work = Propagation::new();
        // Borrow the root for this call and move every descendant owner through
        // the intrusive lists. No additional strong owner is needed to request.
        work.visit(&self.state);
        while let Some(node) = work.pop_pending() {
            work.visit(&node.state);
            work.push_changed(node);
        }
        // Reversing moved links restores discovery order without a tail owner.
        work.reverse_changed();
        // Record the entire linked request before invoking any wake callback.
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| self.state.notify());
        while let Some(node) = work.pop_changed() {
            failures.capture(|| node.state.notify());
            failures.capture(|| drop(node));
        }
        failures.finish();
        true
    }

    /// # Returns
    /// Type: `()`.
    pub(crate) fn unlink(&self) {
        self.state.unlink();
    }

    #[must_use]
    /// Check whether cancellation has already been requested.
    ///
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    pub fn is_requested(&self) -> bool {
        self.state.requested.load(Ordering::Acquire)
    }

    /// Registration precedes the flag check, so an intervening request cannot be lost.
    /// Prepared tokens reserve an observer from their prepared notification bank and
    /// never fall back to global-heap `event_listener` storage on exhaustion.
    ///
    /// # Errors
    /// Returns a memory error if a prepared token cannot admit an observer slot.
    pub async fn cancelled(&self) -> Result<(), MemoryError> {
        self.try_cancelled()?.await;
        Ok(())
    }

    /// Admits a prepared observer when necessary and returns a borrowed wait.
    ///
    /// # Errors
    /// Returns a memory error if a prepared token cannot admit an observer slot.
    pub fn try_cancelled(&self) -> Result<impl Future<Output = ()> + '_, MemoryError> {
        let observer = if self.is_requested() {
            None
        } else {
            self.state
                .observers
                .as_ref()
                .map(prepared_notification::Event::listen)
                .transpose()?
        };
        Ok(async move {
            if let Some(observer) = observer {
                self.wait_prepared(&observer).await;
            } else if self.state.observers.is_none() && !self.is_requested() {
                self.wait_ordinary().await;
            }
        })
    }

    /// Admit only an explicitly prepared observer. Ordinary tokens refuse
    /// before any native event/listener allocation, even if already requested.
    ///
    /// # Errors
    /// Returns `MissingRuntimeStorage` for an ordinary token, or the owner/listener admission error for selected prepared storage.
    pub fn reserve_prepared_wait_owned(&self) -> Result<OwnedCancellationWait, MemoryError> {
        self.state
            .observers
            .as_ref()
            .ok_or(MemoryError::MissingRuntimeStorage)?;
        self.reserve_wait_owned()
    }

    /// Admit an owned observer before starting work. Ordinary tokens retain
    /// their native listener allocation. Prepared listener refusal is returned
    /// directly, without selecting the ordinary fallback.
    ///
    /// # Errors
    /// Returns a memory error if retaining the token or reserving its prepared listener fails.
    pub fn reserve_wait_owned(&self) -> Result<OwnedCancellationWait, MemoryError> {
        let cancellation = self.try_clone()?;
        let wait = if self.is_requested() {
            CancellationWait::Ready
        } else if let Some(event) = &self.state.observers {
            CancellationWait::Prepared(event.listen()?)
        } else {
            CancellationWait::Ordinary(self.state.changed.listen())
        };
        Ok(OwnedCancellationWait { wait, cancellation })
    }

    /// Rearms a prepared observer before checking the persistent request bit.
    async fn wait_prepared(&self, observer: &prepared_notification::Registration) {
        loop {
            observer.reset();
            if self.is_requested() {
                return;
            }
            std::future::poll_fn(|context| observer.poll(context)).await;
        }
    }

    /// Registers an ordinary listener before checking the persistent request bit.
    async fn wait_ordinary(&self) {
        loop {
            event_listener::listener!(self.state.changed => listener);
            std::sync::atomic::fence(Ordering::SeqCst);
            if self.is_requested() {
                return;
            }
            listener.await;
        }
    }
}

/// One explicitly admitted cancellation observer. Caller storage owns the wait
/// and selected waker; repeated exclusive waits retain this same registration.
pub struct OwnedCancellationWait {
    // Recycle a borrowed listener before the last handle can recycle its node.
    /// Observer registration retired before its backing cancellation state.
    wait: CancellationWait,
    /// Retains the state for the entire observer lifetime.
    cancellation: Cancellation,
}

/// Reservation strategy for an owned cancellation wait.
enum CancellationWait {
    /// The request was already visible when the wait was admitted.
    Ready,
    /// Ordinary event listener registered at admission.
    Ordinary(
        /** Native listener for the ordinary notification event. */ event_listener::EventListener,
    ),
    /// Prepared notification slot reserved at admission.
    Prepared(
        /** Listener lease for the prepared notification backing. */
        prepared_notification::Registration,
    ),
}

impl OwnedCancellationWait {
    /// Poll this preadmitted cancellation observer without creating a nested async state machine.
    pub fn poll_wait(&mut self, context: &mut std::task::Context<'_>) -> std::task::Poll<()> {
        match &mut self.wait {
            CancellationWait::Ready => std::task::Poll::Ready(()),
            CancellationWait::Ordinary(listener) => {
                std::sync::atomic::fence(Ordering::SeqCst);
                if self.cancellation.is_requested() {
                    self.wait = CancellationWait::Ready;
                    return std::task::Poll::Ready(());
                }
                if std::pin::Pin::new(listener).poll(context).is_ready() {
                    self.wait = CancellationWait::Ready;
                    std::task::Poll::Ready(())
                } else {
                    std::task::Poll::Pending
                }
            }
            CancellationWait::Prepared(observer) => loop {
                observer.reset();
                if self.cancellation.is_requested() {
                    return std::task::Poll::Ready(());
                }
                match observer.poll(context) {
                    std::task::Poll::Pending => return std::task::Poll::Pending,
                    std::task::Poll::Ready(()) => {}
                }
            },
        }
    }

    /// Wait using this preadmitted observer and release it after completion.
    pub async fn wait(mut self) {
        self.wait_ref().await;
    }

    /// Borrow the same observer, retaining it if another select branch wins.
    /// Exclusive access serializes callers; cancellation remains ready forever.
    pub async fn wait_ref(&mut self) {
        std::future::poll_fn(|context| self.poll_wait(context)).await;
    }
}

/// One startup anchor, physical child states and per-child observers.
pub struct PreparedCancellationBank {
    /// Pool of cancellation generations and their observer backing.
    children: SlotPool<'static, State>,
    /// Optional pool of prepared anchor roots bound to parent tokens without heap allocation.
    roots: Option<SlotPool<'static, State>>,
    /// Optional pool of bounded child link vectors.
    links: Option<SlotPool<'static, FixedVector<'static, Link>>>,
    /// Optional pool of parent link vectors attaching bound anchor roots to their parents.
    parent_links: Option<SlotPool<'static, FixedVector<'static, Link>>>,
}

/// Caller-provisioned independent cancellation states.
///
/// A checked-out state
/// remains owned through its last token; distinct reservations never share a
/// request flag or parent. Listener capacity is explicit per state.
pub struct PreparedCancellationPool(
    /** Bank of detached states and prepared observers. */ PreparedCancellationBank,
);

/// One native owner's prepared children, linked to its original parent token.
/// Escaped children retain the existing loader anchor through their last drop.
pub struct PreparedCancellationTree(
    /** Root and child authority retained by the tree. */ pub(crate) LoaderCancellation,
);
impl PreparedCancellationTree {
    ///
    /// # Errors
    /// Returns a memory error if the selected child state or parent-link storage cannot admit another child.
    pub fn child(&self) -> Result<Cancellation, MemoryError> {
        self.0.child()
    }
}
impl PreparedCancellationPool {
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot provide the state table, per-state listeners or retained allocator owners.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        states: usize,
        listeners_per_state: usize,
    ) -> Result<Self, MemoryError> {
        PreparedCancellationBank::prepare_detached(memory, region, states, listeners_per_state)
            .map(Self)
    }
    ///
    /// # Errors
    /// Returns a memory error if a state/listener layout or combined storage demand overflows.
    pub fn storage_bytes(states: usize, listeners_per_state: usize) -> Result<Bytes, MemoryError> {
        PreparedCancellationBank::detached_storage_bytes(states, listeners_per_state)
    }
    /// Concurrent state-slot accounting without checking out a token.
    #[must_use]
    pub fn usage(&self) -> SlotPoolUsage {
        self.0.usage()
    }
    ///
    /// # Errors
    /// Returns a memory error if an independent state slot or its retained ownership cannot be admitted.
    pub fn reserve(&self) -> Result<Cancellation, MemoryError> {
        self.0.reserve_detached()
    }
    ///
    /// # Errors
    /// Returns a memory error if retaining the underlying pool ownership fails.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        self.0.try_clone().map(Self)
    }
}
impl PreparedCancellationBank {
    /// Reports the current usage of cancellation state slots.
    #[must_use]
    pub fn usage(&self) -> SlotPoolUsage {
        self.children.usage()
    }

    /// Measures state slots and their per-state observers for detached operation.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested storage cannot be represented.
    pub fn detached_storage_bytes(nodes: usize, listeners: usize) -> Result<Bytes, MemoryError> {
        SlotPool::<State>::storage_bytes(nodes)?.checked_add(
            prepared_notification::Event::storage_bytes(listeners)?.checked_mul(nodes)?,
        )
    }

    /// Measures exact partition bytes (including region allocator headers/padding) for detached operation.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested storage cannot be represented.
    pub fn detached_partition_bytes(nodes: usize, listeners: usize) -> Result<Bytes, MemoryError> {
        RegionAllocator::fresh_partition_capacity(SlotPool::<State>::storage_layout(nodes)?)?
            .checked_add(
                prepared_notification::Event::partition_bytes(listeners)?.checked_mul(nodes)?,
            )
    }

    /// Measures a linked bank with one child link group sized for all configured nodes.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested storage cannot be represented.
    pub fn storage_bytes(nodes: usize, listeners: usize) -> Result<Bytes, MemoryError> {
        Self::group_storage_bytes(nodes, listeners, 1, nodes)
    }

    /// Measures exact partition bytes (including region allocator headers/padding) for a single-group linked bank.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested storage cannot be represented.
    pub fn partition_bytes(nodes: usize, listeners: usize) -> Result<Bytes, MemoryError> {
        Self::group_partition_bytes(nodes, listeners, 1, nodes)
    }

    /// Measures state, observer, anchor root, and grouped link storage with checked arithmetic.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested storage cannot be represented.
    pub fn group_storage_bytes(
        nodes: usize,
        listeners: usize,
        groups: usize,
        links_per_group: usize,
    ) -> Result<Bytes, MemoryError> {
        let links =
            Layout::array::<Link>(links_per_group).map_err(|_| MemoryError::InvalidLayout)?;
        let parent_links = Layout::array::<Link>(groups).map_err(|_| MemoryError::InvalidLayout)?;
        Self::detached_storage_bytes(nodes, listeners)?
            .checked_add(SlotPool::<State>::storage_bytes(groups)?)?
            .checked_add(SlotPool::<FixedVector<'static, Link>>::storage_bytes(
                groups,
            )?)?
            .checked_add(Bytes::new(links.size()).checked_mul(groups)?)?
            .checked_add(SlotPool::<FixedVector<'static, Link>>::storage_bytes(
                groups,
            )?)?
            .checked_add(Bytes::new(parent_links.size()).checked_mul(groups)?)
    }

    /// Measures exact partition bytes (including region allocator headers/padding) for a grouped linked bank.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested storage cannot be represented.
    pub fn group_partition_bytes(
        nodes: usize,
        listeners: usize,
        groups: usize,
        links_per_group: usize,
    ) -> Result<Bytes, MemoryError> {
        let links_layout =
            Layout::array::<Link>(links_per_group).map_err(|_| MemoryError::InvalidLayout)?;
        let parent_links_layout =
            Layout::array::<Link>(groups).map_err(|_| MemoryError::InvalidLayout)?;
        let link_pool =
            RegionAllocator::fresh_partition_capacity(
                SlotPool::<FixedVector<'static, Link>>::storage_layout(groups)?,
            )?;
        let root_pool =
            RegionAllocator::fresh_partition_capacity(SlotPool::<State>::storage_layout(groups)?)?;
        let links_vecs =
            RegionAllocator::fresh_partition_capacity(links_layout)?.checked_mul(groups)?;
        let parent_vecs =
            RegionAllocator::fresh_partition_capacity(parent_links_layout)?.checked_mul(groups)?;
        Self::detached_partition_bytes(nodes, listeners)?
            .checked_add(root_pool)?
            .checked_add(link_pool)?
            .checked_add(links_vecs)?
            .checked_add(link_pool)?
            .checked_add(parent_vecs)
    }

    /// Prepares a bank whose generations cannot be linked to parents.
    pub(crate) fn prepare_detached(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        nodes: usize,
        listeners: usize,
    ) -> Result<Self, MemoryError> {
        Self::prepare_nodes(memory, region, nodes, listeners, false)
    }
    /// Prepares state slots with observer backing and the chosen parent policy.
    fn prepare_nodes(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        nodes: usize,
        listeners: usize,
        linked: bool,
    ) -> Result<Self, MemoryError> {
        Self::detached_storage_bytes(nodes, listeners)?;
        Ok(Self {
            children: memory.slots(region, nodes, |_| {
                let observers = prepared_notification::Event::prepare(memory, region, listeners)?;
                let mut state = State::new(None, None, Some(observers));
                if !linked {
                    state.parent = ParentLink::Detached;
                }
                Ok(state)
            })?,
            roots: None,
            links: None,
            parent_links: None,
        })
    }

    /// Prepares a bank with a single child link group.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        nodes: usize,
        listeners: usize,
    ) -> Result<Self, MemoryError> {
        Self::prepare_groups(memory, region, nodes, listeners, 1, nodes)
    }

    /// Prepares a linked bank and the configured pool of anchor roots and child link vectors.
    pub(crate) fn prepare_groups(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        nodes: usize,
        listeners: usize,
        groups: usize,
        links_per_group: usize,
    ) -> Result<Self, MemoryError> {
        Self::group_storage_bytes(nodes, listeners, groups, links_per_group)?;
        let mut bank = Self::prepare_nodes(memory, region, nodes, listeners, true)?;
        bank.roots = Some(memory.slots(region, groups, |_| {
            let mut state = State::new(None, None, None);
            state.parent = ParentLink::Linked(Gate::new(None, true));
            Ok(state)
        })?);
        bank.links = Some(memory.slots(region, groups, |_| {
            FixedVector::prepare(memory.allocator(region)?, links_per_group)
        })?);
        bank.parent_links = Some(memory.slots(region, groups, |_| {
            FixedVector::prepare(memory.allocator(region)?, groups)
        })?);
        Ok(bank)
    }

    /// Reserves a prepared anchor root and link vector, linking strictly within prepared storage.
    pub(crate) fn bind(&self, parent: &Cancellation) -> Result<LoaderCancellation, MemoryError> {
        let children = self.children.try_clone()?;
        let roots = self
            .roots
            .as_ref()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let links = self
            .links
            .as_ref()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let parent_links = self
            .parent_links
            .as_ref()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let root_links = links.checkout()?;
        let root_slot = roots.checkout()?.share();
        let link = Link {
            address: root_slot.address(),
            child: Child::Prepared(root_slot.downgrade()?),
        };
        let root = Cancellation {
            state: Node::prepared(root_slot),
        };
        {
            let mut root_children = root.state.children.lock();
            root_children.prepared = Some(root_links);
            root_children.return_when_empty = false;
        }
        let ParentLink::Linked(root_parent) = &root.state.parent else {
            return Err(MemoryError::UnsupportedRunContract);
        };
        let previous = root_parent
            .lock()
            .replace(Parent::Anchor(parent.try_clone()?));
        drop(previous);
        let requested = {
            let mut children_gate = parent.state.children.lock();
            if parent.is_requested() {
                true
            } else {
                if children_gate.prepared.is_none() {
                    children_gate.prepared = Some(parent_links.checkout()?);
                    children_gate.return_when_empty = true;
                }
                children_gate
                    .prepared
                    .as_mut()
                    .ok_or(MemoryError::ConstructionUnbound)?
                    .push(link)
                    .map_err(|_| MemoryError::NoSlot)?;
                false
            }
        };
        if requested {
            // Release parent anchor and link list immediately since parent is already requested.
            let _ = root.request();
            let detached = root.state.detach();
            drop(detached);
        }
        Ok(LoaderCancellation {
            children: LoaderChildren::Provisioned(children),
            root,
        })
    }

    // Ordinary root reservation waits only for the short slot-metadata gate;
    // no free cancellation state still returns NoSlot without waiting.
    /// Checks out a detached state after acquiring its slot metadata gate.
    pub(crate) fn reserve_detached(&self) -> Result<Cancellation, MemoryError> {
        Ok(Cancellation {
            state: Node::prepared(self.children.checkout()?.share()),
        })
    }

    /// Link one selected state directly to its parent. The first direct child
    /// leases a link list and the last one returns it when the parent has no
    /// supplied list of its own.
    #[cfg(test)]
    pub(crate) fn reserve_linked(
        &self,
        parent: &Cancellation,
    ) -> Result<Cancellation, MemoryError> {
        self.reserve_linked_with(parent, true)
    }

    // Match ordinary detached admission. Metadata contention must not reject
    // work when a cancellation slot is available.
    /// Links a prepared child while permitting a wait for slot metadata access.
    pub(crate) fn reserve_linked_ordinary(
        &self,
        parent: &Cancellation,
    ) -> Result<Cancellation, MemoryError> {
        self.reserve_linked_with(parent, false)
    }

    /// Admits the child and publishes its link under the parent's propagation gate.
    fn reserve_linked_with(
        &self,
        parent: &Cancellation,
        nonblocking: bool,
    ) -> Result<Cancellation, MemoryError> {
        let state = if nonblocking {
            self.children.try_checkout()?
        } else {
            self.children.checkout()?
        }
        .share();
        let link = Link {
            address: state.address(),
            child: Child::Prepared(state.downgrade()?),
        };
        let child = Cancellation {
            state: Node::prepared(state),
        };
        let ParentLink::Linked(child_parent) = &child.state.parent else {
            return Err(MemoryError::UnsupportedRunContract);
        };
        let previous = child_parent
            .lock()
            .replace(Parent::Anchor(parent.try_clone()?));
        drop(previous);
        let requested = {
            let mut children = parent.state.children.lock();
            if parent.is_requested() {
                true
            } else {
                if children.prepared.is_none() {
                    let links = self
                        .links
                        .as_ref()
                        .ok_or(MemoryError::MissingRuntimeStorage)?;
                    let links = if nonblocking {
                        links.try_checkout()?
                    } else {
                        links.checkout()?
                    };
                    children.prepared = Some(links);
                    children.return_when_empty = true;
                }
                children
                    .prepared
                    .as_mut()
                    .ok_or(MemoryError::ConstructionUnbound)?
                    .push(link)
                    .map_err(|_| MemoryError::NoSlot)?;
                false
            }
        };
        if requested {
            let _ = child.request();
        }
        Ok(child)
    }

    /// Retains the state, anchor root, and optional link pools without copying their contents.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            children: self.children.try_clone()?,
            roots: self.roots.as_ref().map(SlotPool::try_clone).transpose()?,
            links: self.links.as_ref().map(SlotPool::try_clone).transpose()?,
            parent_links: self
                .parent_links
                .as_ref()
                .map(SlotPool::try_clone)
                .transpose()?,
        })
    }
}

/// Cancellation root and child-storage authority for one loader execution.
pub struct LoaderCancellation {
    /// Storage policy used when creating loader child cancellation nodes.
    children: LoaderChildren,
    /// Loader-local cancellation node linked to its parent.
    root: Cancellation,
}

/// Source of child cancellation records for a loader.
enum LoaderChildren {
    /// Ordinary independently owned cancellation records.
    Ordinary,
    /// Pre-provisioned state cells for child records.
    Provisioned(/** Pre-provisioned pool of child state slots. */ SlotPool<'static, State>),
    /// Prepared linked-node bank retained by the loader.
    Linked(/** Prepared bank with state and link-vector admission. */ PreparedCancellationBank),
}

impl LoaderCancellation {
    /// Binds an ordinary loader root that allocates its children on demand.
    pub(crate) fn ordinary(parent: &Cancellation) -> Result<Self, MemoryError> {
        Ok(Self {
            children: LoaderChildren::Ordinary,
            root: parent.try_child()?,
        })
    }

    /// Binds a prepared loader root through the provided linked-node bank.
    pub(crate) fn linked(
        parent: &Cancellation,
        bank: &PreparedCancellationBank,
    ) -> Result<Self, MemoryError> {
        let children = LoaderChildren::Linked(bank.try_clone()?);
        let root = bank.reserve_linked_ordinary(parent)?;
        Ok(Self { children, root })
    }

    /// Admits a loader child under the root's selected storage policy.
    pub(crate) fn child(&self) -> Result<Cancellation, MemoryError> {
        let bank = match &self.children {
            LoaderChildren::Ordinary => return self.root.try_child(),
            LoaderChildren::Linked(bank) => return bank.reserve_linked_ordinary(&self.root),
            LoaderChildren::Provisioned(bank) => bank,
        };
        let state = bank.checkout()?.share();
        let link = Link {
            address: state.address(),
            child: Child::Prepared(state.downgrade()?),
        };
        let child = Cancellation {
            state: Node::prepared(state),
        };
        let ParentLink::Linked(parent) = &child.state.parent else {
            return Err(MemoryError::UnsupportedRunContract);
        };
        let anchor = Parent::Anchor(self.root.try_clone()?);
        let displaced = parent.lock().replace(anchor);
        drop(displaced);
        let requested = {
            let mut children = self.root.state.children.lock();
            if self.root.is_requested() {
                true
            } else {
                let links = children
                    .prepared
                    .as_mut()
                    .ok_or(MemoryError::ConstructionUnbound)?;
                links.push(link).map_err(|_| MemoryError::NoSlot)?;
                false
            }
        };
        if requested {
            let _ = child.request();
        }
        Ok(child)
    }

    /// Requests cancellation for the loader root and its descendants.
    pub(crate) fn request(&self) -> bool {
        self.root.request()
    }

    /// Unregisters the loader root from its parent.
    pub(crate) fn unlink(&self) {
        self.root.unlink();
    }
}

#[cfg(test)]
/// Tests cancellation admission, notification, and retirement in prepared storage.
mod prepared_tests;
