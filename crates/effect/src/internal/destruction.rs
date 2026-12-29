//! Recipe and continuation links are destroyed iteratively, including abandoned runs.
use std::cell::{RefCell, UnsafeCell};
use std::collections::HashMap;
use std::marker::PhantomData;
use std::ops::{Deref, DerefMut};
use std::ptr::NonNull;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::ThreadId;

/// Intrusive retirement for payloads in admitted frames.
///
mod prepared;
pub use prepared::{DestructionNode, enqueue_prepared};

#[derive(Default)]
/// Typed queue used by internal destruction.
struct Queue {
    /// Whether cleanup or retirement is in progress.
    draining: bool,
    /// Future retained until the active step can make progress.
    pending: Vec<Box<dyn Send>>,
}

// Per-thread queues live outside TLS, so deep graphs remain safe during TLS teardown.
// The mutex only protects queue bookkeeping, never user destruction or execution.
/// Global drain registry and its prepared root chain.
struct Queues {
    /// Ordinary pending drains keyed by thread, when initialized.
    system: Option<HashMap<ThreadId, Queue>>,
    /// Concrete prepared state retained for this operation.
    prepared: Option<NonNull<DestructionNode>>,
}
// SAFETY: prepared links are accessed only under QUEUES. Every linked node owns
// a static, Send, pre-reserved storage owner until its release callback runs.
unsafe impl Send for Queues {}
// Only intrusive links and ordinary queue bookkeeping are guarded here. Payload
// destruction always runs after releasing this gate. An inline gate avoids
// platform Mutex heap controls, including on the first prepared retirement.
/// Small metadata lock providing exclusive access to its protected value.
#[doc(hidden)]
pub struct MetadataLock<T> {
    /// Whether this gate is currently held.
    held: AtomicBool,
    /// Owned value or retained view used by this state.
    value: UnsafeCell<T>,
}
// SAFETY: the atomic gate serializes all access; guards cannot outlive the lock.
unsafe impl<T: Send> Sync for MetadataLock<T> {}
impl<T> MetadataLock<T> {
    /// Create a metadata lock owning the supplied value in the unlocked state.
    pub const fn new(value: T) -> Self {
        Self {
            held: AtomicBool::new(false),
            value: UnsafeCell::new(value),
        }
    }
    /// Access short synchronous metadata. Keep callbacks, waits, and payload
    /// destruction outside this gate.
    pub fn with<U>(&self, access: impl FnOnce(&mut T) -> U) -> U {
        access(&mut *self.lock())
    }
    /// Attempt one short metadata access without waiting for another owner.
    pub fn try_with<U>(&self, access: impl FnOnce(&mut T) -> U) -> Option<U> {
        let mut guard = self.try_lock()?;
        Some(access(&mut *guard))
    }
    /// Borrow the protected payload exclusively when the gate itself is borrowed exclusively.
    pub(crate) const fn get_mut(&mut self) -> &mut T {
        self.value.get_mut()
    }
    /// Consume the gate and return its protected payload.
    pub(crate) fn into_inner(self) -> T {
        self.value.into_inner()
    }
    /// Attempt metadata admission once without waiting or allocating.
    pub(crate) fn try_lock(&self) -> Option<MetadataGuard<'_, T>> {
        self.held
            .compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed)
            .ok()?;
        Some(MetadataGuard {
            lock: self,
            exclusive: PhantomData,
        })
    }
    /// Acquire the metadata gate and release it when the guard is dropped.
    pub(crate) fn lock(&self) -> MetadataGuard<'_, T> {
        while self
            .held
            .compare_exchange_weak(false, true, Ordering::Acquire, Ordering::Relaxed)
            .is_err()
        {
            std::hint::spin_loop();
        }
        MetadataGuard {
            lock: self,
            exclusive: PhantomData,
        }
    }
}
/// RAII guard releasing the metadata lock when exclusive access ends.
pub struct MetadataGuard<'a, T> {
    /// Lock owning the corresponding protected state.
    lock: &'a MetadataLock<T>,
    /// Exclusive access or ownership retained for this phase.
    exclusive: PhantomData<&'a mut T>,
}
impl<T> Deref for MetadataGuard<'_, T> {
    /// Value reached through the retained owner.
    type Target = T;
    /// Borrow the value through this retained owner.
    fn deref(&self) -> &T {
        // SAFETY: this live guard uniquely holds the gate.
        unsafe { &*self.lock.value.get() }
    }
}
impl<T> DerefMut for MetadataGuard<'_, T> {
    /// Borrow the exclusively owned value for mutation.
    fn deref_mut(&mut self) -> &mut T {
        // SAFETY: this live guard uniquely holds the gate, and its mutable
        // borrow excludes concurrent access through this guard.
        unsafe { &mut *self.lock.value.get() }
    }
}
impl<T> Drop for MetadataGuard<'_, T> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        self.lock.held.store(false, Ordering::Release);
    }
}
/// Registry of ordinary per-thread drains and prepared root links (TLS-teardown fallback).
static QUEUES: MetadataLock<Queues> = MetadataLock::new(Queues {
    system: None,
    prepared: None,
});

