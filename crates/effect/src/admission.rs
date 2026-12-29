//! Admission limits and permits shared by runtime-neutral providers.

use crate::internal::destruction::MetadataLock;
use crate::internal::notification::notify_all;
use crate::memory::{
    Bytes, FramePool, FrameReservation, MemoryError, PreparedMemory, RegionId, RegionalOwner,
    SharedFrameValue, prepared_notification,
};
use event_listener::Event;
use std::alloc::{Global, Layout};
use std::future::poll_fn;
use std::num::NonZeroUsize;
use std::sync::Arc;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// Explicit resource bounds for admission.
pub enum AdmissionCapacity {
    /// No explicit capacity bound is imposed.
    Unbounded,
    /// The supplied positive capacity bound is enforced. Contains `NonZeroUsize`.
    Bounded(NonZeroUsize),
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// A typed reason a provider rejected new work before taking ownership.
pub enum AdmissionError {
    /// The provider has closed admission for new work.
    Closed,
    /// The configured capacity has been reached.
    Full,
    /// A bounded counter or arithmetic operation overflowed.
    Overflow,
}
/// Typed state used by admission.
struct State {
    closed: bool,
    active: usize,
    drivers: usize,
}
/// Typed inner used by admission.
struct Inner {
    state: MetadataLock<State>,
    capacity: AdmissionCapacity,
    changed: DrainNotification,
}

enum DrainNotification {
    Ordinary(Event),
    Regional(prepared_notification::Event),
}

impl Inner {
    const fn new(capacity: AdmissionCapacity, changed: DrainNotification) -> Self {
        Self {
            state: MetadataLock::new(State {
                closed: false,
                active: 0,
                drivers: 0,
            }),
            capacity,
            changed,
        }
    }

    fn notify_drained(&self) {
        match &self.changed {
            DrainNotification::Ordinary(changed) => notify_all(changed),
            DrainNotification::Regional(changed) => changed.notify_all(),
        }
    }
}

enum AdmissionOwner {
    Ordinary(RegionalOwner<Inner, Global>),
    Regional(SharedFrameValue<Inner>),
}

impl AdmissionOwner {
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(inner) => inner.try_clone().map(Self::Ordinary),
            Self::Regional(inner) => inner.try_clone().map(Self::Regional),
        }
    }
}

impl std::ops::Deref for AdmissionOwner {
    type Target = Inner;

    fn deref(&self) -> &Inner {
        match self {
            Self::Ordinary(inner) => inner,
            Self::Regional(inner) => inner.value(),
        }
    }
}

/// Shared admission state that bounds accepted tasks or jobs and tracks their settlement.
pub struct ProviderAdmission {
    inner: AdmissionOwner,
}

/// Caller-owned admission storage reserved before the provider's runtime
/// capacity has been selected.
pub struct PreparedProviderAdmission {
    record: FrameReservation<'static, Inner>,
    changed: prepared_notification::Event,
}

