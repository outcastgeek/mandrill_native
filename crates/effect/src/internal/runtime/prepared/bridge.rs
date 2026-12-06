//! Typed cross-root ownership, erased only after reserving the concrete capture.
//! Notification and terminal reclamation use the existing intrusive frame drain.
use super::context::{Domain, Id, ListenerId};
use super::{PreparedRunContext, Root};
use crate::memory::{
    Bytes, FramePool, MemoryError, PreparedMemory, RegionId, RuntimeFrame, SharedSlot,
};
use std::alloc::Layout;

/// Retained view keeping the corresponding backing alive.
pub(super) struct View<'a> {
    /// Domain retaining the actual prepared context used by this bridge.
    pub domain: &'a Domain,
    /// Identity of the retained context within the bridge domain.
    pub id: Id,
}
/// Retained bridge to the selected remote context.
pub(super) struct Remote {
    /// Ownership handle keeping the referenced backing alive.
    owner: RuntimeFrame,
    /// View retaining the backing while exposing shared access.
    view: for<'a> fn(&'a RuntimeFrame) -> View<'a>,
    /// Callback attaching ownership to the selected output.
    attach: fn(&mut RuntimeFrame, Id),
    /// Callback used to retire the owned payload.
    retire: fn(&mut RuntimeFrame),
}
impl Remote {
    /// Borrow or retain the selected access view.
    pub(super) fn view(&self) -> View<'_> {
        (self.view)(&self.owner)
    }
    /// Attach ownership to the retained record.
    pub(super) fn attach(&mut self, id: Id) {
        (self.attach)(&mut self.owner, id);
    }
    /// Retire the retained state after its work is settled.
    pub(super) fn retire(&mut self) {
        (self.retire)(&mut self.owner);
    }
}
// SAFETY: only prepare constructs Remote, with a Sync Capture. It is immutable
// while a node reference exists; attach precedes publication, retire follows the
// last reference, and its RuntimeFrame exclusively owns capture destruction.
unsafe impl Sync for Remote {}

