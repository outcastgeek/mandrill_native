//! Intrusive, dependency-ordered prepared destruction. A node's payload,
//! descendants, footer, footer descendants and physical owner retire in order.
//! All traversal storage is in prepared nodes; no user Drop runs under QUEUES.
use super::QUEUES;
use std::cell::Cell;
use std::ptr::NonNull;
use std::thread::ThreadId;

thread_local! {
    /// Lock-free thread-local prepared destruction root; falls back to global `QUEUES` during TLS teardown.
    static LOCAL_PREPARED: Cell<Option<NonNull<DestructionNode>>> = const { Cell::new(None) };
}

/// Lifecycle phase governing valid transitions for this owner.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    /// Primary payload phase or owner.
    Payload,
    /// Retire or retain the footer after the primary payload phase.
    Footer,
    /// Release the retained value or execute its registered cleanup.
    Release,
}
/// Prepared destruction record retaining payload retirement links and release state.
pub struct DestructionNode {
    /// Continuation or linked record reached after this state.
    next: Option<NonNull<Self>>,
    /// Next registered root in the prepared drain list.
    root_next: Option<NonNull<Self>>,
    /// Children retained by this owner.
    children: Option<NonNull<Self>>,
    /// Last currently linked child.
    last_child: Option<NonNull<Self>>,
    /// Parent identity or owner linked to this operation.
    parent: Option<NonNull<Self>>,
    /// Currently active batch or lane.
    active: Option<NonNull<Self>>,
    /// Whether this record is currently being released.
    releasing: bool,
    /// Children queued while a release callback is executing.
    released_children: Option<NonNull<Self>>,
    /// Tail of the children queued during release.
    last_released_child: Option<NonNull<Self>>,
    /// Current phase of the ownership transition.
    phase: Phase,
    /// Thread identity that owns this ordinary drain registration.
    thread: Option<ThreadId>,
    /// Execution context retained across this operation.
    context: *mut (),
    /// Typed callback used to destroy the initialized payload.
    destroy: unsafe fn(NonNull<Self>),
    /// Typed callback that retires the payload footer.
    footer: unsafe fn(NonNull<Self>),
    /// Release callback or reserved release state for the acquired value.
    release: unsafe fn(NonNull<Self>),
}
// SAFETY: an owned, unlinked node carries only opaque pointer metadata and
// callbacks. No safe operation dereferences those pointers. enqueue_prepared
// requires stable, retained storage through release, so queued nodes cannot be
// moved and callbacks execute only under that unsafe contract.
unsafe impl Send for DestructionNode {}
impl DestructionNode {
    /// Initialize an empty instance of the corresponding control state.
    pub(crate) const fn new(
        destroy: unsafe fn(NonNull<Self>),
        footer: unsafe fn(NonNull<Self>),
        release: unsafe fn(NonNull<Self>),
    ) -> Self {
        Self {
            next: None,
            root_next: None,
            children: None,
            last_child: None,
            parent: None,
            active: None,
            releasing: false,
            released_children: None,
            last_released_child: None,
            phase: Phase::Payload,
            thread: None,
            context: std::ptr::null_mut(),
            destroy,
            footer,
            release,
        }
    }
    /// Store the callback context on the node before it is enqueued.
    pub(crate) const fn set_context(&mut self, context: *mut ()) {
        self.context = context;
    }
    /// Return a live destruction node's callback context.
    ///
    /// # Safety
    /// The node must remain initialized and retained while accessing its context.
    pub(crate) unsafe fn context(node: NonNull<Self>) -> *mut () {
        // SAFETY: caller retains the initialized node; immutable callback context.
        unsafe { (*node.as_ptr()).context }
    }
}
/// Link the exclusively held, unlinked node into its prepared drain list.
///
/// # Safety
/// The caller must hold the queue gate and own an unlinked, live node.
unsafe fn append(
    head: *mut Option<NonNull<DestructionNode>>,
    tail: *mut Option<NonNull<DestructionNode>>,
    node: NonNull<DestructionNode>,
) {
    // SAFETY: caller holds QUEUES, owns the unlinked node and disjoint queue
    // fields. FIFO siblings preserve enqueue/field order; depth-first traversal
    // completes each sibling's whole descendant tree before the next sibling.
    unsafe {
        (*node.as_ptr()).next = None;
        if let Some(last) = *tail {
            (*last.as_ptr()).next = Some(node);
        } else {
            *head = Some(node);
        }
        *tail = Some(node);
    }
}
/// A releasing descendant may free its own node. Collect its reentrant children
/// on the still-live root, then put them BEFORE the parent's remaining siblings.
struct ReleaseChildren {
    /// Root record that owns this invocation and its runtime state.
    root: NonNull<DestructionNode>,
    /// Parent identity or owner linked to this operation.
    parent: NonNull<DestructionNode>,
    /// Whether this root is registered on the global `QUEUES` fallback instead of TLS.
    global: bool,
}
impl Drop for ReleaseChildren {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        let _lock = self.global.then(|| QUEUES.lock());
        // SAFETY: root and parent remain retained through this release callback,
        // including unwind. When `!self.global`, this root is exclusively owned by
        // the current thread; when `self.global`, `_lock` serializes access.
        unsafe {
            let root = self.root.as_ptr();
            let parent = self.parent.as_ptr();
            if let Some(head) = (*root).released_children.take() {
                if let Some(tail) = (*root).last_released_child.take() {
                    (*tail.as_ptr()).next = (*parent).children;
                    if (*parent).children.is_none() {
                        (*parent).last_child = Some(tail);
                    }
                }
                (*parent).children = Some(head);
            }
            (*root).releasing = false;
        }
    }
}
/// Drives retirement of the queued payloads for the current owner.
struct Drain {
    /// Root record that owns this invocation and its runtime state.
    root: NonNull<DestructionNode>,
    /// Whether this entry is still registered with its owner.
    registered: bool,
    /// Whether this root is registered on the global `QUEUES` fallback instead of TLS.
    global: bool,
}
/// Next destruction phase selected by the prepared drain.
enum Action {
    /// Invoke the current node's payload destructor.
    Payload(#[doc = "Retained node selected for payload destruction."] NonNull<DestructionNode>),
    /// Invoke the footer once the payload and its children have retired.
    Footer(#[doc = "Retained node selected for footer destruction."] NonNull<DestructionNode>),
    /// Release the current node's backing and continue at its parent.
    Release(
        /// Node whose backing can now be released.
        NonNull<DestructionNode>,
        /// Parent retained for the next traversal step.
        NonNull<DestructionNode>,
    ),
    /// Complete this drain or execution phase.
    Finish,
}
impl Drain {
    /// Advance to the next retained item or transition.
    fn next(&self) -> Action {
        let _lock = self.global.then(|| QUEUES.lock());
        // SAFETY: registered root retains every active ancestor. When `!self.global`,
        // this thread exclusively owns the TLS root; phase advances BEFORE invoking user Drop.
        unsafe {
            let root = self.root.as_ptr();
            loop {
                let node = (*root).active.unwrap_or(self.root);
                let pointer = node.as_ptr();
                if (*pointer).phase == Phase::Payload {
                    (*pointer).phase = Phase::Footer;
                    return Action::Payload(node);
                }
                if let Some(child) = (*pointer).children {
                    (*pointer).children = (*child.as_ptr()).next;
                    if (*pointer).children.is_none() {
                        (*pointer).last_child = None;
                    }
                    (*child.as_ptr()).next = None;
                    (*child.as_ptr()).parent = Some(node);
                    (*root).active = Some(child);
                    continue;
                }
                if (*pointer).phase == Phase::Footer {
                    (*pointer).phase = Phase::Release;
                    return Action::Footer(node);
                }
                if let Some(parent) = (*pointer).parent {
                    (*root).active = Some(parent);
                    (*root).releasing = true;
                    return Action::Release(node, parent);
                }
                return Action::Finish;
            }
        }
    }
    /// Process the queued work and retire entries as they complete.
    fn drain(&mut self) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        loop {
            match self.next() {
                Action::Payload(node) => {
                    // SAFETY: active node is uniquely queued and retained.
                    failures.capture(|| unsafe { ((*node.as_ptr()).destroy)(node) });
                }
                Action::Footer(node) => {
                    // SAFETY: payload and its complete descendant tree are retired;
                    // footer callback has its own once-only initialized state.
                    failures.capture(|| unsafe { ((*node.as_ptr()).footer)(node) });
                }
                Action::Release(node, parent) => {
                    let children = ReleaseChildren {
                        root: self.root,
                        parent,
                        global: self.global,
                    };
                    // SAFETY: callbacks are copied before releasing possibly all
                    // backing; no later access to node occurs, including on unwind.
                    failures.capture(|| unsafe { ((*node.as_ptr()).release)(node) });
                    // Restore reentrant descendants before selecting another action.
                    drop(children);
                }
                Action::Finish => {
                    failures.capture(|| self.finish());
                    failures.finish();
                    return;
                }
            }
        }
    }
    /// Complete this phase and transfer its outcome or backing.
    fn finish(&mut self) {
        if self.global {
            let mut queues = QUEUES.lock();
            let mut current = queues.prepared;
            let mut previous: Option<NonNull<DestructionNode>> = None;
            // SAFETY: registered root is live until unlink; links under QUEUES.
            unsafe {
                while let Some(node) = current {
                    if node == self.root {
                        let next = (*node.as_ptr()).root_next;
                        if let Some(previous) = previous {
                            (*previous.as_ptr()).root_next = next;
                        } else {
                            queues.prepared = next;
                        }
                        break;
                    }
                    previous = current;
                    current = (*node.as_ptr()).root_next;
                }
            }
        } else {
            let _ = LOCAL_PREPARED.try_with(|slot| {
                if slot.get() == Some(self.root) {
                    slot.set(None);
                }
            });
        }
        self.registered = false;
        // SAFETY: whole root tree is finished. Unlink before releasing backing,
        // as before; reentrant final-pool drops start a fresh registered drain.
        unsafe { ((*self.root.as_ptr()).release)(self.root) };
    }
}
impl Drop for Drain {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        if self.registered {
            // Structural fallback only: ordinary callback failures are captured
            // until finish unlinks this root and clears registered. If entered
            // during an unrelated unwind, cleanup preserves that primary failure.
            self.drain();
        }
    }
}
/// Caller has installed its actual static owner in stable queued storage. Both
/// payload and footer callbacks clear their live flags before invoking Drop.
///
/// # Safety
/// The caller must exclusively own an initialized, unlinked node and retain its
/// storage at a fixed address until its release callback relinquishes the owner.
/// The node must not be moved or accessed outside the queue/drain protocol while
/// queued. Its callbacks and context must remain valid on the enqueue/drain thread,
/// including any deferred descendant retirement. Only the release callback may
/// relinquish the retained owner, after payload and footer retirement completes.
pub unsafe fn enqueue_prepared(node: NonNull<DestructionNode>) {
    // SAFETY: caller exclusively owns unlinked `node`.
    unsafe {
        (*node.as_ptr()).phase = Phase::Payload;
        (*node.as_ptr()).parent = None;
        (*node.as_ptr()).children = None;
        (*node.as_ptr()).last_child = None;
    }
    if let Ok(enqueued) = LOCAL_PREPARED.try_with(|slot| {
        // SAFETY: `LOCAL_PREPARED` is exclusively accessed by the current thread;
        // any installed root retains its node and active descendants until `finish()`.
        unsafe {
            slot.get().map_or_else(
                || {
                    (*node.as_ptr()).thread = None;
                    (*node.as_ptr()).active = Some(node);
                    (*node.as_ptr()).releasing = false;
                    (*node.as_ptr()).released_children = None;
                    (*node.as_ptr()).last_released_child = None;
                    (*node.as_ptr()).root_next = None;
                    slot.set(Some(node));
                    false
                },
                |root| {
                    let pointer = root.as_ptr();
                    if (*pointer).releasing {
                        append(
                            std::ptr::addr_of_mut!((*pointer).released_children),
                            std::ptr::addr_of_mut!((*pointer).last_released_child),
                            node,
                        );
                    } else {
                        let active = (*pointer).active.unwrap_or(root).as_ptr();
                        append(
                            std::ptr::addr_of_mut!((*active).children),
                            std::ptr::addr_of_mut!((*active).last_child),
                            node,
                        );
                    }
                    true
                },
            )
        }
    }) {
        if enqueued {
            return;
        }
        let mut drain = Drain {
            root: node,
            registered: true,
            global: false,
        };
        drain.drain();
        return;
    }
    let thread = std::thread::current().id();
    {
        let mut queues = QUEUES.lock();
        let mut current = queues.prepared;
        // SAFETY: caller owns unlinked node; all queue writes under QUEUES.
        unsafe {
            while let Some(root) = current {
                let pointer = root.as_ptr();
                if (*pointer).thread == Some(thread) {
                    if (*pointer).releasing {
                        append(
                            std::ptr::addr_of_mut!((*pointer).released_children),
                            std::ptr::addr_of_mut!((*pointer).last_released_child),
                            node,
                        );
                    } else {
                        let active = (*pointer).active.unwrap_or(root).as_ptr();
                        append(
                            std::ptr::addr_of_mut!((*active).children),
                            std::ptr::addr_of_mut!((*active).last_child),
                            node,
                        );
                    }
                    return;
                }
                current = (*pointer).root_next;
            }
            (*node.as_ptr()).thread = Some(thread);
            (*node.as_ptr()).active = Some(node);
            (*node.as_ptr()).releasing = false;
            (*node.as_ptr()).released_children = None;
            (*node.as_ptr()).last_released_child = None;
            (*node.as_ptr()).root_next = queues.prepared;
        }
        queues.prepared = Some(node);
    }
    let mut drain = Drain {
        root: node,
        registered: true,
        global: true,
    };
    drain.drain();
}

