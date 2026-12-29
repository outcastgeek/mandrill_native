//! Physically prepared FIFO queue storage and operation ownership.
//!
//! Logical unbounded capacity does not remove the caller-selected physical
//! admission limits. Items retain their actual payload cells through every
//! escaped owner; backing owned inside `T` remains the caller's responsibility.
//! Offer factories run on first poll only after admission and a cancellation
//! check. Scratch capacities are derived directly from configured producer,
//! taker, and buffer bounds without widening zero capacities.
//!
//! Cleanup buffers and panic diagnostics are supplied and reserved explicitly.
//! Shutdown admits separate cleanup carriers for Drain and a later Discard;
//! Drain leaves committed buffered items available to future takes.
use crate::internal::runtime::prepared_graph::{
    PreparedCancellationControl, PreparedCancellationProbe,
};
use crate::internal::waiting::{Position, PreparedWaiting};
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionAllocator, RegionId, SharedSlot,
    SlotLease, SlotPool, prepared_notification,
};
use crate::{
    Exit, PreparedCancellation, PreparedCancellationSignalWait, PreparedCleanupConfig,
    PreparedPanicPool, PreparedPanicReservation, QueueCapacity, QueueError,
};
use std::mem::{ManuallyDrop, MaybeUninit};
use std::ops::Deref;
use std::sync::Mutex;

