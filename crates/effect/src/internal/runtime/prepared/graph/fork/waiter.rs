//! Bounded physical observer registrations. The task gate serializes links;
//! pre-held self anchors retain queued nodes, never a late clone/Event/Box.
//! This is notification metadata, not a scheduler or computation interpreter.
use super::{
    Context, Defect, FramePool, MemoryError, Phase, PreparedRunContext, ProviderWorkingSet, Task,
    Waker,
};
use crate::memory::{RetainedFrameValue, SharedRuntimeFrame};
use std::alloc::Layout;
use std::cell::UnsafeCell;
use std::ptr::NonNull;
/// Selected lifecycle mode for this runtime owner.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    /// No operation is currently linked or active.
    Idle,
    /// Registration is currently linked in the owning list.
    Linked,
    /// Registration is queued for later processing.
    Queued,
}
/// Intrusive link metadata kept under the owning gate.
struct Links {
    /// Continuation or linked record reached after this state.
    next: Option<NonNull<Node>>,
    /// Selected lifecycle or access mode.
    mode: Mode,
    /// Whether this record is still live.
    live: bool,
    /// Task notification to deliver when the state changes.
    waker: Option<Waker>,
    /// Backing owner retained to keep the associated view valid.
    anchor: Option<SharedRuntimeFrame>,
}
// SAFETY: the owned waker and frame anchor are Send. The next pointer is
// non-owning; its target is retained by an anchor, and access is serialized by
// the owning Task mutex.
unsafe impl Send for Links {}
/// Intrusive record retained until unlinking and retirement complete.
struct Node {
    /// Intrusive links and state kept under the owning gate.
    links: UnsafeCell<Links>,
}
// SAFETY: only the owning Task mutex permits link/waker access. Linked/queued
// nodes own pre-admitted anchors; observers never mutate through shared payloads.
unsafe impl Sync for Node {}
/// Intrusive list of currently registered task observers.
pub(super) struct Waiters {
    /// First entry in the current linked chain.
    head: Option<NonNull<Node>>,
}
// SAFETY: mutex-protected list; all members retain their own stable frame.
unsafe impl Send for Waiters {}
impl Waiters {
    /// Initialize an empty instance of the corresponding control state.
    pub(super) const fn new() -> Self {
        Self { head: None }
    }
}
/// Registration retaining an observer until notification or removal.
pub(super) struct Waiter {
    /// Record owner held to keep the referenced state alive.
    _record: SharedRuntimeFrame,
    /// Available backing used when the active storage is taken for processing.
    spare: Option<SharedRuntimeFrame>,
    /// Record referenced by this owner.
    node: NonNull<Node>,
}
// SAFETY: access is serialized by the retained task gate, including unlink.
unsafe impl Send for Waiter {}
impl Waiter {
    /// Compute the layout required by the retained concrete state.
    pub(super) const fn layout<V: Send + 'static, E: Send + 'static>() -> Layout {
        Layout::new::<RetainedFrameValue<Node, PreparedRunContext<V, E>>>()
    }
    /// Prepare the backing needed by this operation before it starts.
    pub(super) fn prepare<V: Send + 'static, E: Send + 'static>(
        frames: &FramePool<'static>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<Self, MemoryError> {
        let record = frames
            .reserve::<RetainedFrameValue<Node, PreparedRunContext<V, E>>>()?
            .share_parts(
                Node {
                    links: UnsafeCell::new(Links {
                        next: None,
                        mode: Mode::Idle,
                        live: true,
                        waker: None,
                        anchor: None,
                    }),
                },
                context.try_clone()?,
            );
        let spare = Some(record.try_clone()?);
        // SAFETY: exact retained Node/actual-context frame installed above.
        let node = unsafe {
            RetainedFrameValue::<Node, PreparedRunContext<V, E>>::value_pointer(
                record.pointer().cast(),
            )
        };
        Ok(Self {
            _record: record,
            spare,
            node,
        })
    }
    /// Register an observer for the selected event.
    pub(super) fn listen<A: Send, E: Send, D: ProviderWorkingSet>(
        &mut self,
        task: &Task<A, E, D>,
        cx: &Context<'_>,
    ) -> Result<bool, Defect> {
        let waiter = cx.waker().clone();
        let (ready, old) = task.update(|state| {
            if matches!(state.phase, Phase::Running | Phase::Consumed) {
                return (true, Some(waiter));
            }
            // SAFETY: owning task gate; the observer retains this node.
            let links = unsafe { &mut *self.node.as_ref().links.get() };
            if links.mode == Mode::Idle {
                if links.anchor.is_none() {
                    links.anchor = self.spare.take();
                }
                links.next = state.waiters.head;
                state.waiters.head = Some(self.node);
                links.mode = Mode::Linked;
            }
            (false, links.waker.replace(waiter))
        })?;
        crate::defect::drop_observer_waker(old);
        Ok(ready)
    }
    /// Detach the entry from the owning list.
    pub(super) fn unlink<A: Send, E: Send, D: ProviderWorkingSet>(&mut self, task: &Task<A, E, D>) {
        let removed = task.update(|state| {
            // SAFETY: gate serializes list and queued ownership transitions.
            let pointer = unsafe { self.node.as_ref().links.get() };
            unsafe {
                (*pointer).live = false;
            }
            let mode = unsafe { (*pointer).mode };
            if mode == Mode::Queued {
                return (None, None);
            }
            if mode == Mode::Linked {
                let mut current = state.waiters.head;
                let mut previous: Option<NonNull<Node>> = None;
                while let Some(node) = current {
                    let next = unsafe { (*node.as_ref().links.get()).next };
                    if node == self.node {
                        if let Some(previous) = previous {
                            unsafe {
                                (*previous.as_ref().links.get()).next = next;
                            }
                        } else {
                            state.waiters.head = next;
                        }
                        break;
                    }
                    previous = current;
                    current = next;
                }
            }
            // No aggregate mutable borrow spans list traversal (which may read
            // this same node through its registered raw link).
            let links = unsafe { &mut *pointer };
            links.mode = Mode::Idle;
            links.next = None;
            (links.waker.take(), links.anchor.take())
        });
        if let Ok((waker, anchor)) = removed {
            crate::defect::drop_observer_waker(waker);
            drop(anchor);
        }
    }
}
/// Taken waiter notifications ready to wake outside the task gate.
pub(super) struct Notifications<'a, A: Send + 'static, E: Send + 'static, D: ProviderWorkingSet> {
    /// Retained task record for submission, observation, or completion.
    task: &'a Task<A, E, D>,
    /// Continuation or linked record reached after this state.
    next: Option<NonNull<Node>>,
    /// Cleanup authority retained through completion or abandonment.
    cleanup: Option<Waker>,
}
impl<'a, A: Send, E: Send, D: ProviderWorkingSet> Notifications<'a, A, E, D> {
    /// Transfer the stored value out of its owner.
    pub(super) fn take(task: &'a Task<A, E, D>) -> Result<Self, Defect> {
        let (head, cleanup) = task.update(|state| {
            let head = state.waiters.head.take();
            let mut current = head;
            while let Some(node) = current {
                // SAFETY: every linked node has an anchor; owning task gate.
                let links = unsafe { &mut *node.as_ref().links.get() };
                links.mode = Mode::Queued;
                current = links.next;
            }
            (head, state.cleanup_waiter.take())
        })?;
        Ok(Self {
            task,
            next: head,
            cleanup,
        })
    }
    /// Execute the work retained by this state.
    pub(super) fn run(&mut self) {
        let propagate = !std::thread::panicking();
        let mut first = None;
        while let Some(node) = self.next {
            let taken = self.task.update(|_| {
                // SAFETY: queued anchor retains this node even after observer
                // Drop. Advance before ANY native waker operation can unwind.
                let links = unsafe { &mut *node.as_ref().links.get() };
                self.next = links.next;
                links.next = None;
                links.mode = Mode::Idle;
                (
                    links.waker.take(),
                    if links.live {
                        None
                    } else {
                        links.anchor.take()
                    },
                )
            });
            if let Ok((wake, anchor)) = taken {
                // Live observers retain their pre-held anchor for a future
                // wait. Detached anchors stay local through the consuming wake,
                // then retire without an active callback unwind.
                if let Some(wake) = wake {
                    attempt(&mut first, propagate, move || wake.wake());
                }
                attempt(&mut first, propagate, || drop(anchor));
            } else {
                self.next = None;
            }
        }
        if let Some(wake) = self.cleanup.take() {
            attempt(&mut first, propagate, move || wake.wake());
        }
        // All notification/anchor ownership has retired before propagating the
        // original failure, so this guard's Drop has no callbacks left to run.
        if let Some(payload) = first {
            std::panic::resume_unwind(payload);
        }
    }
}
/// Check registration and readiness under the task's state gate.
fn attempt(
    first: &mut Option<Box<dyn std::any::Any + Send>>,
    propagate: bool,
    action: impl FnOnce(),
) {
    if let Err(payload) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(action)) {
        if propagate && first.is_none() {
            *first = Some(payload);
        } else {
            crate::defect::retire_panic_payload(payload);
        }
    }
}

impl<A: Send, E: Send, D: ProviderWorkingSet> Drop for Notifications<'_, A, E, D> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        self.run();
    }
}