/// Retirement-order checks for panicking prepared payloads and footers.
#[cfg(test)]
mod cleanup_tests {
    use crate::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId, RetainedFrameValue};
    use std::alloc::Layout;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};

    /// Test payload that records drop order before panicking.
    struct PanickingPart {
        /// Registered order used to process these records.
        order: Arc<AtomicUsize>,
        /// Decimal digit appended by the drop-order test fixture.
        digit: usize,
        /// Failure or diagnostic message retained by this state.
        message: &'static str,
    }
    impl Drop for PanickingPart {
        /// Retire any resources or registrations still held by this owner.
        fn drop(&mut self) {
            let prior = self.order.load(Ordering::SeqCst);
            self.order.store(prior * 10 + self.digit, Ordering::SeqCst);
            std::panic::resume_unwind(Box::new(self.message));
        }
    }

    /// Verify that panic during payload or footer destruction preserves retirement order and returns the backing.
    #[test]
    fn prepared_frame_payload_and_footer_panics_retire_in_order_and_return_backing()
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
        let frames = memory.frames(
            region,
            1,
            Layout::new::<RetainedFrameValue<PanickingPart, PanickingPart>>(),
        )?;
        let order = Arc::new(AtomicUsize::new(0));
        let frame = frames
            .reserve::<RetainedFrameValue<PanickingPart, PanickingPart>>()?
            .retain_parts(
                PanickingPart {
                    order: Arc::clone(&order),
                    digit: 1,
                    message: "payload panic",
                },
                PanickingPart {
                    order: Arc::clone(&order),
                    digit: 2,
                    message: "footer panic",
                },
            );
        let failure = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(frame)));
        assert!(matches!(failure, Err(payload)
            if payload.downcast_ref::<&str>() == Some(&"payload panic")));
        assert_eq!(order.load(Ordering::SeqCst), 12);
        assert_eq!(frames.active(), 0);
        let reused = frames.reserve::<RetainedFrameValue<PanickingPart, PanickingPart>>()?;
        drop(reused);
        assert_eq!(frames.active(), 0);
        assert_eq!(order.load(Ordering::SeqCst), 12);
        Ok(())
    }
}