/// Caller-selected physical payload and simultaneous operation capacities.
#[derive(Clone, Copy, Debug)]
pub struct PreparedQueueCapacity {
    /// Physical inline payload cells, including escaped items.
    pub payloads: usize,
    /// Simultaneous admitted offer operations.
    pub producers: usize,
    /// Simultaneous admitted take operations.
    pub takers: usize,
}
/// An owned payload retaining its actual prepared cell until destruction.
pub struct PreparedQueueItem<T: Send + 'static> {
    /// Unique payload slot released after its initialized item retires.
    cell: ManuallyDrop<SlotLease<'static, MaybeUninit<T>>>,
}
impl<T: Send + 'static> PreparedQueueItem<T> {
    /// Initializes a reserved cell and transfers it to the item.
    fn new(mut cell: SlotLease<'static, MaybeUninit<T>>, value: T) -> Self {
        cell.write(value);
        Self {
            cell: ManuallyDrop::new(cell),
        }
    }

    /// Move out the uniquely owned value and return its now-empty prepared cell.
    #[must_use]
    pub fn into_inner(self) -> T {
        let mut item = ManuallyDrop::new(self);
        // SAFETY: new initialized this unique cell exactly once. Suppressing
        // the item destructor transfers its sole lease and value exactly once.
        let cell = unsafe { ManuallyDrop::take(&mut item.cell) };
        // SAFETY: the value remains initialized until this unique read.
        let value = unsafe { cell.assume_init_read() };
        drop(cell);
        value
    }
}
impl<T: Send + 'static> Deref for PreparedQueueItem<T> {
    /// Initialized payload retained by the queue item.
    type Target = T;
    /// Borrows the payload for the life of its unique owner.
    fn deref(&self) -> &T {
        // SAFETY: only new constructs an item, after initializing its unique
        // lease; consuming reads require ownership and cannot overlap this borrow.
        unsafe { self.cell.assume_init_ref() }
    }
}
impl<T: Send + 'static> Drop for PreparedQueueItem<T> {
    /// Destroys the payload before returning the physical cell, even on unwind.
    fn drop(&mut self) {
        // SAFETY: this destructor takes the item's one initialized lease once;
        // its ManuallyDrop field will not run another lease destructor.
        let cell = unsafe { ManuallyDrop::take(&mut self.cell) };
        // SAFETY: new initialized the value and no consuming read has occurred.
        let value = unsafe { cell.assume_init_read() };
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| drop(value));
        failures.capture(|| drop(cell));
        failures.finish();
    }
}
/// Cancellation check retained alongside an admitted waiting entry.
enum Probe {
    /// Consults a prepared execution context.
    Context(/** Probe tied to the selected prepared execution. */ PreparedCancellationProbe),
    /// Consults a standalone prepared cancellation source.
    Standalone(/** Explicit prepared cancellation token. */ PreparedCancellation),
    /// Always treats the operation as active.
    Uncancelled,
}
impl Probe {
    /// Checks the selected source for a cancellation request.
    fn is_requested(&self) -> bool {
        match self {
            Self::Context(probe) => probe.is_requested(),
            Self::Standalone(token) => token.is_requested(),
            Self::Uncancelled => false,
        }
    }
}
/// Cancellation state and wake registration owned by a pending operation.
enum CancellationControl {
    /// Uses the prepared context's cancellation state and observer.
    Context(/** Prepared control retaining its wake registration. */ PreparedCancellationControl),
    /// Skips registration and never requests interruption.
    Uncancelled,
    /// Retains a standalone token and its admitted observer.
    Standalone {
        /// Observer reserved before publication of the waiting entry.
        wait: PreparedCancellationSignalWait,
        /// Source whose persistent request bit is checked.
        token: PreparedCancellation,
    },
}
impl CancellationControl {
    /// Checks for interruption under the selected cancellation policy.
    fn is_requested(&self) -> bool {
        match self {
            Self::Context(control) => control.is_requested(),
            Self::Standalone { token, .. } => token.is_requested(),
            Self::Uncancelled => false,
        }
    }
    /// Registers the poller's waker with the selected notification.
    fn poll(&mut self, cx: &mut std::task::Context<'_>) {
        match self {
            Self::Context(control) => {
                let _ = control.poll_cancelled(cx);
            }
            Self::Standalone { wait, .. } => {
                let _ = std::future::Future::poll(std::pin::Pin::new(wait), cx);
            }
            Self::Uncancelled => {}
        }
    }
}
/// Shared completion cell for one admitted operation.
struct Control<O: Send + 'static> {
    /// Owned outcome transferred at most once to the operation.
    outcome: Mutex<Option<Exit<O, QueueError>>>,
    /// Event signaled after completing the operation.
    changed: prepared_notification::Event,
}
/// Counted slot retaining an operation's completion record.
type ControlSlot<O> = SharedSlot<'static, Control<O>>;
/// Retains a completion record with explicit last-owner cleanup.
struct ControlOwner<O: Send + 'static> {
    /// Counted control slot whose retirement handler drains any leftover outcome.
    slot: std::mem::DropGuard<ControlSlot<O>, fn(ControlSlot<O>)>,
}
/// Destroys an unclaimed outcome before returning its last slot owner.
fn retire_control<O: Send + 'static>(slot: ControlSlot<O>) {
    if let Some(lease) = slot.into_last() {
        let outcome = lease
            .outcome
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| drop(outcome));
        failures.capture(|| drop(lease));
        failures.finish();
    }
}
impl<O: Send + 'static> ControlOwner<O> {
    /// Retains another counted owner of this completion record.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self::new(self.slot.try_clone()?))
    }
    /// Attaches the last-owner retirement handler to a shared control slot.
    fn new(slot: ControlSlot<O>) -> Self {
        Self {
            slot: std::mem::DropGuard::new(slot, retire_control::<O> as fn(ControlSlot<O>)),
        }
    }
    /// Borrows the shared completion record.
    fn control(&self) -> &Control<O> {
        &self.slot
    }
    /// Compares the physical identity and generation of the controls.
    fn same(&self, other: &Self) -> bool {
        self.slot.same_slot(&other.slot)
    }
    /// Takes the published outcome out of the control.
    fn take(&self) -> Option<Exit<O, QueueError>> {
        self.control()
            .outcome
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
    /// Publishes an outcome after removing the unique waiting entry.
    fn set(&self, outcome: Exit<O, QueueError>) {
        let mut current = self
            .control()
            .outcome
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        // A control is checked out empty and its unique PreparedWaiting entry is
        // removed before this single completion; no second writer exists.
        debug_assert!(current.is_none());
        *current = Some(outcome);
    }
}
/// Producer waiting to transfer an initialized item.
struct Offer<T: Send + 'static> {
    /// Payload retained until delivery, buffering, or deferred discard.
    item: PreparedQueueItem<T>,
    /// Control completed when the queue removes the offer.
    control: ControlOwner<()>,
    /// Cancellation check used before accepting the offer.
    probe: Probe,
}
/// Consumer waiting for an initialized item.
struct Taker<T: Send + 'static> {
    /// Control receiving the take result.
    control: ControlOwner<PreparedQueueItem<T>>,
    /// Cancellation check used before matching a producer.
    probe: Probe,
}
/// Fixed-capacity regional FIFO ring buffer backed by optional slots.
struct FixedRing<T> {
    /// Pre-populated optional slots indexed circularly without shifting elements.
    slots: FixedVector<'static, Option<T>>,
    /// Index of the oldest occupied slot when `len > 0`.
    head: usize,
    /// Number of currently occupied items in FIFO order.
    len: usize,
}
impl<T> FixedRing<T> {
    /// Provision fixed regional storage for circular FIFO buffering.
    fn prepare(allocator: RegionAllocator<'static>, capacity: usize) -> Result<Self, MemoryError> {
        let mut slots = FixedVector::prepare(allocator, capacity)?;
        for _ in 0..capacity {
            slots.push_reserved(None);
        }
        Ok(Self {
            slots,
            head: 0,
            len: 0,
        })
    }
    /// Return the number of buffered items.
    const fn len(&self) -> usize {
        self.len
    }
    /// Report whether no items are currently buffered.
    const fn is_empty(&self) -> bool {
        self.len == 0
    }
    /// Append one item after capacity admission has proven a vacant slot exists.
    fn push_reserved(&mut self, value: T) {
        let capacity = self.slots.capacity();
        debug_assert!(self.len < capacity);
        if capacity == 0 || self.len == capacity {
            return;
        }
        let tail = if self.head < capacity - self.len {
            self.head + self.len
        } else {
            self.head - (capacity - self.len)
        };
        if let Some(slot) = self.slots.as_mut_slice().get_mut(tail) {
            *slot = Some(value);
            self.len += 1;
        }
    }
    /// Remove and return the oldest buffered item in FIFO order.
    fn pop_front(&mut self) -> Option<T> {
        if self.len == 0 {
            return None;
        }
        let capacity = self.slots.capacity();
        let value = self.slots.as_mut_slice().get_mut(self.head)?.take();
        self.head += 1;
        if self.head == capacity {
            self.head = 0;
        }
        self.len -= 1;
        value
    }
}
impl<T> Drop for FixedRing<T> {
    /// Retire buffered items in FIFO order while preserving the first unwind.
    fn drop(&mut self) {
        if !std::mem::needs_drop::<T>() {
            self.head = 0;
            self.len = 0;
            self.slots.clear();
            return;
        }
        let mut failures = crate::defect::CleanupUnwinds::new();
        while let Some(value) = self.pop_front() {
            failures.capture(|| drop(value));
        }
        failures.finish();
    }
}
/// Logical queue state protected by the queue gate.
struct State<T: Send + 'static> {
    /// Buffering policy applied within the selected physical limits.
    capacity: QueueCapacity,
    /// Retained items in delivery order.
    buffer: FixedRing<PreparedQueueItem<T>>,
    /// Admitted producer entries in FIFO order.
    offers: PreparedWaiting<Offer<T>>,
    /// Admitted consumer entries in FIFO order.
    takers: PreparedWaiting<Taker<T>>,
    /// Whether shutdown has stopped admission of offers.
    closed: bool,
}
// Each notification carries the removed entry's original probe so its final
// context/node retirement cannot occur under the queue gate.
/// Deferred completion notification retaining the removed entry's cancellation owner.
enum Notify<T: Send + 'static> {
    /// Wake work for a completed offer.
    Offer(
        /** Control whose completion notification is pending. */ ControlOwner<()>,
        /** Probe retired after notification. */ Probe,
    ),
    /// Wake work for a completed take.
    Take(
        /** Control owning the completed take result. */ ControlOwner<PreparedQueueItem<T>>,
        /** Probe retired after notification. */ Probe,
    ),
}
/// Bounded work admitted before queue mutation or cleanup.
struct Scratch<T: Send + 'static> {
    /// Controls and probes awaiting notification and retirement outside the gate.
    notify: FixedVector<'static, Notify<T>>,
    /// Items awaiting destruction outside the gate.
    discard: FixedVector<'static, PreparedQueueItem<T>>,
    /// Backing for independently caught wake and destruction panics.
    panics: FixedVector<'static, PreparedPanicReservation>,
    /// Captured cleanup defects to append to the exit.
    defects: FixedVector<'static, crate::Defect>,
    /// Whether a cleanup phase ran without a reserved diagnostic slot.
    diagnostics_exhausted: bool,
}
/// Owns a scratch lease and drains its contents before returning it.
struct ScratchOwner<T: Send + 'static> {
    /// Unique backing for the deferred-work batch.
    slot: ManuallyDrop<SlotLease<'static, Scratch<T>>>,
}
/// One scratch entry selected for retirement.
enum ScratchDrop<T: Send + 'static> {
    /// Retires notification ownership without delivering another wake.
    Notify(/** Deferred notification and its control and probe owners. */ Notify<T>),
    /// Retires an undelivered payload.
    Item(/** Prepared payload waiting to be discarded. */ PreparedQueueItem<T>),
    /// Returns an unused panic reservation.
    Panic(/** Reserved slot for a panic diagnostic. */ PreparedPanicReservation),
    /// Retires a captured cleanup defect.
    Defect(/** Captured failure from a deferred phase. */ crate::Defect),
}
/// Retires one entry while retaining any resulting unwind.
fn retire_scratch_entry<T: Send + 'static>(
    entry: ScratchDrop<T>,
    failures: &mut crate::defect::CleanupUnwinds,
) {
    match entry {
        ScratchDrop::Notify(Notify::Offer(control, probe)) => {
            failures.capture(|| drop(control));
            failures.capture(|| drop(probe));
        }
        ScratchDrop::Notify(Notify::Take(control, probe)) => {
            failures.capture(|| drop(control));
            failures.capture(|| drop(probe));
        }
        ScratchDrop::Item(value) => failures.capture(|| drop(value)),
        ScratchDrop::Panic(value) => failures.capture(|| drop(value)),
        ScratchDrop::Defect(value) => failures.capture(|| drop(value)),
    }
}
impl<T: Send + 'static> ScratchOwner<T> {
    /// Wraps a scratch slot for ordered retirement.
    const fn new(slot: SlotLease<'static, Scratch<T>>) -> Self {
        Self {
            slot: ManuallyDrop::new(slot),
        }
    }
    /// Borrows the admitted scratch exclusively.
    fn get_mut(&mut self) -> &mut Scratch<T> {
        &mut self.slot
    }
    /// Clears completed-phase work while keeping panic backing reusable.
    fn clear_phase(&mut self, failures: &mut crate::defect::CleanupUnwinds) {
        let slot = &mut *self.slot;
        slot.notify.as_mut_slice().reverse();
        slot.discard.as_mut_slice().reverse();
        slot.defects.as_mut_slice().reverse();
        while let Some(entry) = slot.notify.pop() {
            retire_scratch_entry(ScratchDrop::<T>::Notify(entry), failures);
        }
        while let Some(entry) = slot.discard.pop() {
            retire_scratch_entry(ScratchDrop::<T>::Item(entry), failures);
        }
        while let Some(entry) = slot.defects.pop() {
            retire_scratch_entry(ScratchDrop::<T>::Defect(entry), failures);
        }
        slot.diagnostics_exhausted = false;
    }
}
impl<T: Send + 'static> Drop for ScratchOwner<T> {
    /// Drains all retained work and returns scratch even if cleanup unwinds.
    fn drop(&mut self) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        {
            let slot = &mut *self.slot;
            slot.notify.as_mut_slice().reverse();
            slot.discard.as_mut_slice().reverse();
            slot.defects.as_mut_slice().reverse();
            while let Some(entry) = slot.notify.pop() {
                retire_scratch_entry(ScratchDrop::<T>::Notify(entry), &mut failures);
            }
            while let Some(entry) = slot.discard.pop() {
                retire_scratch_entry(ScratchDrop::<T>::Item(entry), &mut failures);
            }
            while let Some(entry) = slot.panics.pop() {
                retire_scratch_entry(ScratchDrop::<T>::Panic(entry), &mut failures);
            }
            while let Some(entry) = slot.defects.pop() {
                retire_scratch_entry(ScratchDrop::<T>::Defect(entry), &mut failures);
            }
            slot.diagnostics_exhausted = false;
        }
        // SAFETY: this destructor runs once, after draining all phases. The
        // mandatory lease is taken exactly once and its field cannot drop again.
        let slot = unsafe { ManuallyDrop::take(&mut self.slot) };
        failures.capture(|| drop(slot));
        failures.finish();
    }
}
/// Independent admission retained for shutdown and any later discard.
struct Shutdown<T: Send + 'static> {
    /// Scratch lease available to a shutdown phase.
    scratch: ScratchOwner<T>,
    /// Reserved cleanup carrier for the next shutdown phase.
    cleanup: crate::CleanupFailures<QueueError>,
    /// Separate cleanup carrier for a subsequent discard.
    spare: Option<crate::CleanupFailures<QueueError>>,
}
/// Admitted operation scratch and cleanup ownership.
struct Resources<T: Send + 'static> {
    /// Scratch used to retire changes outside the queue gate.
    scratch: ScratchOwner<T>,
    /// Cleanup carrier available to aggregate defects.
    cleanup: Option<crate::CleanupFailures<QueueError>>,
}
// Keeps the independently preadmitted shutdown batch owned across callbacks
// and restores it on unwind, without holding either queue or shutdown gate.
/// Keeps shutdown admission owned across callbacks and restores it on unwind.
struct ShutdownGuard<'a, T: Send + 'static> {
    /// Queue gate consulted before restoring shutdown admission.
    state: &'a Mutex<State<T>>,
    /// Cell receiving reusable shutdown backing.
    owner: &'a Mutex<Option<Shutdown<T>>>,
    /// Active phase backing to retire or restore on drop.
    resources: Option<Resources<T>>,
    /// Separate cleanup carrier for a later shutdown phase.
    spare: Option<crate::CleanupFailures<QueueError>>,
    /// Whether remaining queue state still requires admitted shutdown backing.
    retain: bool,
}
impl<T: Send + 'static> Drop for ShutdownGuard<'_, T> {
    /// Retires phase work and restores reusable backing before resuming an unwind.
    fn drop(&mut self) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        if let Some(mut resources) = self.resources.take() {
            // Hold any phase panic until the reusable batch is restored and
            // both gates are released, including every early-refusal case.
            resources.scratch.clear_phase(&mut failures);
            let Resources { scratch, cleanup } = resources;
            let mut scratch = Some(scratch);
            let mut cleanup = cleanup.or_else(|| self.spare.take());
            let mut replaced = None;
            {
                let state = self
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if self.retain && !(state.closed && state.buffer.is_empty()) {
                    match (scratch.take(), cleanup.take()) {
                        (Some(scratch), Some(cleanup)) => {
                            let batch = Shutdown {
                                scratch,
                                cleanup,
                                spare: self.spare.take(),
                            };
                            replaced = self
                                .owner
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner)
                                .replace(batch);
                        }
                        (retained_scratch, retained_cleanup) => {
                            scratch = retained_scratch;
                            cleanup = retained_cleanup;
                        }
                    }
                }
            }
            failures.capture(|| drop(replaced));
            failures.capture(|| drop(cleanup));
            failures.capture(|| drop(scratch));
        }
        let spare = self.spare.take();
        failures.capture(|| drop(spare));
        failures.finish();
    }
}
/// Drains deferred notifications and payload destruction outside the queue gate.
struct ChangeDrain<'a, T: Send + 'static> {
    /// Backing for deferred work and diagnostics.
    scratch: &'a mut Scratch<T>,
    /// Whether dropping the drain must complete outstanding actions.
    active: bool,
}
impl<T: Send + 'static> ChangeDrain<'_, T> {
    /// Runs a cleanup action and captures its panic in the selected inventory.
    fn capture(&mut self, action: impl FnOnce()) {
        let panic = self.scratch.panics.pop();
        if panic.is_none() {
            self.scratch.diagnostics_exhausted = true;
        }
        match std::panic::catch_unwind(std::panic::AssertUnwindSafe(action)) {
            Ok(()) => {
                if let Some(panic) = panic {
                    self.scratch.panics.push_reserved(panic);
                }
            }
            Err(payload) => {
                if let Some(panic) = panic {
                    self.scratch.defects.push_reserved(panic.capture(payload));
                } else {
                    crate::defect::retire_panic_payload(payload);
                }
            }
        }
    }
    /// Delivers notifications and retires their owners before discarding payloads.
    fn run(&mut self) {
        self.scratch.notify.as_mut_slice().reverse();
        while let Some(notification) = self.scratch.notify.pop() {
            // Controls each provision one listener, so notification unwind
            // cannot wake a second listener. Keep both retirement owners
            // outside that wake closure and capture their drops separately.
            match notification {
                Notify::Offer(control, probe) => {
                    self.capture(|| control.control().changed.notify_all());
                    self.capture(|| drop(probe));
                    self.capture(|| drop(control));
                }
                Notify::Take(control, probe) => {
                    self.capture(|| control.control().changed.notify_all());
                    self.capture(|| drop(probe));
                    self.capture(|| drop(control));
                }
            }
        }
        self.scratch.discard.as_mut_slice().reverse();
        while let Some(item) = self.scratch.discard.pop() {
            self.capture(|| drop(item));
        }
        self.active = false;
    }
}
impl<T: Send + 'static> Drop for ChangeDrain<'_, T> {
    /// Completes pending deferred actions if the drain exits early.
    fn drop(&mut self) {
        if self.active {
            self.run();
        }
    }
}
/// Transfers cleanup defects and reports diagnostic exhaustion.
fn append_change_defects<T: Send + 'static, B>(
    scratch: &mut Scratch<T>,
    accumulator: &mut crate::PreparedCleanupAccumulator<B, QueueError>,
) {
    scratch.defects.as_mut_slice().reverse();
    while let Some(defect) = scratch.defects.pop() {
        accumulator.append_cleanup(Exit::Die(defect));
    }
    if std::mem::take(&mut scratch.diagnostics_exhausted) {
        accumulator.append_cleanup(Exit::Die(MemoryError::UnsupportedRunContract.into()));
    }
}
impl<T: Send + 'static> Resources<T> {
    /// Drains deferred changes and combines cleanup defects with the operation outcome.
    fn finish<B>(&mut self, outcome: Exit<B, QueueError>) -> Exit<B, QueueError> {
        let scratch = self.scratch.get_mut();
        ChangeDrain {
            scratch,
            active: true,
        }
        .run();
        if scratch.defects.is_empty() && !scratch.diagnostics_exhausted {
            return outcome;
        }
        match outcome {
            Exit::Success(value) => {
                if std::mem::needs_drop::<B>() {
                    ChangeDrain {
                        scratch,
                        active: false,
                    }
                    .capture(|| drop(value));
                } else {
                    drop(value);
                }
                let spare = self.cleanup.take();
                let mut accumulator =
                    match crate::PreparedCleanupAccumulator::rejoin(Exit::Success(()), spare) {
                        Ok(accumulator) => accumulator,
                        Err((_, spare)) => {
                            self.cleanup = spare;
                            return Exit::Die(MemoryError::UnsupportedRunContract.into());
                        }
                    };
                append_change_defects(scratch, &mut accumulator);
                let (result, spare) = accumulator.into_parts();
                self.cleanup = spare;
                match result {
                    Exit::Success(()) => Exit::Die(MemoryError::UnsupportedRunContract.into()),
                    Exit::Fail(error) => Exit::Fail(error),
                    Exit::Die(defect) => Exit::Die(defect),
                    Exit::Interrupted => Exit::Interrupted,
                    Exit::FinalizationFailed(details) => Exit::FinalizationFailed(details),
                }
            }
            other @ (Exit::Fail(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_)) => {
                let spare = self.cleanup.take();
                let mut accumulator = match crate::PreparedCleanupAccumulator::rejoin(other, spare)
                {
                    Ok(accumulator) => accumulator,
                    Err((original, spare)) => {
                        self.cleanup = spare;
                        match crate::PreparedCleanupAccumulator::rejoin(original, None) {
                            Ok(accumulator) => accumulator,
                            Err((original, _)) => {
                                let primary = match original {
                                    Exit::FinalizationFailed(details) => {
                                        return Exit::FinalizationFailed(details);
                                    }
                                    Exit::Fail(error) => crate::PrimaryOutcome::Failed(error),
                                    Exit::Die(defect) => crate::PrimaryOutcome::Defected(defect),
                                    Exit::Interrupted => crate::PrimaryOutcome::WasInterrupted,
                                    Exit::Success(value) => {
                                        ChangeDrain {
                                            scratch,
                                            active: false,
                                        }
                                        .capture(|| drop(value));
                                        return Exit::Die(
                                            MemoryError::UnsupportedRunContract.into(),
                                        );
                                    }
                                };
                                return Exit::FinalizationFailed(crate::Finalization {
                                    primary,
                                    first: crate::CleanupFailure::ReleaseDefect(
                                        MemoryError::UnsupportedRunContract.into(),
                                    ),
                                    rest: crate::CleanupFailures::new(),
                                });
                            }
                        }
                    }
                };
                append_change_defects(scratch, &mut accumulator);
                let (result, spare) = accumulator.into_parts();
                if self.cleanup.is_none() {
                    self.cleanup = spare;
                }
                result
            }
        }
    }
}
/// Shared queue metadata and separate prepared admission inventories.
struct QueueState<T: Send + 'static> {
    /// Gate protecting logical state, buffered payloads, and waiting entries.
    state: Mutex<State<T>>,
    /// Payload inventory shared with escaped items.
    payloads: SlotPool<'static, MaybeUninit<T>>,
    /// Completion control inventory for offers.
    offers: SlotPool<'static, Control<()>>,
    /// Completion control inventory for takes.
    takers: SlotPool<'static, Control<PreparedQueueItem<T>>>,
    // Serialize checkout's pre-gate owner clone, including failed admissions.
    /// Gate serializing taker control checkout and initial owner retention.
    taker_admission: Mutex<()>,
    /// Independent scratch inventory for admitted operations.
    scratch: SlotPool<'static, Scratch<T>>,
    /// Independent shutdown backing and reusable cleanup carrier.
    shutdown: Mutex<Option<Shutdown<T>>>,
    /// Selected policy and storage for cleanup outcomes.
    cleanup: PreparedCleanupConfig<QueueError>,
    /// Pool supplying panic diagnostic reservations.
    panics: PreparedPanicPool,
    /// Limits for payload, producer, and consumer admission.
    capacity: PreparedQueueCapacity,
}
/// Listener plus operation and waiting-entry owners for a prepared take.
type ReservedTaker<T> = (
    prepared_notification::Registration,
    ControlOwner<PreparedQueueItem<T>>,
    ControlOwner<PreparedQueueItem<T>>,
);
/// Prepared FIFO with explicit physical operation and payload limits.
pub struct PreparedQueue<T: Send + 'static> {
    /// Counted owner retaining the queue and its inventories.
    state: SharedSlot<'static, QueueState<T>>,
}
#[repr(transparent)]
/// Retains an affine offer factory until invocation or drop.
struct PendingOfferFactory<F>(/** Pending factory consumed at most once. */ Option<F>);
impl<F> Drop for PendingOfferFactory<F> {
    /// Retires a factory that the offer did not invoke.
    fn drop(&mut self) {
        let factory = self.0.take();
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| drop(factory));
        failures.finish();
    }
}
/// A preadmitted offer. The candidate factory is consumed only when first polled.
pub struct PreparedQueueOffer<T: Send + 'static, F: Send + 'static> {
    /// Completion registration consulted before waiting.
    listener: Option<prepared_notification::Registration>,
    /// Completion control retained by the offer future.
    control: ControlOwner<()>,
    /// Queue in which the operation can register or withdraw.
    queue: PreparedQueue<T>,
    /// Control owner reserved for transfer to the waiting entry.
    entry: Option<ControlOwner<()>>,
    /// Cancellation check reserved for the waiting entry.
    probe: Option<Probe>,
    /// Observer and cancellation check owned by the future.
    cancellation: CancellationControl,
    /// Payload cell reserved before evaluating the factory.
    payload: Option<SlotLease<'static, MaybeUninit<T>>>,
    /// Factory consumed on first polling after checking cancellation.
    factory: PendingOfferFactory<F>,
    /// Adapter mapping factory output into a value or defect.
    apply: fn(F) -> Result<T, crate::Defect>,
    /// Position of the offer when registered.
    position: Option<Position>,
    /// Admitted scratch and cleanup for publication or withdrawal.
    resources: Resources<T>,
    /// Whether the future has transferred its terminal outcome.
    done: bool,
}
/// Physical native offer backing held before the candidate factory is supplied.
#[doc(hidden)]
pub struct PreparedQueueOfferReservation<T: Send + 'static> {
    /// Listener registered against the reserved completion control.
    listener: prepared_notification::Registration,
    /// Control retained by the eventual offer future.
    control: ControlOwner<()>,
    /// Second control owner reserved for the eventual waiting entry.
    entry: ControlOwner<()>,
    /// Uninitialized payload cell reserved before factory installation.
    payload: SlotLease<'static, MaybeUninit<T>>,
    /// Queue whose inventories back the offer.
    queue: PreparedQueue<T>,
    /// Scratch and cleanup reserved before the factory is supplied.
    resources: Resources<T>,
}
impl<T: Send + 'static> PreparedQueueOfferReservation<T> {
    /// Install an affine candidate only after all physical owners exist.
    #[doc(hidden)]
    pub fn start<F: FnOnce() -> T + Send + 'static>(self, factory: F) -> PreparedQueueOffer<T, F> {
        PreparedQueueOffer {
            listener: Some(self.listener),
            control: self.control,
            queue: self.queue,
            entry: Some(self.entry),
            probe: Some(Probe::Uncancelled),
            cancellation: CancellationControl::Uncancelled,
            payload: Some(self.payload),
            factory: PendingOfferFactory(Some(factory)),
            apply: |factory: F| Ok(factory()),
            position: None,
            resources: self.resources,
            done: false,
        }
    }
}
/// A preadmitted take retaining its result's actual payload cell.
pub struct PreparedQueueTake<T: Send + 'static> {
    /// Completion registration retained while the take can wait.
    listener: Option<prepared_notification::Registration>,
    /// Control owning an accepted item until claimed.
    control: ControlOwner<PreparedQueueItem<T>>,
    /// Queue supporting registration and cancellation withdrawal.
    queue: PreparedQueue<T>,
    /// Second control owner available to the waiting entry.
    entry: Option<ControlOwner<PreparedQueueItem<T>>>,
    /// Cancellation check retained with a queued take.
    probe: Option<Probe>,
    /// Cancellation observer owned by the future.
    cancellation: CancellationControl,
    /// Position of the admitted waiting entry.
    position: Option<Position>,
    /// Scratch and cleanup for completion or withdrawal.
    resources: Resources<T>,
    /// Whether the take has attempted initial admission.
    started: bool,
    /// Whether the future has transferred a terminal outcome.
    done: bool,
}
/// A native receiver retaining its actual listener, control and cleanup backing
/// across successful pulls. Dropping it withdraws any pending take.
#[doc(hidden)]
pub struct PreparedQueueReceiver<T: Send + 'static> {
    /// Native take future reused across pulls.
    take: PreparedQueueTake<T>,
    /// Whether the receiver may reuse its prepared backing.
    rearm: bool,
    /// Whether the receiver has reached its terminal state.
    terminal: bool,
}
// Neither future exposes a structurally pinned field. T remains in its stable
// prepared payload cell and the affine factory may be moved before invocation.
impl<T: Send + 'static, F: Send + 'static> Unpin for PreparedQueueOffer<T, F> {}
impl<T: Send + 'static> Unpin for PreparedQueueTake<T> {}
/// Admits a control, its listener, and the waiting entry's counted owner.
fn reserve_control<O: Send + 'static>(
    pool: &SlotPool<'static, Control<O>>,
) -> Result<
    (
        prepared_notification::Registration,
        ControlOwner<O>,
        ControlOwner<O>,
    ),
    MemoryError,
