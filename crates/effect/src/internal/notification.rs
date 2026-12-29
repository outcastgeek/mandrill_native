//! Wakeup delivery outside synchronization boundaries.

use crate::memory::{FramePool, MemoryError, MetadataLock, SharedFrameValue};
use event_listener::Event;
use std::sync::atomic::Ordering;
use std::task::{Context as TaskContext, Poll};

/// Broadcast a persisted state change to every currently registered listener.
///
/// # Parameters
/// - `event` (`&Event`): Typed event identity and payload submitted to the journal.
///
/// # Returns
/// Type: `()`.
pub fn notify_all(event: &Event) {
    // Event::notify(n) ensures at least n registered listeners are notified.
    // usize::MAX covers every representable listener count: this is the
    // dependency's broadcast contract, not a chosen capacity or tuning value.
    // Late listeners inspect persisted state after registering their listener.
    // See event-listener's crate-level broadcast example and Event::notify docs.
    event.notify(usize::MAX);
}

/// Intrusive link to a retained observer registration.
type WaiterLink = Option<SharedFrameValue<FramedWaiter>>;

/// Waiter whose registration is retained in its admitted frame.
struct FramedWaiter {
    /// Continuation or linked record reached after this state.
    next: MetadataLock<WaiterLink>,
    /// Whether notification has already been published.
    notified: std::sync::atomic::AtomicBool,
    /// Task notification to deliver when the state changes.
    waker: futures_util::task::AtomicWaker,
}

/// Registration ownership for a waiter retained in prepared notification storage.
pub struct FramedRegistration {
    /// Observer state retained until readiness or abandonment.
    waiter: SharedFrameValue<FramedWaiter>,
    /// Link retaining the referenced context or scope.
    link: SharedFrameValue<FramedWaiter>,
}

impl FramedRegistration {
    /// Admit the concrete backing required by this operation.
    pub(crate) fn reserve(frames: &FramePool<'static>) -> Result<Self, MemoryError> {
        let waiter = frames.reserve()?.initialize_shared(FramedWaiter {
            next: MetadataLock::new(None),
            notified: std::sync::atomic::AtomicBool::new(false),
            waker: futures_util::task::AtomicWaker::new(),
        });
        Ok(Self {
            link: waiter.try_clone()?,
            waiter,
        })
    }
}

/// Prepared notification owner linking retained listeners and their wake registrations.
pub struct FramedNotification {
    /// First entry in the current linked chain.
    head: MetadataLock<WaiterLink>,
}

impl FramedNotification {
    /// Initialize an empty instance of the corresponding control state.
    pub(crate) const fn new() -> Self {
        Self {
            head: MetadataLock::new(None),
        }
    }

    /// Register an observer for the selected event.
    pub(crate) fn listen(&self, registration: FramedRegistration) -> FramedListener<'_> {
        let FramedRegistration { waiter, link } = registration;
        self.head.with(|head| {
            *waiter.value().next.lock() = head.replace(link);
        });
        FramedListener {
            observers: self,
            waiter,
        }
    }

    /// Detach the current observers under the gate, then notify them outside it.
    pub(crate) fn notify_all(&self) {
        // Remove every current registration under the gate; wake callbacks
        // can immediately reenter fiber observation.
        Self::wake_pending(self.head.with(Option::take));
    }

    /// Wake detached observers and settle any panic after attempting their notifications.
    fn wake_pending(mut pending: WaiterLink) {
        while let Some(waiter) = pending.take() {
            let waiter = waiter.value();
            pending = waiter.next.with(Option::take);
            waiter.notified.store(true, Ordering::Release);
            // External wake failures cannot retract readiness or unwind into
            // delivery of the remaining already-detached observers.
            crate::defect::wake_observer(&waiter.waker);
        }
    }

    /// Detach the entry from the owning list.
    fn unlink(&self, target: &SharedFrameValue<FramedWaiter>) {
        let removed = self.head.with(|head| {
            let first = head.as_ref()?;
            if first.same_owner(target) {
                let removed = head.take();
                if let Some(node) = removed.as_ref() {
                    *head = node.value().next.with(Option::take);
                }
                return removed;
            }
            // SAFETY: holding `self.head` serializes all list mutations on
            // linked nodes; every node reachable from `head` remains retained
            // in stable frame storage for the duration of this critical section.
            let mut cursor: *const FramedWaiter = std::ptr::from_ref(first.value());
            loop {
                // SAFETY: `cursor` points to a linked node still retained by `head`.
                let current = unsafe { &*cursor };
                let mut next = current.next.lock();
                let candidate = next.as_ref()?;
                if candidate.same_owner(target) {
                    let removed = next.take();
                    if let Some(node) = removed.as_ref() {
                        *next = node.value().next.with(Option::take);
                    }
                    return removed;
                }
                cursor = std::ptr::from_ref(candidate.value());
            }
        });
        drop(removed);
    }
}

