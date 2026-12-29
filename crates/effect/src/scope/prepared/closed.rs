//! Pre-held close observation on the SAME Inner phase gate. No `Event::listen`,
//! Box, new waiter allocation or late fallible owner clone occurs during polling.
use super::{Inner, Phase, PreparedScope, ScopeCloseStatus, ScopeLink};
use crate::PreparedRunContext;
use crate::memory::{FramePool, MemoryError, SharedRuntimeFrame};
use std::alloc::Layout;
use std::cell::UnsafeCell;
use std::future::Future;
use std::pin::Pin;
use std::ptr::NonNull;
use std::task::{Context, Poll, Waker};

#[derive(Clone, Copy, PartialEq, Eq)]
/// Intrusive waiter membership state, changed only under the scope phase gate.
enum Mode {
    /// Node has neither phase-list membership nor queued notification ownership.
    Idle,
    /// Node is registered on the scope's waiter list under its phase gate.
    Linked,
    /// Node has been detached for notification while retaining its self anchor.
    Queued,
}
/// Waiter-list links and self anchor used to keep queued notification records alive.
struct Links {
    /// Next pre-admitted control frame or intrusive waiter link in traversal order.
    next: Option<NonNull<Node>>,
    /// Whether the waiter is unlinked, linked under the phase gate, or queued for notification.
    mode: Mode,
    /// Already-created waker reused by the driver without a new retain for each poll.
    waker: Option<Waker>,
    /// Pre-held self owner retaining a linked or queued waiter node.
    anchor: Option<SharedRuntimeFrame>,
}
// SAFETY: the owned waker and frame anchor are Send. The next pointer is
// non-owning; its target is retained by an anchor, and access is serialized by
// the owning Inner state gate.
unsafe impl Send for Links {}
/// Stable waiter node whose intrusive metadata is accessed under the scope phase gate.
struct Node {
    /// Intrusive metadata mutated only while holding the owning scope's phase gate.
    links: UnsafeCell<Links>,
}
// SAFETY: links are accessed only under the owning Inner state gate. The typed
// frame is Send+Sync and its pre-held self anchor retains every registered/queued
// node. No shared reference exposes link mutation to a caller.
unsafe impl Sync for Node {}
/// Intrusive list of pre-reserved close observers linked under the canonical phase gate.
pub(in crate::scope) struct Waiters {
    /// Head of the intrusive list whose nodes retain their own backing anchors.
    head: Option<NonNull<Node>>,
}
// SAFETY: protected by Inner.state; all listed nodes retain their own Send+Sync
// frame anchors until unlink or notification outside the phase gate completes.
unsafe impl Send for Waiters {}
impl Waiters {
    /// Creates the value from the supplied owners without starting its deferred business callback.
    pub(in crate::scope) const fn new() -> Self {
        Self { head: None }
    }
}
/// Prepared or ordinary publication/context authority for the same close lifecycle.
pub(super) enum CloseContext<V: Send + 'static, E: Send + 'static> {
    /// Counted prepared backing retaining the selected physical generation.
    Prepared(
        /** Owned payload whose lifetime is retained by this variant or adapter. */
        PreparedRunContext<V, E>,
    ),
    /// Ordinary scope/context ownership using the same canonical lifecycle protocol.
    Ordinary(
        /** Owned payload whose lifetime is retained by this variant or adapter. */
        crate::internal::runtime::Context,
    ),
}
impl<V: Send + 'static, E: Send + 'static> CloseContext<V, E> {
    /// Fallibly retains the same backing owners without creating a new scope or resource generation.
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Prepared(context) => Ok(Self::Prepared(context.try_clone()?)),
            Self::Ordinary(context) => Ok(Self::Ordinary(context.try_capture()?)),
        }
    }
    /// Publishes once to the active receiver; a withdrawn receiver rejects the outcome outside the lock.
    pub(super) fn publish<A: Send + 'static>(
        &self,
        outcome: crate::Exit<A, E>,
    ) -> crate::Exit<A, E> {
        match self {
            Self::Prepared(context) => context.publish(outcome),
            Self::Ordinary(context) => crate::internal::runtime::publish(outcome, context),
        }
    }
    /// Checks out an optional diagnostic reservation from the explicitly selected panic pool.
    pub(super) fn reserve_panic(
        &self,
    ) -> Result<Option<crate::PreparedPanicReservation>, MemoryError> {
        match self {
            Self::Prepared(context) => context.reserve_panic(),
            Self::Ordinary(_) => Ok(None),
        }
    }
}
/// Prepared waiter payload retaining the scope and context until its node is retired.
struct Record<H: Send + 'static, E: Send + 'static> {
    /// Stable waiter node retained by the prepared record frame.
    node: Node,
    /// Retained identity of the scope whose lifecycle governs this operation.
    scope: ScopeLink<E>,
    // Waker/payload and retained scope destruct BEFORE actual root/node owner.
    /// Context ownership kept alive through waiter or terminal destruction.
    _context: H,
}
/// Borrows the canonical scope state retained by this ownership adapter.
fn inner<H: Send + 'static, E: Send + 'static>(record: &SharedRuntimeFrame) -> &Inner<E> {
    // SAFETY: reservation installs exactly this Record and matching accessor.
    unsafe {
        record
            .pointer()
            .cast::<Record<H, E>>()
            .as_ref()
            .scope
            .inner()
    }
}
/// One owned, physically reserved close observation. Readiness/Drop does not
/// acknowledge a native job; it observes canonical Scope phase/status only.
pub struct PreparedCloseWait<E: Send + 'static> {
    /// Counted prepared record containing the waiter node and retained scope identity.
    record: SharedRuntimeFrame,
    /// Pre-held self anchor transferred to the waiter list without retaining during polling.
    spare: Option<SharedRuntimeFrame>,
    /// Stable waiter node retained by the prepared record frame.
    node: NonNull<Node>,
    /// Retained scope state preserving this generation through settlement and batch return.
    inner: for<'a> fn(&'a SharedRuntimeFrame) -> &'a Inner<E>,
    /// Cached close status returned on subsequent polls after readiness.
    result: Option<ScopeCloseStatus>,
}
// SAFETY: the raw node belongs to this retained Send+Sync frame; every access is
// serialized by its retained scope phase gate, including unlink/notification.
unsafe impl<E: Send + 'static> Send for PreparedCloseWait<E> {}
impl<E: Send + 'static> Unpin for PreparedCloseWait<E> {}
impl<E: Send + 'static> PreparedCloseWait<E> {
    #[must_use]
    /// Returns the exact typed waiter-record layout for the selected context payload.
    pub const fn layout<V: Send + 'static>() -> Layout {
        Layout::new::<Record<CloseContext<V, E>, E>>()
    }
    /// Provisions the selected typed backing and ownership before any operation is admitted.
    pub(super) fn prepare<V: Send + 'static>(
        scope: ScopeLink<E>,
        frames: &FramePool<'static>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<Self, MemoryError> {
        Self::prepare_context(scope, frames, &CloseContext::Prepared(context.try_clone()?))
    }
    /// Retains publication context and installs a waiter record before any close polling.
    pub(super) fn prepare_context<V: Send + 'static>(
        scope: ScopeLink<E>,
        frames: &FramePool<'static>,
        context: &CloseContext<V, E>,
    ) -> Result<Self, MemoryError> {
        Self::prepare_record(scope, frames, context.try_clone()?)
    }

    /// Installs a close waiter with no extra publication context, using the caller's selected frames.
    pub(in crate::scope) fn prepare_join(
        scope: ScopeLink<E>,
        frames: &FramePool<'static>,
    ) -> Result<Self, MemoryError> {
        Self::prepare_record(scope, frames, ())
    }

    /// Places the waiter node and retained scope in a stable shared frame and pre-holds its registration anchor.
    fn prepare_record<H: Send + Sync + 'static>(
        scope: ScopeLink<E>,
        frames: &FramePool<'static>,
        context: H,
    ) -> Result<Self, MemoryError> {
        let reserved = frames.reserve::<Record<H, E>>()?;
        let record = reserved.share(Record {
            node: Node {
                links: UnsafeCell::new(Links {
                    next: None,
                    mode: Mode::Idle,
                    waker: None,
                    anchor: None,
                }),
            },
            scope,
            _context: context,
        });
        let spare = record.try_clone()?;
        // SAFETY: exact initialized Record layout. This shared origin never
        // creates an aggregate mutable reborrow over queued/link metadata.
        let node = unsafe {
            NonNull::new_unchecked(std::ptr::addr_of_mut!(
                (*record.pointer().cast::<Record<H, E>>().as_ptr()).node
            ))
        };
        Ok(Self {
            record,
            spare: Some(spare),
            node,
            inner: inner::<H, E>,
            result: None,
        })
    }
    /// Removes a linked waiter under the phase gate, then destroys its waker and anchor outside the lock.
    fn unlink(&mut self) {
        let inner = (self.inner)(&self.record);
        let (waker, anchor) = {
            let mut state = inner.state.lock();
            // SAFETY: this record retains node; the phase gate serializes links.
            let mode = unsafe { (*self.node.as_ref().links.get()).mode };
            let result = if mode == Mode::Linked {
                let mut current = state.prepared_waiters.head;
                let mut previous: Option<NonNull<Node>> = None;
                while let Some(node) = current {
                    // SAFETY: every linked node has its registry anchor.
                    let next = unsafe { (*node.as_ref().links.get()).next };
                    if node == self.node {
                        if let Some(previous) = previous {
                            unsafe {
                                (*previous.as_ref().links.get()).next = next;
                            }
                        } else {
                            state.prepared_waiters.head = next;
                        }
                        break;
                    }
                    previous = current;
                    current = next;
                }
                let links = unsafe { &mut *self.node.as_ref().links.get() };
                links.mode = Mode::Idle;
                links.next = None;
                (links.waker.take(), links.anchor.take())
            } else {
                // A detached notification owns queued links/anchor until pop.
                // Removing its Waker does not free a still-queued record.
                let links = unsafe { &mut *self.node.as_ref().links.get() };
                (links.waker.take(), None)
            };
            drop(state);
            result
        };
        crate::defect::drop_observer_waker(waker);
        drop(anchor);
    }
}
impl<E: Send + 'static> Future for PreparedCloseWait<E> {
    /// Terminal `ScopeCloseStatus` value produced when this future becomes ready.
    type Output = ScopeCloseStatus;
    /// Returns cached closed status when ready; otherwise clones the caller waker outside the phase gate and transfers its pre-held anchor into the waiter list without a late reservation.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        if let Some(result) = this.result {
            return Poll::Ready(result);
        }
        // Executor cloning can allocate/panic externally; it is not a blanket
        // library zero-allocation guarantee and NEVER occurs under a scope gate.
        let next = cx.waker().clone();
        let inner = (this.inner)(&this.record);
        let (ready, old) = {
            let mut state = inner.state.lock();
            // SAFETY: owned node and same phase gate as registration/settlement.
            let links = unsafe { &mut *this.node.as_ref().links.get() };
            if links.mode == Mode::Idle && this.spare.is_some() {
                links.anchor = this.spare.take();
                links.next = state.prepared_waiters.head;
                links.mode = Mode::Linked;
                state.prepared_waiters.head = Some(this.node);
            }
            // Arm before checking under the SAME settlement gate. Idle without
            // a spare can only mean a Closed-phase notifier already popped us;
            // that single-use observation must never re-link without an anchor.
            let old = links.waker.replace(next);
            ((state.phase == Phase::Closed).then_some(state.status), old)
        };
        crate::defect::drop_observer_waker(old);
        if let Some(result) = ready {
            this.unlink();
            this.result = Some(result);
            Poll::Ready(result)
        } else {
            Poll::Pending
        }
    }
}
impl<E: Send + 'static> Drop for PreparedCloseWait<E> {
    /// Unlinks this observer before releasing its waiter record and retained scope identity.
    fn drop(&mut self) {
        self.unlink();
    }
}
impl<E: Send + 'static> PreparedScope<E> {
    /// Acquire actual waiter/frame/scope/root ownership before business work.
    /// Polling never allocates a System Event listener or acquires a new owner.
    ///
    /// # Errors
    ///
    /// Returns scope/context retention or close-wait frame reservation refusal.
    /// No close observation is published on refusal.
    pub fn reserve_closed<V: Send + 'static>(
        &self,
        frames: &FramePool<'static>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<PreparedCloseWait<E>, MemoryError> {
        PreparedCloseWait::prepare(
            ScopeLink::Prepared(self.inner.try_clone()?),
            frames,
            context,
        )
    }
}