impl PreparedProviderAdmission {
    #[must_use]
    /// Initialize the reserved admission state with the selected runtime capacity.
    pub fn initialize(self, capacity: AdmissionCapacity) -> ProviderAdmission {
        ProviderAdmission {
            inner: AdmissionOwner::Regional(self.record.initialize_shared(Inner::new(
                capacity,
                DrainNotification::Regional(self.changed),
            ))),
        }
    }
}
/// The owned reservation for one accepted provider operation.
pub struct AdmissionPermit {
    inner: Option<(AdmissionOwner, AdmissionOwner)>,
}
/// A shutdown handle that waits until accepted provider work has settled.
pub struct ProviderDrain {
    inner: AdmissionOwner,
}
impl ProviderAdmission {
    /// Retain this admission before constructing or publishing another provider.
    ///
    /// # Errors
    /// Returns the owner-retention error if another admission handle cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            inner: self.inner.try_clone()?,
        })
    }

    #[must_use]
    /// Construct a `ProviderAdmission` from its required inputs and explicit policies.
    ///
    /// # Parameters
    /// - `capacity` (`AdmissionCapacity`): The caller-supplied capacity bound.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(capacity: AdmissionCapacity) -> Self {
        Self::try_new(capacity).unwrap_or_else(|_| {
            std::alloc::handle_alloc_error(RegionalOwner::<Inner, Global>::layout())
        })
    }

    /// Admit an ordinary provider header before starting the provider.
    ///
    /// # Errors
    /// Returns `BackingAllocationFailed` if allocating the ordinary provider header fails.
    pub fn try_new(capacity: AdmissionCapacity) -> Result<Self, MemoryError> {
        let inner = RegionalOwner::try_new_in(
            Inner::new(capacity, DrainNotification::Ordinary(Event::new())),
            Global,
        )
        .map_err(|_| MemoryError::BackingAllocationFailed)?;
        Ok(Self {
            inner: AdmissionOwner::Ordinary(inner),
        })
    }

    /// Checked regional storage demand for `ProviderAdmission::prepare` or `ProviderAdmission::reserve`
    /// with `drain_observers` shutdown listeners, excluding allocator headers and padding.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the admission frame or drain-listener backing cannot be sized.
    pub fn storage_bytes(drain_observers: usize) -> Result<Bytes, MemoryError> {
        FramePool::storage_bytes(1, Layout::new::<Inner>())?.checked_add(
            prepared_notification::Event::storage_bytes(drain_observers)?,
        )
    }

    /// Prepare the admission owner and a bounded set of shutdown observers in
    /// the selected region. Use `ProviderDrain::wait` for those observers.
    ///
    /// # Errors
    /// Returns the selected region's frame or notification-storage error if preparation fails.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: AdmissionCapacity,
        drain_observers: usize,
    ) -> Result<Self, MemoryError> {
        Ok(Self::reserve(memory, region, drain_observers)?.initialize(capacity))
    }

    /// Reserve admission and drain backing before parsing provider limits.
    ///
    /// # Errors
    /// Returns a regional allocation, layout, frame-reservation, or notification-storage error
    /// if the admission header and drain observers cannot be reserved.
    pub fn reserve(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        drain_observers: usize,
    ) -> Result<PreparedProviderAdmission, MemoryError> {
        let records = memory.frames(region, 1, Layout::new::<Inner>())?;
        let record = records.reserve()?;
        let changed = prepared_notification::Event::prepare(memory, region, drain_observers)?;
        Ok(PreparedProviderAdmission { record, changed })
    }
    /// Report whether this provider still accepts submissions.
    #[must_use]
    pub fn is_open(&self) -> bool {
        !self.inner.state.lock().closed
    }
    /// Reserve capacity before transferring ownership of a task or job.
    ///
    /// # Returns
    /// Type: `Result<AdmissionPermit, AdmissionError>`.
    ///
    /// # Errors
    /// Returns `Closed` after shutdown, `Full` at the configured active limit, or
    /// `Overflow` if accounting or the two required owner retains cannot be admitted.
    pub fn admit(&self) -> Result<AdmissionPermit, AdmissionError> {
        let mut state = self.inner.state.lock();
        if state.closed {
            return Err(AdmissionError::Closed);
        }
        if let AdmissionCapacity::Bounded(limit) = self.inner.capacity
            && state.active == limit.get()
        {
            return Err(AdmissionError::Full);
        }
        let active = state
            .active
            .checked_add(NonZeroUsize::MIN.get())
            .ok_or(AdmissionError::Overflow)?;
        let drivers = state
            .drivers
            .checked_add(NonZeroUsize::MIN.get())
            .ok_or(AdmissionError::Overflow)?;
        let driver = self
            .inner
            .try_clone()
            .map_err(|_| AdmissionError::Overflow)?;
        let permit = self
            .inner
            .try_clone()
            .map_err(|_| AdmissionError::Overflow)?;
        state.active = active;
        state.drivers = drivers;
        Ok(AdmissionPermit {
            inner: Some((driver, permit)),
        })
    }
    #[must_use]
    /// Count provider operations admitted and not yet settled.
    ///
    /// # Returns
    /// Type: `usize`.
    pub fn active(&self) -> usize {
        self.inner.state.lock().active
    }
    /// Close admission after retaining a drain for work already accepted.
    /// Refusal leaves admission open and permits a later attempt.
    ///
    /// # Errors
    /// Returns an owner-retention error before closing admission if the drain
    /// handle cannot be retained. Admission remains open on refusal.
    pub fn stop(&self) -> Result<ProviderDrain, MemoryError> {
        self.try_stop()
    }

    /// Close admission by moving an already retained owner into its drain.
    /// Callers can check retention before publishing a close operation.
    #[must_use]
    pub fn stop_owned(self) -> ProviderDrain {
        self.inner.state.lock().closed = true;
        ProviderDrain { inner: self.inner }
    }

    /// Close admission and retain the drain owner through a checked alias.
    ///
    /// # Errors
    /// Returns an owner-retention error before closing admission if the drain
    /// handle cannot be retained. Admission remains open on refusal.
    pub fn try_stop(&self) -> Result<ProviderDrain, MemoryError> {
        let inner = self.inner.try_clone()?;
        inner.state.lock().closed = true;
        Ok(ProviderDrain { inner })
    }
}
impl Drop for AdmissionPermit {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if let Some((inner, _permit)) = self.inner.take() {
            let drained = {
                let mut state = inner.state.lock();
                state.active -= NonZeroUsize::MIN.get();
                state.drivers -= NonZeroUsize::MIN.get();
                state.closed && state.drivers == 0
            };
            if drained {
                inner.notify_drained();
            }
        }
    }
}
impl ProviderDrain {
    /// Wait through provider settlement using the selected shutdown-observer
    /// bank. Refusal leaves provider admission closed and permits a retry.
    ///
    /// # Errors
    /// Returns the regional listener-reservation error if work is still active
    /// and a shutdown observer cannot be admitted. Admission remains closed.
    pub async fn wait(self) -> Result<(), MemoryError> {
        let changed = match &self.inner.changed {
            DrainNotification::Ordinary(changed) => {
                self.wait_ordinary(changed).await;
                return Ok(());
            }
            DrainNotification::Regional(changed) => changed,
        };
        if self.is_drained() {
            return Ok(());
        }
        let listener = match changed.listen() {
            Ok(listener) => listener,
            Err(_) if self.is_drained() => return Ok(()),
            Err(error) => return Err(error),
        };
        while !self.is_drained() {
            poll_fn(|context| listener.poll(context)).await;
            listener.reset();
        }
        Ok(())
    }