/// Listener ownership retaining its prepared notification and registration state.
pub struct FramedListener<'a> {
    /// Observers registered for the associated transition.
    observers: &'a FramedNotification,
    /// Observer state retained until readiness or abandonment.
    waiter: SharedFrameValue<FramedWaiter>,
}

impl FramedListener<'_> {
    /// Poll the active state, retaining unfinished work for the next wake.
    pub(crate) fn poll(&self, context: &TaskContext<'_>) -> Poll<()> {
        let waiter = self.waiter.value();
        waiter.waker.register(context.waker());
        if waiter.notified.load(Ordering::Acquire) {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    }

    /// Reuse the same cell after a settled notification detached it.
    pub(crate) fn recycle(self) -> Result<FramedRegistration, MemoryError> {
        // Reserve only the next list link; move the existing listener owner.
        // Refusal leaves Drop responsible for detaching the old registration.
        let link = self.waiter.try_clone()?;
        if !self.waiter.value().notified.load(Ordering::Acquire) {
            self.observers.unlink(&self.waiter);
        }
        let waker = self.waiter.value().waker.take();
        crate::defect::drop_observer_waker(waker);
        let this = std::mem::ManuallyDrop::new(self);
        // SAFETY: this consumed listener's Drop work is complete above. Move its
        // sole owned field once; its borrowed observer requires no destruction.
        let waiter = unsafe { std::ptr::read(&raw const this.waiter) };
        waiter.value().notified.store(false, Ordering::Release);
        Ok(FramedRegistration { waiter, link })
    }
}

impl Drop for FramedListener<'_> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        if !self.waiter.value().notified.load(Ordering::Acquire) {
            self.observers.unlink(&self.waiter);
        }
        let waker = self.waiter.value().waker.take();
        crate::defect::drop_observer_waker(waker);
    }
}

/// Prepared listener wake and panic-settlement checks.
#[cfg(test)]
mod framed_wake_tests {
    use super::*;
    use crate::memory::{Bytes, MemoryPlan, Partition, RegionId};
    use std::alloc::Layout;
    use std::sync::Arc;
    use std::sync::atomic::AtomicUsize;
    use std::task::{Wake, Waker};

    /// Reference-counted wake backing kept alive across raw waker transfers.
    struct CountedWake {
        /// Number of invocations observed by the fixture.
        calls: Arc<AtomicUsize>,
        /// Pool or reservation used to retain panic diagnostics.
        panics: bool,
    }
    impl Wake for CountedWake {
        /// Notify the retained observer that it can check for progress.
        fn wake(self: Arc<Self>) {
            self.calls.fetch_add(1, Ordering::SeqCst);
            if self.panics {
                std::panic::resume_unwind(Box::new("external observer wake panic"));
            }
        }
    }