/// Collector that drains all notifications before resuming the first captured panic.
struct WakeFailures {
    /// First captured failure or first-poll state retained by this test/notification driver.
    first: Option<Box<dyn std::any::Any + Send>>,
    /// Whether the first captured notification panic should be resumed after draining.
    propagate: bool,
}
impl WakeFailures {
    /// Retains the first notification panic while allowing the remaining queued callbacks to run.
    fn capture(&mut self, callback: impl FnOnce()) {
        if let Err(payload) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(callback)) {
            if self.propagate && self.first.is_none() {
                self.first = Some(payload);
            } else {
                crate::defect::retire_panic_payload(payload);
            }
        }
    }
    /// Completes the retained notification/cleanup work after its synchronous callbacks have settled.
    fn finish(self) {
        if let Some(payload) = self.first {
            std::panic::resume_unwind(payload);
        }
    }
}

/// Detached close-waiter list drained outside the scope phase lock.
struct Notify<'a, E: Send + 'static> {
    /// Retained scope state preserving this generation through settlement and batch return.
    inner: &'a Inner<E>,
    /// Head of the intrusive list whose nodes retain their own backing anchors.
    head: Option<NonNull<Node>>,
}
impl<E: Send + 'static> Notify<'_, E> {
    /// Drives the admitted acquisition or detached notification list while preserving its pre-held owners.
    fn run(&mut self) {
        let mut failures = WakeFailures {
            first: None,
            propagate: !std::thread::panicking(),
        };
        while let Some(node) = self.head {
            let (waker, anchor) = {
                let _state = self.inner.state.lock();
                // SAFETY: queued nodes each retain their anchor until this pop;
                // phase gate serializes unregister and this ownership transfer.
                let links = unsafe { &mut *node.as_ref().links.get() };
                self.head = links.next.take();
                links.mode = Mode::Idle;
                (links.waker.take(), links.anchor.take())
            };
            // The anchor keeps this record alive throughout the external wake.
            // Retire it in a separate catch after the wake has fully settled.
            if let Some(waker) = waker {
                failures.capture(|| waker.wake());
            }
            failures.capture(|| drop(anchor));
        }
        failures.finish();
    }
}
/// Publishes the sticky readiness predicate before notifying the waiting driver or worker.
pub(in crate::scope) fn notify<E: Send + 'static>(inner: &Inner<E>) {
    let head = {
        let mut state = inner.state.lock();
        let head = state.prepared_waiters.head.take();
        let mut current = head;
        while let Some(node) = current {
            // SAFETY: phase gate and registry anchors protect the entire list.
            let links = unsafe { &mut *node.as_ref().links.get() };
            links.mode = Mode::Queued;
            current = links.next;
        }
        drop(state);
        head
    };
    let mut notify = Notify { inner, head };
    notify.run();
}
/// Run prepared notifications even if an existing external Event wake unwinds.
pub(in crate::scope) struct NotifyOnDrop<'a, E: Send + 'static> {
    /// Retained scope state preserving this generation through settlement and batch return.
    pub(in crate::scope) inner: &'a Inner<E>,
}
impl<E: Send + 'static> Drop for NotifyOnDrop<'_, E> {
    /// Retires this affine owner, withdrawing observation or invalidating abandoned state before its backing is released.
    fn drop(&mut self) {
        notify(self.inner);
    }
}