> {
    let lease = pool.checkout()?;
    let listener = lease.changed.listen()?;
    let owner = ControlOwner::new(lease.share());
    let entry = owner.try_clone()?;
    Ok((listener, owner, entry))
}

/// Derived physical storage and panic-reservation bounds for a prepared queue.
#[derive(Clone, Copy, Debug)]
pub struct PreparedQueueDemand {
    /// Region payload and pool metadata, excluding allocator overhead and T-owned pointees.
    pub region_bytes: Bytes,
    /// Physical buffer entries for the selected logical policy.
    pub buffer_slots: usize,
    /// Three phases per removed taker, plus four for own withdrawal/payload retirement.
    /// This also covers a factory panic, which terminates before queue changes.
    pub offer_panic_slots: usize,
    /// Four phases per removed producer, plus three for own withdrawal.
    /// A returned-item destructor replaces that withdrawal on the ready path.
    pub take_panic_slots: usize,
    /// Four phases per producer, three per taker, and one per buffered item.
    /// Drain retains the buffered-item margin for a later Discard.
    pub shutdown_panic_slots: usize,
    /// Separate cleanup buffers for a failing Drain followed by a failing Discard.
    pub shutdown_cleanup_buffers: usize,
}
/// Wake, drop, and cancellation-probe panic phases per retired taker control.
const TAKER_RETIREMENT_PHASES: usize = 3;
/// Wake, drop, cancellation-probe, and payload-discard panic phases per retired offer control.
const OFFER_RETIREMENT_PHASES: usize = 4;
/// Separate cleanup buffers for a failing Drain followed by a failing Discard.
const SHUTDOWN_CLEANUP_BUFFERS: usize = 2;
/// Concurrent live taker control aliases per physical taker (waiting queue entry + active future).
const TAKER_ALIASES_PER_WAITER: usize = 2;
/// Pool root handle retaining the taker slot pool.
const TAKER_POOL_ROOT_OWNER: usize = 1;
/// Serialized checkout transient owner held inside `reserve_taker`.
const TAKER_CHECKOUT_TRANSIENT_OWNER: usize = 1;
/// Rearm/rollback transient owner during wait registration transitions.
const TAKER_REARM_TRANSIENT_OWNER: usize = 1;
/// Drain-local control owner popped while delivering a notification.
const TAKER_DRAIN_LOCAL_OWNER: usize = 1;
/// Sum of fixed taker-pool alias owners outside notification scratch and live takers.
const TAKER_FIXED_ALIAS_OWNERS: usize = TAKER_POOL_ROOT_OWNER
    + TAKER_CHECKOUT_TRANSIENT_OWNER
    + TAKER_REARM_TRANSIENT_OWNER
    + TAKER_DRAIN_LOCAL_OWNER;