/// Retained bridge data for dispatching into the selected context.
pub(super) struct Dispatch {
    /// Ownership handle keeping the referenced backing alive.
    owner: RuntimeFrame,
    /// Control or callback used to invoke the selected operation.
    invoke: fn(RuntimeFrame),
}
impl Dispatch {
    /// Record the event and wake the associated observer.
    pub(super) fn fire(self) {
        (self.invoke)(self.owner);
    }
}
/// Owns the notification callback until it can wake the observer.
struct Notify<A: Send + 'static, E: Send + 'static> {
    /// Whether this owner must perform cleanup on drop.
    armed: bool,
    /// Root record that owns this invocation and its runtime state.
    root: SharedSlot<'static, Root<A, E>>,
}
impl<A: Send + 'static, E: Send + 'static> Drop for Notify<A, E> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        if self.armed {
            self.root.contexts.notify();
        }
    }
}
/// Consume a queued bridge notification and deliver it to the target context.
fn fire<A: Send + 'static, E: Send + 'static>(owner: RuntimeFrame) {
    // SAFETY: this function pointer is installed only alongside the exact Notify
    // reservation below. The unique, never-pinned capture has no live projection.
    unsafe {
        (*owner.pointer().cast::<Notify<A, E>>().as_ptr()).armed = true;
    }
    // Drop enqueues, not recursively calls another domain. Notify's root owner
    // remains inside its cell until callback/destructor and unlink complete.
    drop(owner);
}
/// Controls kept alive until terminal settlement completes.
struct Settlement<A: Send + 'static, E: Send + 'static> {
    /// Identity of the context or listener retained by this state.
    id: Option<Id>,
    /// Whether this owner must perform cleanup on drop.
    armed: bool,
    /// Root record that owns this invocation and its runtime state.
    root: SharedSlot<'static, Root<A, E>>,
}
impl<A: Send + 'static, E: Send + 'static> Drop for Settlement<A, E> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        if self.armed
            && let Some(id) = self.id
        {
            self.root.contexts.finish_releasing(id);
        }
    }
}
/// Backing retained while capturing the selected execution context.
struct Capture<TA: Send + 'static, TE: Send + 'static, SA: Send + 'static, SE: Send + 'static> {
    /// Cancellation listener retained until notification or removal.
    listener: Option<ListenerId>,
    // Source data/context destruction precedes terminal target-node ownership.
    /// Source operation or backing from which this transition derives.
    source: PreparedRunContext<SA, SE>,
    /// Ownership retained until terminal settlement.
    settlement: Settlement<TA, TE>,
}
impl<TA: Send + 'static, TE: Send + 'static, SA: Send + 'static, SE: Send + 'static> Drop
    for Capture<TA, TE, SA, SE>
{
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        if let Some(listener) = self.listener.take() {
            self.source.root.contexts.unlink(listener);
        }
    }
}
/// Borrow the exact target or source view from a live typed bridge capture.
fn view<TA: Send + 'static, TE: Send + 'static, SA: Send + 'static, SE: Send + 'static>(
    owner: &RuntimeFrame,
) -> View<'_> {
    // SAFETY: exact typed reservation/vtable pairing, immutable initialized
    // capture, retained by the parent's strong node reference.
    let capture = unsafe { owner.pointer().cast::<Capture<TA, TE, SA, SE>>().as_ref() };
    View {
        domain: &capture.source.root.contexts,
        id: capture.source.id,
    }
}
/// Initialize the bridge's retained target identity before publication.
fn attach<TA: Send + 'static, TE: Send + 'static, SA: Send + 'static, SE: Send + 'static>(
    owner: &mut RuntimeFrame,
    id: Id,
) {
    // SAFETY: exact never-pinned type, before publishing any node/view.
    unsafe {
        (*owner.pointer().cast::<Capture<TA, TE, SA, SE>>().as_ptr())
            .settlement
            .id = Some(id);
    }
}
/// Retire the exact typed bridge capture after its exposed views end.
fn retire<TA: Send + 'static, TE: Send + 'static, SA: Send + 'static, SE: Send + 'static>(
    owner: &mut RuntimeFrame,
) {
    // SAFETY: exact type, after all node/view references have ended. Terminal
    // settlement stays in this SAME capture through source payload destruction.
    unsafe {
        (*owner.pointer().cast::<Capture<TA, TE, SA, SE>>().as_ptr())
            .settlement
            .armed = true;
    }
}
/// Separate physical source/notification lanes: a completed notification cannot
/// let another source link bypass the declared bridge-owner quota.
pub(super) struct Storage {
    /// Sources retained for subsequent observation.
    sources: FramePool<'static>,
    /// Notifications retained for delivery outside the metadata gate.
    notifications: FramePool<'static>,
}
impl Storage {
    /// Access or size the payload associated with this owner.
    pub(super) fn payload<A: Send + 'static, E: Send + 'static>(
        count: usize,
    ) -> Result<Bytes, MemoryError> {
        FramePool::storage_bytes(count, Layout::new::<Capture<A, E, A, E>>())?.checked_add(
            FramePool::storage_bytes(count, Layout::new::<Notify<A, E>>())?,
        )
    }
    /// Prepare the backing needed by this operation before it starts.
    pub(super) fn prepare<A: Send + 'static, E: Send + 'static>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        count: usize,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            sources: memory.frames(region, count, Layout::new::<Capture<A, E, A, E>>())?,
            notifications: memory.frames(region, count, Layout::new::<Notify<A, E>>())?,
        })
    }
    /// Check whether either prepared bridge pool still has active records.
    pub(super) fn in_use(&self) -> bool {
        self.sources.active() != 0 || self.notifications.active() != 0
    }
}
/// Admit the source and notification backing for a bridge between retained roots.
pub(super) fn prepare<
    TA: Send + 'static,
    TE: Send + 'static,
    SA: Send + 'static,
    SE: Send + 'static,
>(
    target: &PreparedRunContext<TA, TE>,
    source: &PreparedRunContext<SA, SE>,
    cancellation: bool,
) -> Result<Remote, MemoryError> {
    // Every concrete capture/callback/owner is obtained before registration or
    // any native factory dispatch; all refusal paths retain rollback ownership.
    let capture = target
        .root
        .bridges
        .sources
        .reserve::<Capture<TA, TE, SA, SE>>()?;
    let notify = if cancellation {
        Some(
            target
                .root
                .bridges
                .notifications
                .reserve::<Notify<TA, TE>>()?,
        )
    } else {
        None
    };
    let source = source.try_clone()?;
    let settlement = Settlement {
        id: None,
        armed: false,
        root: target.root.try_clone()?,
    };
    let notification = match notify {
        Some(reservation) => Some(Dispatch {
            owner: reservation.erase(Notify {
                armed: false,
                root: target.root.try_clone()?,
            }),
            invoke: fire::<TA, TE>,
        }),
        None => None,
    };
    let mut value = Capture {
        listener: None,
        source,
        settlement,
    };
    if let Some(notification) = notification {
        let listener = value.source.root.contexts.listener(value.source.id)?;
        value.listener = Some(listener);
        // Store the unregister owner BEFORE binding can observe a raced request
        // and dispatch a callback; unwind therefore cannot leave registration.
        value
            .source
            .root
            .contexts
            .bind_bridge(listener, notification);
    }
    Ok(Remote {
        owner: capture.erase(value),
        view: view::<TA, TE, SA, SE>,
        attach: attach::<TA, TE, SA, SE>,
        retire: retire::<TA, TE, SA, SE>,
    })
}