    async fn wait_ordinary(&self, changed: &Event) {
        loop {
            if self.is_drained() {
                return;
            }
            event_listener::listener!(changed => listener);
            if self.is_drained() {
                return;
            }
            listener.await;
        }
    }

    fn is_drained(&self) -> bool {
        self.inner.state.lock().drivers == 0
    }
}

/// Shares the single provider capacity permit between a task and its body.
#[derive(Clone)]
pub struct Settlement(Arc<MetadataLock<Option<CapacityPermit>>>);

impl Default for Settlement {
    fn default() -> Self {
        Self(Arc::new(MetadataLock::new(None)))
    }
}

impl Settlement {
    pub(crate) fn set_permit(&self, permit: CapacityPermit) {
        let previous = self.0.lock().replace(permit);
        debug_assert!(
            previous.is_none(),
            "a scheduled task accepts a single provider permit"
        );
    }

    pub(crate) fn release(&self) {
        let permit = self.0.lock().take();
        drop(permit);
    }
}
impl From<AdmissionError> for crate::Defect {
    ///
    /// # Parameters
    /// - `error` (`AdmissionError`): Expected or provider error preserved in the returned outcome.
    ///
    /// # Returns
    /// Type: `Self`.
    fn from(error: AdmissionError) -> Self {
        Self::from(match error {
            AdmissionError::Closed => crate::LibraryDefect::ProviderClosed,
            AdmissionError::Full => crate::LibraryDefect::ProviderCapacityFull,
            AdmissionError::Overflow => crate::LibraryDefect::ProviderCountOverflow,
        })
    }
}