/// Computes the offer diagnostic bound for the configured takers.
fn offer_diagnostics(takers: usize) -> Result<usize, MemoryError> {
    // Three phases per removed taker, then an own withdrawal's three phases
    // and payload discard. A factory panic terminates before these changes.
    takers
        .checked_mul(TAKER_RETIREMENT_PHASES)
        .and_then(|n| n.checked_add(OFFER_RETIREMENT_PHASES))
        .ok_or(MemoryError::ArithmeticOverflow)
}
/// Computes the take diagnostic bound for the configured producers.
fn take_diagnostics(producers: usize) -> Result<usize, MemoryError> {
    // Three phases plus one discarded payload per removed offer, followed by
    // either own withdrawal's three phases or one returned-item destructor.
    producers
        .checked_mul(OFFER_RETIREMENT_PHASES)
        .and_then(|n| n.checked_add(TAKER_RETIREMENT_PHASES))
        .ok_or(MemoryError::ArithmeticOverflow)
}
impl<T: Send + 'static> PreparedQueue<T> {
    /// Serializes the initial retention of a prepared take control.
    fn reserve_taker(&self) -> Result<ReservedTaker<T>, MemoryError> {
        let gate = self
            .state
            .taker_admission
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        // Fresh controls are empty: the final owner takes any prior outcome
        // outside its gate before returning the slot. Listener retirement also
        // clears its Waker before the listener slot can return.
        let result = reserve_control(&self.state.takers);
        drop(gate);
        result
    }
    /// Reserves scratch, diagnostics, and cleanup before admission.
    fn reserve_resources(&self, panic_count: usize) -> Result<Resources<T>, MemoryError> {
        let mut scratch = ScratchOwner::new(self.state.scratch.checkout()?);
        for _ in 0..panic_count {
            scratch
                .get_mut()
                .panics
                .push_reserved(self.state.panics.try_reserve()?);
        }
        let cleanup = self.state.cleanup.reserve_failures()?;
        Ok(Resources {
            scratch,
            cleanup: Some(cleanup),
        })
    }
    /// Compute actual inline/pool demand. Allocator headers and T-owned pointees are additional.
    ///
    /// # Errors
    /// Returns arithmetic overflow, invalid backing layout, or unsupported physical alias demand before preparing the queue.
    pub fn demand(
        logical: QueueCapacity,
        capacity: PreparedQueueCapacity,
    ) -> Result<PreparedQueueDemand, MemoryError> {
        /// Computes checked inline storage for an array of the record type.
        fn array<T>(count: usize) -> Result<Bytes, MemoryError> {
            Ok(Bytes::new(
                std::alloc::Layout::array::<T>(count)
                    .map_err(|_| MemoryError::InvalidLayout)?
                    .size(),
            ))
        }
        // Taker-pool handles are private: at most two per physical taker,
        // plus the total physically provisioned notification scratch entries
        // (including one removed into a drain local per scratch), plus the
        // pool owner and serialized checkout/rearm transient margin.
        // This bound makes an internal receiver's checked owner retain unable
        // to reach SharedSlot's isize::MAX owner limit without allocation.
        let operations = capacity
            .producers
            .checked_add(capacity.takers)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let notify = operations;
        let scratch_count = operations
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let aliases = scratch_count
            .checked_mul(notify)
            .and_then(|n| {
                capacity
                    .takers
                    .checked_mul(TAKER_ALIASES_PER_WAITER)
                    .and_then(|live| n.checked_add(live))
            })
            .and_then(|n| n.checked_add(TAKER_FIXED_ALIAS_OWNERS))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        if aliases >= isize::MAX as usize {
            return Err(MemoryError::OwnerLimit);
        }
        let buffer_slots = match logical {
            QueueCapacity::Unbounded => capacity.payloads,
            QueueCapacity::Bounded(limit) => {
                if capacity.payloads < limit.get() {
                    return Err(MemoryError::UnsupportedRunContract);
                }
                limit.get()
            }
            QueueCapacity::Rendezvous => 0,
        };
        let offer_panic_slots = offer_diagnostics(capacity.takers)?;
        let take_panic_slots = take_diagnostics(capacity.producers)?;
        let shutdown_panic_slots = capacity
            .producers
            .checked_mul(OFFER_RETIREMENT_PHASES)
            .and_then(|n| {
                capacity
                    .takers
                    .checked_mul(TAKER_RETIREMENT_PHASES)
                    .and_then(|t| n.checked_add(t))
            })
            .and_then(|n| n.checked_add(buffer_slots))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let discard = capacity
            .producers
            .checked_add(buffer_slots)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let panic_slots = offer_panic_slots
            .max(take_panic_slots)
            .max(shutdown_panic_slots);
        let scratch_arrays = array::<Notify<T>>(notify)?
            .checked_add(array::<PreparedQueueItem<T>>(discard)?)?
            .checked_add(array::<PreparedPanicReservation>(panic_slots)?)?
            .checked_add(array::<crate::Defect>(panic_slots)?)?
            .checked_mul(scratch_count)?;
        let region_bytes = SlotPool::<QueueState<T>>::storage_bytes(1)?
            .checked_add(SlotPool::<MaybeUninit<T>>::storage_bytes(
                capacity.payloads,
            )?)?
            .checked_add(SlotPool::<Control<()>>::storage_bytes(capacity.producers)?)?
            .checked_add(SlotPool::<Control<PreparedQueueItem<T>>>::storage_bytes(
                capacity.takers,
            )?)?
            .checked_add(prepared_notification::Event::storage_bytes(1)?.checked_mul(operations)?)?
            .checked_add(PreparedWaiting::<Offer<T>>::payload_bytes(
                capacity.producers,
            )?)?
            .checked_add(PreparedWaiting::<Taker<T>>::payload_bytes(capacity.takers)?)?
            .checked_add(array::<Option<PreparedQueueItem<T>>>(buffer_slots)?)?
            .checked_add(SlotPool::<Scratch<T>>::storage_bytes(scratch_count)?)?
            .checked_add(scratch_arrays)?;
        Ok(PreparedQueueDemand {
            region_bytes,
            buffer_slots,
            offer_panic_slots,
            take_panic_slots,
            shutdown_panic_slots,
            shutdown_cleanup_buffers: SHUTDOWN_CLEANUP_BUFFERS,
        })
    }
    /// Prepare real payload, waiter, scratch and independent shutdown backing.
    ///
    /// # Errors
    /// Returns the actual demand, regional storage, cleanup, panic-slot, or ownership admission refusal before accepting queue operations.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        logical: QueueCapacity,
        capacity: PreparedQueueCapacity,
        cleanup: &PreparedCleanupConfig<QueueError>,
        panics: &PreparedPanicPool,
    ) -> Result<Self, MemoryError> {
        let demand = Self::demand(logical, capacity)?;
        let operations = capacity
            .producers
            .checked_add(capacity.takers)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let notify = operations;
        let discard = capacity
            .producers
            .checked_add(demand.buffer_slots)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let panic_slots = demand
            .offer_panic_slots
            .max(demand.take_panic_slots)
            .max(demand.shutdown_panic_slots);
        let scratch = memory.slots(
            region,
            operations
                .checked_add(1)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            |_| {
                Ok(Scratch {
                    notify: FixedVector::prepare(memory.allocator(region)?, notify)?,
                    discard: FixedVector::prepare(memory.allocator(region)?, discard)?,
                    panics: FixedVector::prepare(memory.allocator(region)?, panic_slots)?,
                    defects: FixedVector::prepare(memory.allocator(region)?, panic_slots)?,
                    diagnostics_exhausted: false,
                })
            },
        )?;
        let mut shutdown_scratch = scratch.checkout()?;
        for _ in 0..demand.shutdown_panic_slots {
            shutdown_scratch.panics.push_reserved(panics.try_reserve()?);
        }
        let shutdown_cleanup = cleanup.reserve_failures()?;
        let shutdown_spare = cleanup.reserve_failures()?;
        let payloads = memory.slots(region, capacity.payloads, |_| Ok(MaybeUninit::uninit()))?;
        let offers = memory.slots(region, capacity.producers, |_| {
            Ok(Control {
                outcome: Mutex::new(None),
                changed: prepared_notification::Event::prepare(memory, region, 1)?,
            })
        })?;
        let takers = memory.slots(region, capacity.takers, |_| {
            Ok(Control {
                outcome: Mutex::new(None),
                changed: prepared_notification::Event::prepare(memory, region, 1)?,
            })
        })?;
        let state = State {
            capacity: logical,
            buffer: FixedRing::prepare(memory.allocator(region)?, demand.buffer_slots)?,
            offers: PreparedWaiting::prepare(memory, region, capacity.producers)?,
            takers: PreparedWaiting::prepare(memory, region, capacity.takers)?,
            closed: false,
        };
        let mut record = Some(QueueState {
            state: Mutex::new(state),
            payloads,
            offers,
            takers,
            taker_admission: Mutex::new(()),
            scratch,
            shutdown: Mutex::new(Some(Shutdown {
                scratch: ScratchOwner::new(shutdown_scratch),
                cleanup: shutdown_cleanup,
                spare: Some(shutdown_spare),
            })),
            cleanup: cleanup.try_clone()?,
            panics: panics.try_clone()?,
            capacity,
        });
        let root = memory.slots(region, 1, |_| record.take().ok_or(MemoryError::NoSlot))?;
        Ok(Self {
            state: root.checkout()?.share(),
        })
    }
    /// Retain the same queue without allocating.
    ///
    /// # Errors
    /// Returns the actual memory refusal if queue ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            state: self.state.try_clone()?,
        })
    }
    /// Return the number of buffered items, excluding pending producers.
    pub fn size_now(&self) -> usize {
        self.state
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .buffer
            .len()
    }
    /// Admit a native offer whose cancellation is withdrawal on future drop.
    /// Refusal returns the original, uninvoked factory.
    #[doc(hidden)]
    #[allow(clippy::result_large_err)]
    pub fn offer_native<F: FnOnce() -> T + Send + 'static>(
        &self,
        factory: F,
    ) -> Result<PreparedQueueOffer<T, F>, (MemoryError, F)> {
        match self.reserve_native_offer() {
            Ok(reservation) => Ok(reservation.start(factory)),
            Err(error) => Err((error, factory)),
        }
    }
    /// Reserve the native offer's complete physical backing without a factory.
    #[doc(hidden)]
    pub fn reserve_native_offer(&self) -> Result<PreparedQueueOfferReservation<T>, MemoryError> {
        let payload = self.state.payloads.checkout()?;
        let (listener, control, entry) = reserve_control(&self.state.offers)?;
        let queue = self.try_clone()?;
        let count = offer_diagnostics(self.state.capacity.takers)?;
        let resources = self.reserve_resources(count)?;
        Ok(PreparedQueueOfferReservation {
            listener,
            control,
            entry,
            payload,
            queue,
            resources,
        })
    }
    /// Admit one native take whose cancellation is withdrawal on future drop.
    #[doc(hidden)]
    pub fn take_native(&self) -> Result<PreparedQueueTake<T>, MemoryError> {
        let (listener, control, entry) = self.reserve_taker()?;
        let queue = self.try_clone()?;
        let count = take_diagnostics(self.state.capacity.producers)?;
        let resources = self.reserve_resources(count)?;
        Ok(PreparedQueueTake {
            listener: Some(listener),
            control,
            queue,
            entry: Some(entry),
            probe: Some(Probe::Uncancelled),
            cancellation: CancellationControl::Uncancelled,
            position: None,
            resources,
            started: false,
            done: false,
        })
    }
    /// Admit a receiver once before native pull-driven delivery begins.
    #[doc(hidden)]
    pub fn native_receiver(&self) -> Result<PreparedQueueReceiver<T>, MemoryError> {
        Ok(PreparedQueueReceiver {
            take: self.take_native()?,
            rearm: false,
            terminal: false,
        })
    }
    /// Admit an affine offer under the native context before invoking `factory`.
    #[allow(clippy::result_large_err, clippy::type_complexity)]
    ///
    /// # Errors
    /// Returns actual producer, payload, listener, cleanup, panic-slot, cancellation, or ownership admission refusal with the original context and uninvoked factory.
    pub fn offer_with_context<E: Send + 'static, F: FnOnce() -> T + Send + 'static>(
        &self,
        context: crate::internal::runtime::prepared_graph::FutureContext<E>,
        factory: F,
    ) -> Result<
        PreparedQueueOffer<T, F>,
        (
            MemoryError,
            crate::internal::runtime::prepared_graph::FutureContext<E>,
            F,
        ),
    > {
        self.offer_context_inner(context, factory, |factory| Ok(factory()))
    }
    /// Admit a candidate whose environment access may return an existing defect.
    #[allow(clippy::result_large_err, clippy::type_complexity)]
    ///
    /// # Errors
    /// Returns actual producer, payload, listener, cleanup, panic-slot, cancellation, or ownership admission refusal with the original context and uninvoked factory.
    pub fn offer_try_with_context<
        E: Send + 'static,
        F: FnOnce() -> Result<T, crate::Defect> + Send + 'static,
    >(
        &self,
        context: crate::internal::runtime::prepared_graph::FutureContext<E>,
        factory: F,
    ) -> Result<
        PreparedQueueOffer<T, F>,
        (
            MemoryError,
            crate::internal::runtime::prepared_graph::FutureContext<E>,
            F,
        ),
    > {
        self.offer_context_inner(context, factory, |factory| factory())
    }
    #[allow(clippy::result_large_err, clippy::type_complexity)]
    /// Admits a prepared offer with cancellation ownership selected by the context.
    fn offer_context_inner<E: Send + 'static, F: Send + 'static>(
        &self,
        context: crate::internal::runtime::prepared_graph::FutureContext<E>,
        factory: F,
        apply: fn(F) -> Result<T, crate::Defect>,
    ) -> Result<
        PreparedQueueOffer<T, F>,
        (
            MemoryError,
            crate::internal::runtime::prepared_graph::FutureContext<E>,
            F,
        ),
    > {
        let admitted = (|| {
            let probe = context.try_probe()?;
            let payload = self.state.payloads.checkout()?;
            let (listener, control, entry) = reserve_control(&self.state.offers)?;
            let queue = self.try_clone()?;
            let resources =
                self.reserve_resources(offer_diagnostics(self.state.capacity.takers)?)?;
            Ok::<_, MemoryError>((probe, payload, listener, control, entry, queue, resources))
        })();
        match admitted {
            Ok((probe, payload, listener, control, entry, queue, resources)) => {
                Ok(PreparedQueueOffer {
                    listener: Some(listener),
                    control,
                    queue,
                    entry: Some(entry),
                    probe: Some(Probe::Context(probe)),
                    cancellation: CancellationControl::Context(context.into_cancellation_control()),
                    payload: Some(payload),
                    factory: PendingOfferFactory(Some(factory)),
                    apply,
                    position: None,
                    resources,
                    done: false,
                })
            }
            Err(error) => Err((error, context, factory)),
        }
    }
    /// Admit an affine offer using a standalone prepared cancellation token.
    #[allow(clippy::result_large_err)]
    ///
    /// # Errors
    /// Returns actual prepared producer, payload, listener, cancellation, or ownership refusal together with the original uninvoked factory.
    pub fn offer_with<F: FnOnce() -> T + Send + 'static>(
        &self,
        token: &PreparedCancellation,
        factory: F,
    ) -> Result<PreparedQueueOffer<T, F>, (MemoryError, F)> {
        let admitted = (|| {
            let probe = token.try_clone()?;
            let cancellation = token.try_clone()?;
            let wait = token.cancelled()?;
            let payload = self.state.payloads.checkout()?;
            let (listener, control, entry) = reserve_control(&self.state.offers)?;
            let queue = self.try_clone()?;
            let resources =
                self.reserve_resources(offer_diagnostics(self.state.capacity.takers)?)?;
            Ok::<_, MemoryError>((
                probe,
                cancellation,
                wait,
                payload,
                listener,
                control,
                entry,
                queue,
                resources,
            ))
        })();
        match admitted {
            Ok((probe, token, wait, payload, listener, control, entry, queue, resources)) => {
                Ok(PreparedQueueOffer {
                    listener: Some(listener),
                    control,
                    queue,
                    entry: Some(entry),
                    probe: Some(Probe::Standalone(probe)),
                    cancellation: CancellationControl::Standalone { wait, token },
                    payload: Some(payload),
                    factory: PendingOfferFactory(Some(factory)),
                    apply: |factory: F| Ok(factory()),
                    position: None,
                    resources,
                    done: false,
                })
            }
            Err(error) => Err((error, factory)),
        }
    }
    /// Admit a take under the native context before starting the operation.
    #[allow(clippy::result_large_err)]
    ///
    /// # Errors
    /// Returns actual taker, listener, cleanup, cancellation, or ownership admission refusal together with the original context.
    pub fn take_with_context<E: Send + 'static>(
        &self,
        context: crate::internal::runtime::prepared_graph::FutureContext<E>,
    ) -> Result<
        PreparedQueueTake<T>,
        (
            MemoryError,
            crate::internal::runtime::prepared_graph::FutureContext<E>,
        ),
    > {
        let admitted = (|| {
            let probe = context.try_probe()?;
            let (listener, control, entry) = self.reserve_taker()?;
            let queue = self.try_clone()?;
            let count = take_diagnostics(self.state.capacity.producers)?;
            let resources = self.reserve_resources(count)?;
            Ok::<_, MemoryError>((probe, listener, control, entry, queue, resources))
        })();
        match admitted {
            Ok((probe, listener, control, entry, queue, resources)) => Ok(PreparedQueueTake {
                listener: Some(listener),
                control,
                queue,
                entry: Some(entry),
                probe: Some(Probe::Context(probe)),
                cancellation: CancellationControl::Context(context.into_cancellation_control()),
                position: None,
                resources,
                started: false,
                done: false,
            }),
            Err(error) => Err((error, context)),
        }
    }
    /// Admit a take using a standalone prepared cancellation token.
    ///
    /// # Errors
    /// Returns actual prepared taker, listener, cleanup, cancellation, or ownership admission refusal before starting the take.
    pub fn take(&self, token: &PreparedCancellation) -> Result<PreparedQueueTake<T>, MemoryError> {
        let probe = token.try_clone()?;
        let cancellation = token.try_clone()?;
        let wait = token.cancelled()?;
        let (listener, control, entry) = self.reserve_taker()?;
        let queue = self.try_clone()?;
        let count = take_diagnostics(self.state.capacity.producers)?;
        let resources = self.reserve_resources(count)?;
        Ok(PreparedQueueTake {
            listener: Some(listener),
            control,
            queue,
            entry: Some(entry),
            probe: Some(Probe::Standalone(probe)),
            cancellation: CancellationControl::Standalone {
                wait,
                token: cancellation,
            },
            position: None,
            resources,
            started: false,
            done: false,
        })
    }
}