    /// Verify that remaining observers settle after multiple wake callbacks panic.
    #[test]
    fn framed_notification_settles_all_after_two_observer_wake_panics() -> Result<(), MemoryError> {
        let region = RegionId(0);
        let bytes = Bytes::new(64 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = MemoryPlan::new(bytes, &partitions)?
            .metadata(region)?
            .prepare()?;
        let frames = memory.frames(region, 3, Layout::new::<FramedWaiter>())?;
        let notification = FramedNotification::new();
        // Registration is a stack: both failing observers precede the healthy one.
        let healthy = notification.listen(FramedRegistration::reserve(&frames)?);
        let first = notification.listen(FramedRegistration::reserve(&frames)?);
        let second = notification.listen(FramedRegistration::reserve(&frames)?);
        let healthy_calls = Arc::new(AtomicUsize::new(0));
        let first_calls = Arc::new(AtomicUsize::new(0));
        let second_calls = Arc::new(AtomicUsize::new(0));
        let healthy_waker = Waker::from(Arc::new(CountedWake {
            calls: Arc::clone(&healthy_calls),
            panics: false,
        }));
        let first_waker = Waker::from(Arc::new(CountedWake {
            calls: Arc::clone(&first_calls),
            panics: true,
        }));
        let second_waker = Waker::from(Arc::new(CountedWake {
            calls: Arc::clone(&second_calls),
            panics: true,
        }));
        assert!(
            healthy
                .poll(&TaskContext::from_waker(&healthy_waker))
                .is_pending()
        );
        assert!(
            first
                .poll(&TaskContext::from_waker(&first_waker))
                .is_pending()
        );
        assert!(
            second
                .poll(&TaskContext::from_waker(&second_waker))
                .is_pending()
        );
        notification.notify_all();
        assert_eq!(healthy_calls.load(Ordering::SeqCst), 1);
        assert_eq!(first_calls.load(Ordering::SeqCst), 1);
        assert_eq!(second_calls.load(Ordering::SeqCst), 1);
        let context = TaskContext::from_waker(Waker::noop());
        assert!(healthy.poll(&context).is_ready());
        assert!(first.poll(&context).is_ready());
        assert!(second.poll(&context).is_ready());
        notification.notify_all();
        assert_eq!(healthy_calls.load(Ordering::SeqCst), 1);
        assert_eq!(first_calls.load(Ordering::SeqCst), 1);
        assert_eq!(second_calls.load(Ordering::SeqCst), 1);
        drop((healthy, first, second));
        assert_eq!(frames.active(), 0);
        Ok(())
    }
}

/// Prepared listener retirement and unwind-preservation checks.
#[cfg(test)]
mod framed_drop_tests {
    use super::*;
    use crate::memory::{Bytes, MemoryPlan, Partition, RegionId};
    use std::alloc::Layout;
    use std::sync::Arc;
    use std::sync::atomic::AtomicUsize;
    use std::task::{Wake, Waker};

    /// Waker fixture whose destruction records an attempt and then panics.
    struct PanickingWakerDrop(#[doc = "Shared count of destruction attempts."] Arc<AtomicUsize>);
    impl Wake for PanickingWakerDrop {
        /// Notify the retained observer that it can check for progress.
        fn wake(self: Arc<Self>) {
            let _ = std::hint::black_box(self.0.load(Ordering::Relaxed));
        }
    }
    impl Drop for PanickingWakerDrop {
        /// Retire any resources or registrations still held by this owner.
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::SeqCst);
            std::panic::resume_unwind(Box::new("secondary observer destructor panic"));
        }
    }

    /// Verify that a listener preserves the primary unwind when its waker destructor panics.
    #[test]
    fn framed_listener_drop_preserves_primary_unwind_after_waker_drop_panic()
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
        let frames = memory.frames(region, 1, Layout::new::<FramedWaiter>())?;
        let notification = FramedNotification::new();
        let listener = notification.listen(FramedRegistration::reserve(&frames)?);
        let drops = Arc::new(AtomicUsize::new(0));
        let waker = Waker::from(Arc::new(PanickingWakerDrop(Arc::clone(&drops))));
        assert!(
            listener
                .poll(&TaskContext::from_waker(&waker))
                .is_pending()
        );
        drop(waker);
        assert_eq!(drops.load(Ordering::SeqCst), 0);
        let primary = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || -> () {
            let _listener = listener;
            std::panic::resume_unwind(Box::new("primary listener unwind"));
        }));
        assert!(matches!(primary, Err(payload)
            if payload.downcast_ref::<&str>() == Some(&"primary listener unwind")));
        assert_eq!(drops.load(Ordering::SeqCst), 1);
        assert_eq!(frames.active(), 0);
        Ok(())
    }
}