/// Typed capacity permit used by admission.
pub struct CapacityPermit(Option<AdmissionOwner>);
/// Typed driver permit used by admission.
struct DriverPermit(Option<AdmissionOwner>);
impl Drop for CapacityPermit {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if let Some(inner) = self.0.take() {
            inner.state.lock().active -= NonZeroUsize::MIN.get();
        }
    }
}
impl Drop for DriverPermit {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if let Some(inner) = self.0.take() {
            let drained = {
                let mut state = inner.state.lock();
                state.drivers -= NonZeroUsize::MIN.get();
                state.closed && state.drivers == usize::default()
            };
            if drained {
                inner.notify_drained();
            }
        }
    }
}
/// A scheduled task paired with its admission permit until completion or driver loss.
pub struct AdmittedTask {
    task: Option<crate::ScheduledTask>,
    driver: DriverPermit,
}
/// A synchronous job paired with its admission permit until completion or driver loss.
pub struct AdmittedJob {
    job: Option<crate::ScheduledJob>,
    driver: DriverPermit,
    diagnostics: crate::Diagnostics,
}
impl AdmissionPermit {
    ///
    /// # Returns
    /// Type: `(CapacityPermit, DriverPermit)`.
    /// Returns `(CapacityPermit, DriverPermit)`.
    fn split(mut self) -> (CapacityPermit, DriverPermit) {
        match self.inner.take() {
            Some((driver, permit)) => (CapacityPermit(Some(permit)), DriverPermit(Some(driver))),
            None => (CapacityPermit(None), DriverPermit(None)),
        }
    }
    #[must_use]
    /// Pair a scheduled task with this admission permit until settlement.
    ///
    /// # Parameters
    /// - `task` (`crate::ScheduledTask`): The task supplied to this operation.
    ///
    /// # Returns
    /// Type: `AdmittedTask`.
    pub fn task(self, task: crate::ScheduledTask) -> AdmittedTask {
        let (capacity, driver) = self.split();
        AdmittedTask {
            task: Some(task.with_permit(capacity)),
            driver,
        }
    }
    #[must_use]
    /// Pair a synchronous job with this admission permit until settlement.
    ///
    /// # Parameters
    /// - `job` (`crate::ScheduledJob`): Owned synchronous callback transferred to a provider.
    /// - `diagnostics` (`crate::Diagnostics`): Separate sink for instrumentation or provider failures.
    ///
    /// # Returns
    /// Type: `AdmittedJob`.
    pub fn job(self, job: crate::ScheduledJob, diagnostics: crate::Diagnostics) -> AdmittedJob {
        let (capacity, driver) = self.split();
        AdmittedJob {
            job: Some(job.with_permit(capacity)),
            driver,
            diagnostics,
        }
    }
}
impl std::future::Future for AdmittedTask {
    /// Type alias for output in admission.
    type Output = ();
    ///
    /// # Parameters
    /// - `cx` (`&mut std::task::Context<'_>`): Rust task context used to register the current waker.
    ///
    /// # Returns
    /// Type: `std::task::Poll<()>`.
    /// Returns `std::task::Poll<()>`.
    fn poll(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<()> {
        let this = self.get_mut();
        let result = this
            .task
            .as_mut()
            .map_or(std::task::Poll::Ready(()), |task| {
                std::pin::Pin::new(task).poll(cx)
            });
        if result.is_ready() {
            drop(this.task.take());
            this.driver = DriverPermit(None);
        }
        result
    }
}
impl Drop for AdmittedTask {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if let Err(payload) =
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(self.task.take())))
        {
            crate::defect::retire_panic_payload(payload);
        }
        self.driver = DriverPermit(None);
    }
}
impl AdmittedJob {
    /// Execute or describe one run using the supplied environment and inputs.
    ///
    /// # Returns
    /// Type: `()`.
    pub fn run(mut self) {
        if let Some(job) = self.job.take()
            && let Err(defect) = job.run()
        {
            self.diagnostics.record(defect);
        }
        self.driver = DriverPermit(None);
    }
}
impl Drop for AdmittedJob {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        drop(self.job.take());
        self.driver = DriverPermit(None);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::telemetry::counted_test_allocations;
    use std::future::Future;
    use std::pin::pin;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::task::{Context, Poll, Wake, Waker};