/// Completes a removed offer unsuccessfully and defers payload destruction.
fn fail_offer<T: Send + 'static>(
    entry: Offer<T>,
    scratch: &mut Scratch<T>,
    result: Exit<(), QueueError>,
) {
    let Offer {
        item,
        control,
        probe,
    } = entry;
    control.set(result);
    scratch.notify.push_reserved(Notify::Offer(control, probe));
    scratch.discard.push_reserved(item);
}
/// Publishes a take result before queuing its notification.
fn complete_taker<T: Send + 'static>(
    entry: Taker<T>,
    scratch: &mut Scratch<T>,
    result: Exit<PreparedQueueItem<T>, QueueError>,
) {
    entry.control.set(result);
    scratch
        .notify
        .push_reserved(Notify::Take(entry.control, entry.probe));
}
/// Removes cancelled offers and returns the oldest active offer.
fn live_offer<T: Send + 'static>(
    state: &mut State<T>,
    scratch: &mut Scratch<T>,
) -> Option<Offer<T>> {
    while let Some(entry) = state.offers.pop_front() {
        if entry.probe.is_requested() {
            fail_offer(entry, scratch, Exit::Interrupted);
        } else {
            return Some(entry);
        }
    }
    None
}
/// Completes a producer successfully and transfers its payload to delivery.
fn complete_offer<T: Send + 'static>(
    entry: Offer<T>,
    scratch: &mut Scratch<T>,
) -> PreparedQueueItem<T> {
    let Offer {
        item,
        control,
        probe,
    } = entry;
    control.set(Exit::Success(()));
    scratch.notify.push_reserved(Notify::Offer(control, probe));
    item
}
/// Checks whether the logical policy permits another buffered item.
const fn permits_buffer(capacity: QueueCapacity, len: usize) -> bool {
    match capacity {
        QueueCapacity::Rendezvous => false,
        QueueCapacity::Bounded(max) => len < max.get(),
        QueueCapacity::Unbounded => true,
    }
}
/// Outcome of initial admission before polling a waiting entry.
enum Admission<B> {
    /// Operation completed during admission.
    Ready(/** Complete exit returned by admission. */ Exit<B, QueueError>),
    /// Operation registered and awaiting completion or withdrawal.
    Pending(/** Position identifying the waiting operation. */ Position),
}
impl<T: Send + 'static> PreparedQueue<T> {
    /// Attempts immediate delivery or registers the offer in FIFO order.
    fn admit_offer(
        &self,
        item: PreparedQueueItem<T>,
        entry: ControlOwner<()>,
        probe: Probe,
        scratch: &mut Scratch<T>,
    ) -> Admission<()> {
        let mut state = self
            .state
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let requested = probe.is_requested();
        if requested || state.closed {
            let exit = if requested {
                Exit::Interrupted
            } else {
                Exit::Fail(QueueError::Shutdown)
            };
            scratch.discard.push_reserved(item);
            drop(state);
            let mut cleanup = ChangeDrain {
                scratch,
                active: false,
            };
            cleanup.capture(|| drop(probe));
            cleanup.capture(|| drop(entry));
            return Admission::Ready(exit);
        }
        while let Some(taker) = state.takers.pop_front() {
            if taker.probe.is_requested() {
                complete_taker(taker, scratch, Exit::Interrupted);
            } else {
                complete_taker(taker, scratch, Exit::Success(item));
                // This control is not a registered waiter and must not wake.
                drop(state);
                let mut cleanup = ChangeDrain {
                    scratch,
                    active: false,
                };
                cleanup.capture(|| drop(probe));
                cleanup.capture(|| drop(entry));
                return Admission::Ready(Exit::Success(()));
            }
        }
        if permits_buffer(state.capacity, state.buffer.len()) {
            state.buffer.push_reserved(item);
            drop(state);
            let mut cleanup = ChangeDrain {
                scratch,
                active: false,
            };
            cleanup.capture(|| drop(probe));
            cleanup.capture(|| drop(entry));
            Admission::Ready(Exit::Success(()))
        } else {
            match state.offers.try_push_back(Offer {
                item,
                control: entry,
                probe,
            }) {
                Ok(position) => Admission::Pending(position),
                Err((
                    error,
                    Offer {
                        item,
                        control,
                        probe,
                    },
                )) => {
                    drop(state);
                    let mut cleanup = ChangeDrain {
                        scratch,
                        active: false,
                    };
                    cleanup.capture(|| drop(item));
                    cleanup.capture(|| drop(control));
                    cleanup.capture(|| drop(probe));
                    Admission::Ready(Exit::Die(error.into()))
                }
            }
        }
    }
    /// Attempts immediate delivery or registers the take in FIFO order.
    fn admit_take(
        &self,
        entry: ControlOwner<PreparedQueueItem<T>>,
        probe: Probe,
        scratch: &mut Scratch<T>,
    ) -> Admission<PreparedQueueItem<T>> {
        let mut state = self
            .state
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let outcome = if probe.is_requested() {
            Exit::Interrupted
        } else if let Some(item) = state.buffer.pop_front() {
            if !state.closed
                && let Some(offer) = live_offer(&mut state, scratch)
            {
                let replacement = complete_offer(offer, scratch);
                state.buffer.push_reserved(replacement);
            }
            Exit::Success(item)
        } else if !state.closed {
            if let Some(offer) = live_offer(&mut state, scratch) {
                Exit::Success(complete_offer(offer, scratch))
            } else {
                return match state.takers.try_push_back(Taker {
                    control: entry,
                    probe,
                }) {
                    Ok(position) => Admission::Pending(position),
                    Err((error, Taker { control, probe })) => {
                        drop(state);
                        let mut cleanup = ChangeDrain {
                            scratch,
                            active: false,
                        };
                        cleanup.capture(|| drop(control));
                        cleanup.capture(|| drop(probe));
                        Admission::Ready(Exit::Die(error.into()))
                    }
                };
            }
        } else {
            Exit::Fail(QueueError::Shutdown)
        };
        let drained = state.closed && state.buffer.is_empty();
        drop(state);
        let mut failures = crate::defect::CleanupUnwinds::new();
        if drained {
            let retired = self
                .state
                .shutdown
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            if let Some(Shutdown {
                scratch,
                cleanup,
                spare,
            }) = retired
            {
                failures.capture(|| drop(scratch));
                failures.capture(|| drop(cleanup));
                failures.capture(|| drop(spare));
            }
        }
        let mut cleanup = ChangeDrain {
            scratch,
            active: false,
        };
        failures.capture(|| cleanup.capture(|| drop(probe)));
        failures.capture(|| cleanup.capture(|| drop(entry)));
        failures.finish();
        Admission::Ready(outcome)
    }
    /// Withdraws a matching offer and completes it as interrupted.
    fn withdraw_offer(
        &self,
        position: Position,
        control: &ControlOwner<()>,
        scratch: &mut Scratch<T>,
    ) {
        let mut state = self
            .state
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(entry) = state
            .offers
            .remove_where(position, |entry| entry.control.same(control))
        {
            fail_offer(entry, scratch, Exit::Interrupted);
        }
    }
    /// Withdraws a matching take and completes it as interrupted.
    fn withdraw_take(
        &self,
        position: Position,
        control: &ControlOwner<PreparedQueueItem<T>>,
        scratch: &mut Scratch<T>,
    ) {
        let mut state = self
            .state
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(entry) = state
            .takers
            .remove_where(position, |entry| entry.control.same(control))
        {
            complete_taker(entry, scratch, Exit::Interrupted);
        }
    }
}