thread_local! {
    /// Lock-free per-thread ordinary destruction queue; falls back to `QUEUES` during TLS teardown.
    static LOCAL_SYSTEM: RefCell<Queue> = const {
        RefCell::new(Queue {
            draining: false,
            pending: Vec::new(),
        })
    };
}

/// Private ownership wrapper. No payload erasure/downcasts occur during interpretation.
///
/// # Type parameters
/// - `T`: Value or item type. Bound or type: `Send + 'static`.
pub struct FlatDrop<T: Send + 'static> {
    /// Owned value or retained view used by this state.
    value: Option<T>,
}

impl<T: Clone + Send + 'static> Clone for FlatDrop<T> {
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        Self {
            value: self.value.clone(),
        }
    }
}

impl<T: Send + 'static> FlatDrop<T> {
    /// # Type parameters
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `value` (`T`): Value read, transformed, encoded, or stored by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) const fn new(value: T) -> Self {
        Self { value: Some(value) }
    }
    /// # Type parameters
    /// - `T`: Value or item type.
    ///
    /// # Returns
    /// Type: `Option<&T>`.
    /// Returns the value when present, or `None`.
    pub(crate) const fn as_ref(&self) -> Option<&T> {
        self.value.as_ref()
    }
    /// # Type parameters
    /// - `T`: Value or item type.
    ///
    /// # Returns
    /// Type: `Option<T>`.
    /// Returns the value when present, or `None`.
    pub(crate) fn take(mut self) -> Option<T> {
        self.value.take()
    }
}

/// Typed drain guard used by internal destruction on the TLS fast path.
struct LocalDrainGuard;

impl Drop for LocalDrainGuard {
    /// Reset TLS drain state and release any remaining pending entries cleanly outside borrow.
    fn drop(&mut self) {
        let pending = LOCAL_SYSTEM
            .try_with(|cell| {
                let mut queue = cell.borrow_mut();
                queue.draining = false;
                std::mem::take(&mut queue.pending)
            })
            .unwrap_or_default();
        let mut failures = crate::defect::CleanupUnwinds::new();
        let mut pending = pending;
        while let Some(value) = pending.pop() {
            failures.capture(move || drop(value));
        }
        failures.finish();
    }
}

/// Typed drain guard used by internal destruction on the global fallback path.
struct DrainGuard(#[doc = "Thread owning the drain registration."] ThreadId);

impl Drop for DrainGuard {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        let pending = {
            let mut queues = QUEUES.lock();
            queues
                .system
                .as_mut()
                .and_then(|queues| queues.remove(&self.0))
        };
        // Structural unwinds must not hand a populated Vec to slice drop glue:
        // a second user destructor panic would otherwise abort this drain.
        let mut failures = crate::defect::CleanupUnwinds::new();
        if let Some(mut queue) = pending {
            while let Some(value) = queue.pending.pop() {
                failures.capture(move || drop(value));
            }
        }
        failures.finish();
    }
}