    struct WakeCount(AtomicUsize);
    impl Wake for WakeCount {
        fn wake(self: Arc<Self>) {
            self.0.fetch_add(1, Ordering::SeqCst);
        }
    }

    #[test]
    fn regional_drain_refuses_and_reuses_an_observer_without_allocating() -> Result<(), MemoryError>
    {
        use crate::memory::{Bytes, MemoryPlan, Partition};

        let region = RegionId::named("provider-drain-test");
        let capacity = Bytes::new(32 * 1024);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .prepare()?;
        let admission =
            ProviderAdmission::prepare(&memory, region, AdmissionCapacity::Unbounded, 1)?;
        let _memory = memory.seal();
        let accepted = admission.admit().map_err(|_| MemoryError::NoSlot)?;
        let wake_count = Arc::new(WakeCount(AtomicUsize::new(0)));
        let waker = Waker::from(Arc::clone(&wake_count));
        let mut context = Context::from_waker(&waker);

        let (result, allocations) = counted_test_allocations(|| -> Result<(), MemoryError> {
            {
                let mut first = pin!(admission.try_stop().map_err(|_| MemoryError::Closed)?.wait());
                let mut second = pin!(admission.try_stop().map_err(|_| MemoryError::Closed)?.wait());
                assert!(first.as_mut().poll(&mut context).is_pending());
                assert_eq!(
                    second.as_mut().poll(&mut context),
                    Poll::Ready(Err(MemoryError::NoSlot))
                );
            }
            let mut retry = pin!(admission.try_stop().map_err(|_| MemoryError::Closed)?.wait());
            assert!(retry.as_mut().poll(&mut context).is_pending());
            admission.inner.notify_drained();
            assert!(retry.as_mut().poll(&mut context).is_pending());
            drop(accepted);
            assert_eq!(wake_count.0.load(Ordering::SeqCst), 2);
            assert_eq!(retry.as_mut().poll(&mut context), Poll::Ready(Ok(())));
            Ok(())
        });
        result?;
        assert_eq!(allocations, 0);
        Ok(())
    }

    #[test]
    fn task_settlement_and_idle_drain_need_no_new_allocations() -> Result<(), AdmissionError> {
        let capacity = NonZeroUsize::MIN.saturating_add(1);
        let admission = ProviderAdmission::new(AdmissionCapacity::Bounded(capacity));
        let (first, allocations) = counted_test_allocations(|| admission.admit());
        assert_eq!(allocations, 0);
        let (permit, driver) = first?.split();
        let unconsumed = admission.admit()?;
        let settlement = Settlement::default();
        let ((), allocations) = counted_test_allocations(|| settlement.set_permit(permit));
        assert_eq!(allocations, 0);

        let wake_count = Arc::new(WakeCount(AtomicUsize::new(0)));
        let waker = Waker::from(Arc::clone(&wake_count));
        let mut context = Context::from_waker(&waker);
        let mut drain = pin!(
            admission
                .stop()
                .map_err(|_| AdmissionError::Overflow)?
                .wait()
        );
        assert!(drain.as_mut().poll(&mut context).is_pending());
        settlement.release();
        drop(unconsumed);
        assert_eq!(admission.active(), 0);
        assert_eq!(wake_count.0.load(Ordering::SeqCst), 0);
        assert!(drain.as_mut().poll(&mut context).is_pending());
        drop(driver);
        assert_eq!(wake_count.0.load(Ordering::SeqCst), 1);
        assert_eq!(drain.as_mut().poll(&mut context), Poll::Ready(Ok(())));

        let mut idle = pin!(
            admission
                .stop()
                .map_err(|_| AdmissionError::Overflow)?
                .wait()
        );
        let (outcome, allocations) = counted_test_allocations(|| idle.as_mut().poll(&mut context));
        assert_eq!(outcome, Poll::Ready(Ok(())));
        assert_eq!(allocations, 0);
        Ok(())
    }
}