#[cfg(test)]
/// Checks that notification draining continues through a wake panic before resuming it.
mod notify_tests {
    use super::*;
    use crate::memory::{Bytes, MemoryPlan, Partition, RegionId};
    use crate::scope::{Scope, storage::FinalizerBatch};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::task::Wake;

    /// Notification fixture recording every attempted wake while optionally injecting a panic.
    struct CountedWake {
        /// Shared invocation count used to check one-shot or wake behavior.
        calls: Arc<AtomicUsize>,
        /// Optional panic or failure injected by the contract-check fixture.
        failure: Option<&'static str>,
    }
    impl Wake for CountedWake {
        /// Records the test notification and runs its selected failure injection.
        fn wake(self: Arc<Self>) {
            self.calls.fetch_add(1, Ordering::SeqCst);
            if let Some(failure) = self.failure {
                std::panic::resume_unwind(Box::new(failure));
            }
        }
    }

    #[test]
    /// Verifies prepared close notify drains all waiters before resuming first panic.
    fn prepared_close_notify_drains_all_waiters_before_resuming_first_panic()
    -> Result<(), MemoryError> {
        let region = RegionId(0);
        let bytes = Bytes::new(64 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = MemoryPlan::new(bytes, &partitions)?
            .metadata(region)?
            .prepare()?;
        let scopes = memory.slots(region, 1, |_| {
            Ok(Scope::<()>::new_prepared_inner(FinalizerBatch::Empty))
        })?;
        let inner = scopes.checkout()?.share();
        let frames = memory.frames(region, 3, Layout::new::<Record<(), ()>>())?;
        let mut healthy =
            PreparedCloseWait::prepare_join(ScopeLink::Prepared(inner.try_clone()?), &frames)?;
        let mut second =
            PreparedCloseWait::prepare_join(ScopeLink::Prepared(inner.try_clone()?), &frames)?;
        let mut first =
            PreparedCloseWait::prepare_join(ScopeLink::Prepared(inner.try_clone()?), &frames)?;
        let healthy_calls = Arc::new(AtomicUsize::new(0));
        let second_calls = Arc::new(AtomicUsize::new(0));
        let first_calls = Arc::new(AtomicUsize::new(0));
        let healthy_waker = Waker::from(Arc::new(CountedWake {
            calls: Arc::clone(&healthy_calls),
            failure: None,
        }));
        let second_waker = Waker::from(Arc::new(CountedWake {
            calls: Arc::clone(&second_calls),
            failure: Some("second close wake panic"),
        }));
        let first_waker = Waker::from(Arc::new(CountedWake {
            calls: Arc::clone(&first_calls),
            failure: Some("first close wake panic"),
        }));
        assert!(
            Pin::new(&mut healthy)
                .poll(&mut Context::from_waker(&healthy_waker))
                .is_pending()
        );
        assert!(
            Pin::new(&mut second)
                .poll(&mut Context::from_waker(&second_waker))
                .is_pending()
        );
        assert!(
            Pin::new(&mut first)
                .poll(&mut Context::from_waker(&first_waker))
                .is_pending()
        );
        inner.state.lock().phase = Phase::Closed;
        let failure = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| notify(&inner)));
        assert!(matches!(failure, Err(payload)
            if payload.downcast_ref::<&str>() == Some(&"first close wake panic")));
        assert_eq!(first_calls.load(Ordering::SeqCst), 1);
        assert_eq!(second_calls.load(Ordering::SeqCst), 1);
        assert_eq!(healthy_calls.load(Ordering::SeqCst), 1);
        let mut context = Context::from_waker(Waker::noop());
        assert_eq!(
            Pin::new(&mut first).poll(&mut context),
            Poll::Ready(ScopeCloseStatus::Clean)
        );
        assert_eq!(
            Pin::new(&mut second).poll(&mut context),
            Poll::Ready(ScopeCloseStatus::Clean)
        );
        assert_eq!(
            Pin::new(&mut healthy).poll(&mut context),
            Poll::Ready(ScopeCloseStatus::Clean)
        );
        drop((first, second, healthy));
        assert_eq!(frames.active(), 0);
        Ok(())
    }
}