impl<T: Send + 'static> Drop for FlatDrop<T> {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        let Some(value) = self.value.take() else {
            return;
        };
        let mut slot = Some(value);
        if let Ok(enqueued) = LOCAL_SYSTEM.try_with(|cell| {
            let mut queue = cell.borrow_mut();
            if queue.draining {
                if let Some(value) = slot.take() {
                    queue.pending.push(Box::new(value));
                }
                true
            } else {
                queue.draining = true;
                false
            }
        }) {
            if enqueued {
                return;
            }
            let guard = LocalDrainGuard;
            let mut failures = crate::defect::CleanupUnwinds::new();
            if let Some(value) = slot.take() {
                failures.capture(move || drop(value));
            }
            loop {
                let next = LOCAL_SYSTEM
                    .try_with(|cell| cell.borrow_mut().pending.pop())
                    .ok()
                    .flatten();
                match next {
                    Some(value) => failures.capture(move || drop(value)),
                    None => break,
                }
            }
            failures.capture(move || drop(guard));
            failures.finish();
            return;
        }
        let Some(value) = slot.take() else {
            return;
        };
        let id = std::thread::current().id();
        {
            let mut queues = QUEUES.lock();
            let queue = queues
                .system
                .get_or_insert_with(HashMap::new)
                .entry(id)
                .or_default();
            if queue.draining {
                queue.pending.push(Box::new(value));
                return;
            }
            queue.draining = true;
        }
        let guard = DrainGuard(id);
        let mut failures = crate::defect::CleanupUnwinds::new();
        // The root value is already owned by this stack frame. Only nested
        // retirements need to outlive the call that discovered them.
        failures.capture(move || drop(value));
        loop {
            let next = {
                let mut queues = QUEUES.lock();
                queues
                    .system
                    .as_mut()
                    .and_then(|queues| queues.get_mut(&id))
                    .and_then(|queue| queue.pending.pop())
            };
            match next {
                Some(value) => failures.capture(move || drop(value)),
                None => break,
            }
        }
        // Detach this thread's now-empty registry entry before propagating the
        // original panic. The guard also retains its structural-unwind fallback.
        failures.capture(move || drop(guard));
        failures.finish();
    }
}

/// Ordinary drain ordering and unwind-preservation checks.
#[cfg(test)]
mod ordinary_retirement_tests {
    use super::*;
    use std::sync::{Arc, atomic::AtomicUsize};

    /// Retained child state used through scheduling and observation.
    struct Child {
        /// Position within the retained table of records.
        index: usize,
        /// Registered order used to process these records.
        order: Arc<AtomicUsize>,
    }
    impl Drop for Child {
        /// Retire any resources or registrations still held by this owner.
        fn drop(&mut self) {
            let _ = self
                .order
                .try_update(Ordering::Relaxed, Ordering::Relaxed, |order| {
                    Some(order * 10 + self.index)
                });
            if self.index <= 2 {
                std::panic::resume_unwind(Box::new("child destructor panic"));
            }
        }
    }
    /// Per-invocation owner retaining execution state, output, and backing.
    struct Root {
        /// Children retained by this owner.
        children: Vec<FlatDrop<Child>>,
    }
    impl Drop for Root {
        /// Retire any resources or registrations still held by this owner.
        fn drop(&mut self) {
            for child in self.children.drain(..) {
                drop(child);
            }
            std::panic::resume_unwind(Box::new("root destructor panic"));
        }
    }

    /// Verify ordinary drain order and registry cleanup while preserving the root panic.
    #[test]
    fn ordinary_drain_preserves_root_panic_retires_children_lifo_and_detaches_registry() {
        let order = Arc::new(AtomicUsize::new(0));
        let root = FlatDrop::new(Root {
            children: (1..=3)
                .map(|index| {
                    FlatDrop::new(Child {
                        index,
                        order: Arc::clone(&order),
                    })
                })
                .collect(),
        });
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(root)));
        assert_eq!(
            result
                .err()
                .and_then(|payload| payload.downcast::<&str>().ok())
                .as_deref(),
            Some(&"root destructor panic")
        );
        assert_eq!(order.load(Ordering::Relaxed), 321);
        let id = std::thread::current().id();
        assert!(QUEUES.with(|queues| {
            queues
                .system
                .as_ref()
                .is_none_or(|system| !system.contains_key(&id))
        }));

        drop(FlatDrop::new(Child {
            index: 4,
            order: Arc::clone(&order),
        }));
        assert_eq!(order.load(Ordering::Relaxed), 3214);
        assert!(QUEUES.with(|queues| {
            queues
                .system
                .as_ref()
                .is_none_or(|system| !system.contains_key(&id))
        }));
    }
}