/// Withdraws any remaining registration and finishes its detached outcome.
fn finish_detached_offer<T: Send + 'static, F: Send + 'static>(
    this: &mut PreparedQueueOffer<T, F>,
) -> Exit<(), QueueError> {
    if let Some(position) = this.position.take() {
        this.queue
            .withdraw_offer(position, &this.control, this.resources.scratch.get_mut());
    }
    this.done = true;
    let outcome = this
        .control
        .take()
        .unwrap_or_else(|| Exit::Die(MemoryError::ConstructionUnbound.into()));
    this.resources.finish(outcome)
}
impl<T: Send + 'static, F: Send + 'static> std::future::Future for PreparedQueueOffer<T, F> {
    /// Terminal offer exit after queue cleanup.
    type Output = Exit<(), QueueError>;
    /// Evaluates the factory once and waits for the offer outcome.
    fn poll(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        let this = &mut *self;
        let Some(listener) = this.listener.as_ref() else {
            return std::task::Poll::Ready(finish_detached_offer(this));
        };
        if let Some(factory) = this.factory.0.take() {
            if this.cancellation.is_requested() {
                this.done = true;
                return std::task::Poll::Ready(this.resources.finish(Exit::Interrupted));
            }
            let (Some(cell), Some(entry), Some(probe), Some(panic)) = (
                this.payload.take(),
                this.entry.take(),
                this.probe.take(),
                this.resources.scratch.get_mut().panics.pop(),
            ) else {
                this.done = true;
                return std::task::Poll::Ready(
                    this.resources
                        .finish(Exit::Die(MemoryError::ConstructionUnbound.into())),
                );
            };
            let value = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                (this.apply)(factory)
            })) {
                Ok(Ok(value)) => {
                    this.resources.scratch.get_mut().panics.push_reserved(panic);
                    value
                }
                Ok(Err(defect)) => {
                    this.resources.scratch.get_mut().panics.push_reserved(panic);
                    this.done = true;
                    return std::task::Poll::Ready(this.resources.finish(Exit::Die(defect)));
                }
                Err(payload) => {
                    this.done = true;
                    return std::task::Poll::Ready(
                        this.resources.finish(Exit::Die(panic.capture(payload))),
                    );
                }
            };
            let item = PreparedQueueItem::new(cell, value);
            match this
                .queue
                .admit_offer(item, entry, probe, this.resources.scratch.get_mut())
            {
                Admission::Ready(outcome) => {
                    this.done = true;
                    return std::task::Poll::Ready(this.resources.finish(outcome));
                }
                Admission::Pending(position) => {
                    this.position = Some(position);
                    let result = this.resources.finish(Exit::Success(()));
                    if !matches!(result, Exit::Success(())) {
                        this.queue.withdraw_offer(
                            position,
                            &this.control,
                            this.resources.scratch.get_mut(),
                        );
                        this.position = None;
                        this.done = true;
                        let committed = this.control.take();
                        if let Err(payload) =
                            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                                drop(committed);
                            }))
                        {
                            crate::defect::retire_panic_payload(payload);
                        }
                        return std::task::Poll::Ready(this.resources.finish(result));
                    }
                }
            }
        }
        listener.reset();
        let _ = listener.poll(cx);
        this.cancellation.poll(cx);
        if let Some(outcome) = this.control.take() {
            this.position = None;
            this.done = true;
            return std::task::Poll::Ready(this.resources.finish(outcome));
        }
        if this.cancellation.is_requested() {
            if let Some(position) = this.position.take() {
                this.queue.withdraw_offer(
                    position,
                    &this.control,
                    this.resources.scratch.get_mut(),
                );
            }
            if let Some(outcome) = this.control.take() {
                this.done = true;
                return std::task::Poll::Ready(this.resources.finish(outcome));
            }
        }
        std::task::Poll::Pending
    }
}
impl<T: Send + 'static> std::future::Future for PreparedQueueTake<T> {
    /// Terminal take exit carrying the prepared item on success.
    type Output = Exit<PreparedQueueItem<T>, QueueError>;
    /// Admits the take once, then observes completion or cancellation.
    fn poll(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        let this = &mut *self;
        let Some(listener) = this.listener.as_ref() else {
            if let Some(position) = this.position.take() {
                this.queue
                    .withdraw_take(position, &this.control, this.resources.scratch.get_mut());
            }
            this.done = true;
            let outcome = this
                .control
                .take()
                .unwrap_or_else(|| Exit::Die(MemoryError::ConstructionUnbound.into()));
            return std::task::Poll::Ready(this.resources.finish(outcome));
        };
        if !this.started {
            this.started = true;
            let (Some(entry), Some(probe)) = (this.entry.take(), this.probe.take()) else {
                this.done = true;
                return std::task::Poll::Ready(
                    this.resources
                        .finish(Exit::Die(MemoryError::ConstructionUnbound.into())),
                );
            };
            match this
                .queue
                .admit_take(entry, probe, this.resources.scratch.get_mut())
            {
                Admission::Ready(outcome) => {
                    this.done = true;
                    return std::task::Poll::Ready(this.resources.finish(outcome));
                }
                Admission::Pending(position) => {
                    this.position = Some(position);
                    let result = this.resources.finish(Exit::Success(()));
                    if !matches!(result, Exit::Success(())) {
                        this.queue.withdraw_take(
                            position,
                            &this.control,
                            this.resources.scratch.get_mut(),
                        );
                        this.position = None;
                        this.done = true;
                        let committed = this.control.take();
                        if let Err(payload) =
                            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                                drop(committed);
                            }))
                        {
                            crate::defect::retire_panic_payload(payload);
                        }
                        return std::task::Poll::Ready(match this.resources.finish(result) {
                            Exit::Success(()) => {
                                Exit::Die(MemoryError::UnsupportedRunContract.into())
                            }
                            Exit::Fail(error) => Exit::Fail(error),
                            Exit::Die(defect) => Exit::Die(defect),
                            Exit::Interrupted => Exit::Interrupted,
                            Exit::FinalizationFailed(details) => Exit::FinalizationFailed(details),
                        });
                    }
                }
            }
        }
        listener.reset();
        let _ = listener.poll(cx);
        this.cancellation.poll(cx);
        if let Some(outcome) = this.control.take() {
            this.position = None;
            this.done = true;
            return std::task::Poll::Ready(this.resources.finish(outcome));
        }
        if this.cancellation.is_requested() {
            if let Some(position) = this.position.take() {
                this.queue
                    .withdraw_take(position, &this.control, this.resources.scratch.get_mut());
            }
            if let Some(outcome) = this.control.take() {
                this.done = true;
                return std::task::Poll::Ready(this.resources.finish(outcome));
            }
        }
        std::task::Poll::Pending
    }
}
impl<T: Send + 'static> PreparedQueueReceiver<T> {
    /// Poll the next item using the same preadmitted control, listener,
    /// cleanup carrier and diagnostics. A non-success outcome is terminal.
    /// Removed entry aliases held by older notifications can only wake; they
    /// cannot write the new outcome after their queue-gated removal.
    #[doc(hidden)]
    pub fn poll_take(
        &mut self,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Result<Exit<PreparedQueueItem<T>, QueueError>, MemoryError>> {
        if self.terminal {
            return std::task::Poll::Ready(Err(MemoryError::Closed));
        }
        if self.rearm {
            // Preparation checked the maximum private taker/notification
            // owner count; this checked retain allocates no backing or control.
            self.take.entry = Some(self.take.control.try_clone()?);
            self.take.probe = Some(Probe::Uncancelled);
            self.take.started = false;
            self.take.done = false;
            self.rearm = false;
        }
        match std::future::Future::poll(std::pin::Pin::new(&mut self.take), cx) {
            std::task::Poll::Pending => std::task::Poll::Pending,
            std::task::Poll::Ready(outcome) => {
                self.rearm = matches!(&outcome, Exit::Success(_));
                self.terminal = !self.rearm;
                std::task::Poll::Ready(Ok(outcome))
            }
        }
    }
}
impl<T: Send + 'static, F: Send + 'static> Drop for PreparedQueueOffer<T, F> {
    /// Withdraws a pending offer and retires any unclaimed completion.
    fn drop(&mut self) {
        if !self.done {
            if let Some(position) = self.position.take() {
                self.queue.withdraw_offer(
                    position,
                    &self.control,
                    self.resources.scratch.get_mut(),
                );
                drop(self.resources.finish(Exit::Success(())));
            }
            let outcome = self.control.take();
            if let Err(payload) =
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(outcome)))
            {
                crate::defect::retire_panic_payload(payload);
            }
        }
    }
}
impl<T: Send + 'static> Drop for PreparedQueueTake<T> {
    /// Withdraws a pending take and retires any unclaimed item.
    fn drop(&mut self) {
        if !self.done {
            if let Some(position) = self.position.take() {
                self.queue
                    .withdraw_take(position, &self.control, self.resources.scratch.get_mut());
                drop(self.resources.finish(Exit::Success(())));
            }
            let outcome = self.control.take();
            if let Err(payload) =
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(outcome)))
            {
                crate::defect::retire_panic_payload(payload);
            }
        }
    }
}

impl<T: Send + 'static> PreparedQueue<T> {
    /// Reopen a closed, drained queue only when this is the sole root owner.
    /// The independent shutdown backing is reacquired before any state change;
    /// escaped item cells retain their own physical pool slots.
    #[doc(hidden)]
    pub fn rearm_quiescent(&mut self) -> Result<(), MemoryError> {
        if !self.state.is_unique() {
            return Err(MemoryError::Busy);
        }
        {
            let state = self
                .state
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if !state.closed
                || !state.buffer.is_empty()
                || !state.offers.is_empty()
                || !state.takers.is_empty()
            {
                return Err(MemoryError::Busy);
            }
        }
        if self
            .state
            .shutdown
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_some()
        {
            return Err(MemoryError::Busy);
        }
        let demand = Self::demand(
            self.state
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .capacity,
            self.state.capacity,
        )?;
        let mut resources = self.reserve_resources(demand.shutdown_panic_slots)?;
        let spare = self.state.cleanup.reserve_failures()?;
        let mut state = self
            .state
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut shutdown = self
            .state
            .shutdown
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !state.closed
            || !state.buffer.is_empty()
            || !state.offers.is_empty()
            || !state.takers.is_empty()
            || shutdown.is_some()
        {
            return Err(MemoryError::Busy);
        }
        let Some(cleanup) = resources.cleanup.take() else {
            return Err(MemoryError::ConstructionUnbound);
        };
        let Resources { scratch, .. } = resources;
        *shutdown = Some(Shutdown {
            scratch,
            cleanup,
            spare: Some(spare),
        });
        state.closed = false;
        drop(shutdown);
        drop(state);
        Ok(())
    }
    /// Close admission and settle pending operations using independently reserved shutdown backing.
    /// Drain preserves committed buffered items for subsequent takes.
    ///
    /// # Errors
    /// Returns actual independent shutdown backing or ownership admission refusal before changing queue state. Accepted cleanup failures remain in the returned exit.
    pub fn shutdown_now(
        &self,
        mode: crate::QueueShutdown,
    ) -> Result<Exit<(), QueueError>, MemoryError> {
        let no_work = |state: &State<T>| {
            state.closed && (matches!(mode, crate::QueueShutdown::Drain) || state.buffer.is_empty())
        };
        if no_work(
            &self
                .state
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        ) {
            return Ok(Exit::Success(()));
        }
        let reserved = self
            .state
            .shutdown
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let Some(reserved) = reserved else {
            if no_work(
                &self
                    .state
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner),
            ) {
                return Ok(Exit::Success(()));
            }
            return Err(MemoryError::Busy);
        };
        let mut guard = ShutdownGuard {
            state: &self.state.state,
            owner: &self.state.shutdown,
            resources: Some(Resources {
                scratch: reserved.scratch,
                cleanup: Some(reserved.cleanup),
            }),
            spare: reserved.spare,
            retain: true,
        };
        let Some(resources) = guard.resources.as_mut() else {
            return Err(MemoryError::ConstructionUnbound);
        };
        let mut state = self
            .state
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if no_work(&state) {
            drop(state);
            return Ok(Exit::Success(()));
        }
        state.closed = true;
        if matches!(mode, crate::QueueShutdown::Discard) {
            while let Some(item) = state.buffer.pop_front() {
                resources.scratch.get_mut().discard.push_reserved(item);
            }
        }
        while let Some(offer) = state.offers.pop_front() {
            let outcome = if offer.probe.is_requested() {
                Exit::Interrupted
            } else {
                Exit::Fail(QueueError::Shutdown)
            };
            fail_offer(offer, resources.scratch.get_mut(), outcome);
        }
        while let Some(taker) = state.takers.pop_front() {
            let outcome = if taker.probe.is_requested() {
                Exit::Interrupted
            } else {
                Exit::Fail(QueueError::Shutdown)
            };
            complete_taker(taker, resources.scratch.get_mut(), outcome);
        }
        let remaining = !state.buffer.is_empty();
        drop(state);
        let outcome = resources.finish(Exit::Success(()));
        guard.retain = remaining;
        Ok(outcome)
    }
}

#[cfg(test)]
/// Tests panic capture and diagnostic exhaustion during deferred cleanup.
mod drain_panic_tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::task::{Context, Wake, Waker};

    /// Wake fixture that records delivery and panics.
    struct PanickingWake(/** Shared count of wake attempts. */ Arc<AtomicUsize>);
    impl Wake for PanickingWake {
        /// Records attempted delivery before raising the test panic.
        fn wake(self: Arc<Self>) {
            self.0.fetch_add(1, Ordering::SeqCst);
            std::panic::resume_unwind(Box::new("queue wake panic"));
        }
    }
    /// Payload fixture that records destruction and panics.
    struct PanickingItem(/** Shared count of destructor executions. */ Arc<AtomicUsize>);
    impl Drop for PanickingItem {
        /// Records retirement before raising the test panic.
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::SeqCst);
            std::panic::resume_unwind(Box::new("queue item drop panic"));
        }
    }

    #[test]
    /// Checks that diagnostic exhaustion does not skip remaining actions.
    fn change_drain_without_diagnostic_runs_remaining_actions_and_marks_exhaustion()
    -> Result<(), MemoryError> {
        let region = RegionId(0);
        let bytes = Bytes::new(256 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = MemoryPlan::new(bytes, &partitions)?
            .metadata(region)?
            .prepare()?;
        let mut scratch = Scratch::<u8> {
            notify: FixedVector::prepare(memory.allocator(region)?, 1)?,
            discard: FixedVector::prepare(memory.allocator(region)?, 1)?,
            panics: FixedVector::prepare(memory.allocator(region)?, 1)?,
            defects: FixedVector::prepare(memory.allocator(region)?, 1)?,
            diagnostics_exhausted: false,
        };
        let actions = AtomicUsize::new(0);
        let mut drain = ChangeDrain {
            scratch: &mut scratch,
            active: false,
        };
        drain.capture(|| std::panic::resume_unwind(Box::new("missing diagnostic callback panic")));
        drain.capture(|| {
            actions.fetch_add(1, Ordering::SeqCst);
        });
        drop(drain);
        assert_eq!(actions.load(Ordering::SeqCst), 1);
        assert!(scratch.diagnostics_exhausted);
        assert!(scratch.defects.is_empty());
        assert!(scratch.panics.is_empty());
        assert!(scratch.notify.is_empty());
        assert!(scratch.discard.is_empty());
        Ok(())
    }

    #[test]
    /// Checks that wake and payload destruction panics are captured independently.
    fn notification_wake_and_final_item_drop_panics_are_captured_independently()
    -> Result<(), MemoryError> {
        let region = RegionId(0);
        let bytes = Bytes::new(256 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = MemoryPlan::new(bytes, &partitions)?
            .metadata(region)?
            .prepare()?;
        let panics = crate::PreparedPanicPool::prepare(
            &memory,
            region,
            crate::PreparedPanicConfig {
                slots: 3,
                bytes_per_message: Bytes::new(64),
                overflow: crate::PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let payloads = memory.slots(region, 1, |_| Ok(MaybeUninit::<PanickingItem>::uninit()))?;
        let controls = memory.slots(region, 1, |_| {
            Ok(Control {
                outcome: Mutex::new(None::<Exit<PreparedQueueItem<PanickingItem>, QueueError>>),
                changed: prepared_notification::Event::prepare(&memory, region, 1)?,
            })
        })?;
        let wakes = Arc::new(AtomicUsize::new(0));
        let drops = Arc::new(AtomicUsize::new(0));
        let payload = payloads.checkout()?;
        let control = ControlOwner::new(controls.checkout()?.share());
        control.set(Exit::Success(PreparedQueueItem::new(
            payload,
            PanickingItem(Arc::clone(&drops)),
        )));
        let listener = control.control().changed.listen()?;
        let notify_waker = Waker::from(Arc::new(PanickingWake(Arc::clone(&wakes))));
        assert!(listener.poll(&Context::from_waker(&notify_waker)).is_pending());
        let mut scratch = Scratch {
            notify: FixedVector::prepare(memory.allocator(region)?, 1)?,
            discard: FixedVector::prepare(memory.allocator(region)?, 1)?,
            panics: FixedVector::prepare(memory.allocator(region)?, 3)?,
            defects: FixedVector::prepare(memory.allocator(region)?, 3)?,
            diagnostics_exhausted: false,
        };
        for _ in 0..3 {
            scratch.panics.push_reserved(panics.try_reserve()?);
        }
        scratch
            .notify
            .push_reserved(Notify::Take(control, Probe::Uncancelled));
        ChangeDrain {
            scratch: &mut scratch,
            active: true,
        }
        .run();
        assert_eq!(wakes.load(Ordering::SeqCst), 1);
        assert_eq!(drops.load(Ordering::SeqCst), 1);
        assert_eq!(scratch.defects.len(), 2);
        assert_eq!(
            scratch
                .defects
                .as_slice()
                .first()
                .map(crate::Defect::message),
            Some("queue wake panic")
        );
        assert_eq!(
            scratch
                .defects
                .as_slice()
                .get(1)
                .map(crate::Defect::message),
            Some("queue item drop panic")
        );
        assert!(scratch.notify.is_empty());
        assert_eq!(controls.active(), 0);
        assert_eq!(payloads.active(), 0);
        Ok(())
    }
}
