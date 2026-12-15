//! Startup request controls and physically admitted native channels.
use crate::body::BodySignal;
use crate::endpoint::PipelineRun;
use crate::host::{NativeOutputState, NativeResponse, NativeSelection};
use crate::prepared_request_storage::{Pool, Vacancy};
use crate::{PreparedRequestControlCapacity, Request, RoutingRequest};
use axum::body::Body;
use effect::memory::{
    Admission, AdmissionBundle, Bytes, CapacityUnit, FixedVector, FramePool, MemoryError,
    MetadataLock, PreparedMemory, RegionAllocator, RegionId, RegionalOwner, SharedFrameValue,
    SharedSlot, SlotLease, SlotPool, WeakFrameValue,
};
use effect::{
    NativeContext, PreparedOneshotPool, PreparedReceiver, PreparedSender, PreparedWatchPool,
    PreparedWatchPublication, PreparedWatchReceiver, PreparedWatchSender,
};
use std::mem::ManuallyDrop;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Mutex, MutexGuard};

#[derive(Default)]
/// Body signal and count of live aliases sharing its lifetime.
struct SignalState {
    /// Count of state handles retaining the signal.
    handles: usize,
    /// Current completion signal; the final handle removes it.
    signal: Option<BodySignal>,
}
impl SignalState {
    /// Count a new handle after it retains the request control.
    const fn acquire(&mut self) {
        // Every handle already retained its own control Arc; its checked
        // reference-count limit is reached before this private count can wrap.
        self.handles += 1;
    }
    /// Release a handle and transfer the signal out on the final release.
    const fn release(&mut self) -> Option<BodySignal> {
        self.handles -= 1;
        if self.handles == 0 {
            self.signal.take()
        } else {
            None
        }
    }
}

#[derive(Default)]
/// Request copy and alias count kept inside the outer control slot.
struct RequestShadowState {
    /// Number of handles entitled to inspect or replace the request.
    handles: usize,
    /// Request copy shared by the live shadow handles.
    request: Option<Request>,
}
/// A shadow Request and every clone retain the actual outer control record.
pub struct RequestShadow<E: Send + 'static, R: Send + Sync + 'static>(
    /// Outer request-control owner retaining the shadow allocation.
    RequestControlRef<E, R>,
);
impl<E: Send + 'static, R: Send + Sync + 'static> RequestShadow<E, R> {
    /// Retain the control and count another alias in the same shadow state.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        let owner = self.0.try_clone()?;
        // Each handle already owns a regional control loan, whose checked limit is
        // reached before the number of shadow handles can overflow.
        owner
            .control
            .record
            .request_shadow
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .handles += 1;
        Ok(Self(owner))
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for RequestShadow<E, R> {
    /// Remove the request when the last alias leaves and drop it outside the lock.
    fn drop(&mut self) {
        let request = {
            let mut state = self
                .0
                .control
                .record
                .request_shadow
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.handles -= 1;
            if state.handles == 0 {
                state.request.take()
            } else {
                None
            }
        };
        drop(request);
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> RequestShadow<E, R> {
    /// Borrow the current request for the duration of the callback under the shadow lock.
    pub(crate) fn with<T>(&self, access: impl FnOnce(&Request) -> T) -> Option<T> {
        let state = self
            .0
            .control
            .record
            .request_shadow
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.request.as_ref().map(access)
    }
    #[allow(clippy::result_large_err)] // Preserve the actual request on invariant failure.
    /// Replace the current request, dropping its predecessor outside the lock.
    pub(crate) fn replace(&self, request: Request) -> Result<(), Request> {
        let previous = {
            let mut state = self
                .0
                .control
                .record
                .request_shadow
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.request.is_none() {
                return Err(request);
            }
            state.request.replace(request)
        };
        drop(previous);
        Ok(())
    }
}
/// One-shot context publishers for route execution and selected-environment execution.
pub struct GateSenders {
    /// Publish the context that releases the routed request program.
    pub start: PreparedSender<NativeContext>,
    /// Publish the context that releases selected-environment work.
    pub selection: PreparedSender<NativeContext>,
}
/// Reusable outer request record containing routing, response, and observation state.
struct Record<E: Send + 'static, R: Send + Sync + 'static> {
    /// Whether prepared request control was configured at startup.
    configured: bool,
    /// Request admission quota held until the request resources retire.
    quota: Mutex<Option<AdmissionBundle<'static, 1>>>,
    /// Active queue claim held until the last response producer retires.
    queue_permit: Mutex<Option<effect::PreparedSemaphorePermit>>,
    /// Count of live request-control loans excluding registry reuse until retirement.
    loans: AtomicUsize,
    /// Number of live output producers, separate from diagnostic control aliases.
    producers: Mutex<usize>,
    /// Native response handoff state protected independently of routing.
    output: Mutex<NativeOutputState<E, R>>,
    // A Fiber is an outcome/cancellation handle; the running task remains in
    // the existing scope. The slot never stores a RequestControlRef itself.
    /// Outcome and cancellation handle for the scoped inner driver.
    inner_driver: Mutex<Option<effect::Fiber<(), E>>>,
    /// One-shot routing request awaiting handoff to the dispatcher.
    routing: Mutex<Option<RoutingRequest>>,
    /// Outer response-body completion state.
    body_signal: Mutex<SignalState>,
    /// Shared request copy and its live shadow aliases.
    request_shadow: Mutex<RequestShadowState>,
    /// Admitted start and environment-selection publication handles.
    gates: Mutex<Option<GateSenders>>,
    /// One-shot receiver for the routed program's start context.
    start: Mutex<Option<PreparedReceiver<NativeContext>>>,
    /// One-shot receiver for the selected-environment context.
    selection: Mutex<Option<PreparedReceiver<NativeContext>>>,
    /// Pool backing the native response handoff channel.
    responses: PreparedOneshotPool<NativeResponse<E, R>>,
    /// Pool backing the request execution context channels.
    contexts: PreparedOneshotPool<NativeContext>,
    /// Startup pool for inner runs, when configured.
    inner: Option<InnerPool<E, R>>,
    /// Preadmitted reservation available for the first inner run.
    first_inner: Mutex<Option<InnerReservation<E, R>>>,
    /// Pool for request-classification publications, when configured.
    pub(crate) classification: Option<PreparedWatchPool<Option<Request>>>,
    /// Pool for selected request and environment publications.
    pub(crate) selection_watch: Option<PreparedWatchPool<Option<NativeSelection<R>>>>,
    /// Classification and selection receivers awaiting transfer to observers.
    watches: Mutex<Option<WatchPairs<R>>>,
    /// Publisher for the admitted classification watch.
    classification_sender: Mutex<Option<PreparedWatchSender<Option<Request>>>>,
    /// Publisher for the admitted selected-environment watch.
    selection_sender: Mutex<Option<PreparedWatchSender<Option<NativeSelection<R>>>>>,
    /// Initial classification publication reserved before producers are started.
    classification_first: Mutex<Option<PreparedWatchPublication<Option<Request>>>>,
    /// Initial selection publication reserved before producers are started.
    selection_first: Mutex<Option<PreparedWatchPublication<Option<NativeSelection<R>>>>>,
    /// Number of live producers entitled to reserve classification publications.
    classification_producers: Mutex<usize>,
    /// Number of live producers entitled to reserve selection publications.
    selection_producers: Mutex<usize>,
}
/// Request classification and environment-selection observers owned by one request control.
pub struct WatchPairs<R: Send + Sync + 'static> {
    /// Receive the matched request snapshot after native route classification.
    pub classification: PreparedWatchReceiver<Option<Request>>,
    /// Receive the selected request and environment once selection is published.
    pub selection: PreparedWatchReceiver<Option<NativeSelection<R>>>,
}
/// Retained request-control authority to reserve classification publications.
pub struct ClassificationProducer<E: Send + 'static, R: Send + Sync + 'static>(
    /// Request control retaining the classification watch and its first publication.
    RequestControlRef<E, R>,
);
/// Retained request-control authority to reserve environment-selection publications.
pub struct SelectionProducer<E: Send + 'static, R: Send + Sync + 'static>(
    /// Request control retaining the selection watch and its first publication.
    RequestControlRef<E, R>,
);
/// One preadmitted classification publication retaining its request control.
pub struct ClassificationPublication<E: Send + 'static, R: Send + Sync + 'static>(
    /// Reserved write into the classification watch.
    PreparedWatchPublication<Option<Request>>,
    /// Root owner held through classification publication.
    RequestControlRef<E, R>,
);
/// One preadmitted selected-environment publication retaining its request control.
pub struct SelectionPublication<E: Send + 'static, R: Send + Sync + 'static>(
    /// Reserved write into the selection watch.
    PreparedWatchPublication<Option<NativeSelection<R>>>,
    /// Root owner held through environment-selection publication.
    RequestControlRef<E, R>,
);
/// Reusable slot backing the response channel and continuations of an inner run.
struct InnerRecord<E: Send + 'static, R: Send + Sync + 'static> {
    /// Independently guarded continuation cells for nested reply handoffs.
    continuations: [Mutex<ContinuationCell<E, R>>; 2],
    /// Number of live producers for the inner response channel.
    producers: Mutex<usize>,
    /// One-shot native response sender awaiting transfer.
    sender: Mutex<Option<PreparedSender<http::Response<Body>>>>,
    /// Prepared channel pool for the inner response.
    channel: PreparedOneshotPool<http::Response<Body>>,
    /// Preadmitted observation of outer body completion.
    outer_wait: Mutex<Option<crate::body::BodySignalWait>>,
    /// Prepared reply-body slots available to this inner run.
    body_vacancies: Mutex<[Option<crate::prepared_body_completion::ReplyBodyVacancy<E>>; 2]>,
    /// Inner response-body completion state.
    body_signal: Mutex<SignalState>,
    /// Vacant prepared pipeline storage reserved before execution.
    pipeline: Mutex<Option<Vacancy<PipelineRun<E, R>>>>,
}
/// One prepared reply continuation and the owners keeping it live.
struct ContinuationCell<E: Send + 'static, R: Send + Sync + 'static> {
    /// Number of strong continuation handles for this generation.
    owners: usize,
    /// Reuse counter checked by weak handles before they can acquire ownership.
    generation: usize,
    /// Reply delivery state held while strong handles remain.
    delivery: Option<crate::host::ReplyDelivery<E, R>>,
    /// Root request-control loan held while strong handles remain.
    root: Option<RequestControlRef<E, R>>,
}
/// Counted owner of a prepared inner request record stored in a regional `FramePool`.
struct InnerControl<E: Send + 'static, R: Send + Sync + 'static> {
    /// Checked-out physical slot containing the inner record; returned when the frame retires.
    record: SlotLease<'static, InnerRecord<E, R>>,
}
/// Regional counted strong handle to one `InnerControl`.
type InnerControlRef<E, R> = SharedFrameValue<InnerControl<E, R>>;
/// Generation-checked weak handle to one `InnerControl`.
type WeakInnerControlRef<E, R> = WeakFrameValue<InnerControl<E, R>>;
#[derive(Clone, Copy)]
/// Selects one of the two continuation cells on an inner control.
enum ContinuationIndex {
    /// First continuation cell in the control record.
    First,
    /// Second continuation cell in the control record.
    Second,
}
impl<E: Send + 'static, R: Send + Sync + 'static> InnerControl<E, R> {
    /// Find the lock for the selected continuation cell.
    fn continuation(&self, index: ContinuationIndex) -> &Mutex<ContinuationCell<E, R>> {
        let [first, second] = &self.record.continuations;
        match index {
            ContinuationIndex::First => first,
            ContinuationIndex::Second => second,
        }
    }
}
/// Live strong continuation retaining its regional inner frame and cell generation.
struct PreparedReplyContinuationLive<E: Send + 'static, R: Send + Sync + 'static> {
    /// Strong inner control owner retaining the continuation cell's backing storage.
    inner: InnerControlRef<E, R>,
    /// Cell containing this retained delivery.
    index: ContinuationIndex,
    /// Generation identifying the retained delivery within its cell.
    generation: usize,
}
/// Strong prepared continuation retaining its inner run and request-control owners.
/// Defers any `Clone` owner-limit refusal so infallible `Clone` never panics or aborts.
pub struct PreparedReplyContinuation<E: Send + 'static, R: Send + Sync + 'static>(
    Result<PreparedReplyContinuationLive<E, R>, MemoryError>,
);
/// Live weak continuation retaining a generation-checked weak frame handle.
struct WeakPreparedReplyContinuationLive<E: Send + 'static, R: Send + Sync + 'static> {
    /// Weak inner control owner that does not retain the backing slot.
    inner: WeakInnerControlRef<E, R>,
    /// Cell to inspect if the inner owner is still live.
    index: ContinuationIndex,
    /// Generation required to match before borrowing the delivery.
    generation: usize,
}
/// Weak continuation reference that avoids a cycle through request-owned callbacks.
pub struct WeakPreparedReplyContinuation<E: Send + 'static, R: Send + Sync + 'static>(
    Result<WeakPreparedReplyContinuationLive<E, R>, MemoryError>,
);
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for WeakPreparedReplyContinuation<E, R> {
    /// Clone the weak inner owner and retain the same generation check, recording refusal if saturated.
    fn clone(&self) -> Self {
        Self(match &self.0 {
            Ok(live) => live
                .inner
                .try_clone()
                .map(|inner| WeakPreparedReplyContinuationLive {
                    inner,
                    index: live.index,
                    generation: live.generation,
                }),
            Err(error) => Err(*error),
        })
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> PreparedReplyContinuation<E, R> {
    /// Fallibly retain another strong continuation owner.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        let live = self.0.as_ref().map_err(|error| *error)?;
        let inner = live.inner.try_clone()?;
        {
            let mut cell = inner
                .value()
                .continuation(live.index)
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            cell.owners += 1;
        }
        Ok(Self(Ok(PreparedReplyContinuationLive {
            inner,
            index: live.index,
            generation: live.generation,
        })))
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for PreparedReplyContinuation<E, R> {
    /// Retain the inner owner and increment the strong count, deferring any owner-limit refusal.
    fn clone(&self) -> Self {
        match self.try_clone() {
            Ok(cloned) => cloned,
            Err(error) => Self(Err(error)),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for PreparedReplyContinuationLive<E, R> {
    /// Retire delivery and root ownership on final release, outside the cell lock.
    fn drop(&mut self) {
        let retired = {
            let mut cell = self
                .inner
                .value()
                .continuation(self.index)
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            cell.owners -= 1;
            if cell.owners == 0 {
                Some((cell.delivery.take(), cell.root.take()))
            } else {
                None
            }
        };
        drop(retired);
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> PreparedReplyContinuation<E, R> {
    /// Make a weak reference that preserves the cell identity and generation.
    pub(crate) fn downgrade(&self) -> WeakPreparedReplyContinuation<E, R> {
        WeakPreparedReplyContinuation(match &self.0 {
            Ok(live) => live
                .inner
                .downgrade()
                .map(|inner| WeakPreparedReplyContinuationLive {
                    inner,
                    index: live.index,
                    generation: live.generation,
                }),
            Err(error) => Err(*error),
        })
    }
    /// Retain the current delivery if it is present, propagating owner-admission failure.
    pub(crate) fn delivery(
        &self,
    ) -> Result<Option<crate::host::ReplyDelivery<E, R>>, effect::memory::MemoryError> {
        let live = self.0.as_ref().map_err(|error| *error)?;
        live.inner
            .value()
            .continuation(live.index)
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .delivery
            .as_ref()
            .map(crate::host::ReplyDelivery::try_clone)
            .transpose()
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> WeakPreparedReplyContinuation<E, R> {
    /// Acquire a strong handle only while this specific generation has a live owner.
    pub(crate) fn upgrade(&self) -> Option<PreparedReplyContinuation<E, R>> {
        let live = match &self.0 {
            Ok(live) => live,
            Err(error) => return Some(PreparedReplyContinuation(Err(*error))),
        };
        let inner = live.inner.upgrade()?;
        {
            let mut cell = inner
                .value()
                .continuation(live.index)
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if cell.owners == 0 || cell.generation != live.generation {
                return None;
            }
            cell.owners += 1;
        }
        Some(PreparedReplyContinuation(Ok(
            PreparedReplyContinuationLive {
                inner,
                index: live.index,
                generation: live.generation,
            },
        )))
    }
}
/// Startup inner-control slots, regional frames, and separately reserved pipeline storage.
struct InnerPool<E: Send + 'static, R: Send + Sync + 'static> {
    /// Fixed slot pool backing reusable inner records.
    records: SlotPool<'static, InnerRecord<E, R>>,
    /// Fixed frame pool backing generation-safe strong/weak `InnerControl` handles.
    controls: FramePool<'static>,
    /// Pool that admits storage for the inner pipeline run.
    pipelines: Pool<PipelineRun<E, R>>,
}
/// Shared publisher for one inner response, tied to its request-control lifetime.
pub struct InnerProducer<E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared inner control containing the response sender and producer count.
    inner: InnerControlRef<E, R>,
    /// Outer request loan held by this response producer.
    root: RequestControlRef<E, R>,
}
/// Receiver for an inner native response retaining the corresponding prepared request control.
pub struct InnerReceiver<E: Send + 'static, R: Send + Sync + 'static> {
    /// One-shot observer of the inner response.
    receiver: PreparedReceiver<http::Response<Body>>,
    /// Inner control retained until observation completes or is abandoned.
    _inner: InnerControlRef<E, R>,
    /// Outer request loan retained by the receiver.
    _root: RequestControlRef<E, R>,
}
/// Holds the inner physical record independently of producer authority.
pub struct InnerBodyState<E: Send + 'static, R: Send + Sync + 'static> {
    /// Inner control containing the observed body outcome.
    inner: InnerControlRef<E, R>,
    /// Outer request loan held independently of producer authority.
    root: RequestControlRef<E, R>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> InnerBodyState<E, R> {
    /// Retain both controls and count another inner body-state observer.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        let inner = self.inner.try_clone()?;
        let root = self.root.try_clone()?;
        inner
            .value()
            .record
            .body_signal
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .acquire();
        Ok(Self { inner, root })
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for InnerBodyState<E, R> {
    /// Release the signal outside the lock when the last inner observer retires.
    fn drop(&mut self) {
        let signal = self
            .inner
            .value()
            .record
            .body_signal
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .release();
        drop(signal);
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> InnerBodyState<E, R> {
    /// Access the lock guarding inner body completion and observer count.
    fn state(&self) -> &Mutex<SignalState> {
        &self.inner.value().record.body_signal
    }
    /// Test whether the inner body signal has been installed.
    pub(crate) fn is_none(&self) -> bool {
        self.state()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .signal
            .is_none()
    }
    /// Read the published inner body outcome, treating absent state as open.
    pub(crate) fn outcome(&self) -> crate::BodyOutcome {
        self.state()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .signal
            .as_ref()
            .map_or(crate::BodyOutcome::Open, BodySignal::outcome)
    }
    /// Install an inner body signal and release any predecessor outside the lock.
    pub(crate) fn replace(&self, value: BodySignal) {
        let old = self
            .state()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .signal
            .replace(value);
        drop(old);
    }
}
/// Holds the outer request control independently of response-producer authority.
pub struct OuterBodyState<E: Send + 'static, R: Send + Sync + 'static>(
    /// Outer request control containing this handle's body completion state.
    RequestControlRef<E, R>,
);
impl<E: Send + 'static, R: Send + Sync + 'static> OuterBodyState<E, R> {
    /// Count another outer body observer while retaining its control.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        let owner = self.0.try_clone()?;
        owner
            .control
            .record
            .body_signal
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .acquire();
        Ok(Self(owner))
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for OuterBodyState<E, R> {
    /// Release the signal outside the lock when the last outer observer retires.
    fn drop(&mut self) {
        let signal = self
            .0
            .control
            .record
            .body_signal
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .release();
        drop(signal);
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> OuterBodyState<E, R> {
    /// Access the lock guarding outer body completion and observer count.
    fn state(&self) -> &Mutex<SignalState> {
        &self.0.control.record.body_signal
    }
    /// Test whether the outer body signal has been installed.
    pub(crate) fn is_none(&self) -> bool {
        self.state()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .signal
            .is_none()
    }
    /// Read the published outer body outcome, treating absent state as open.
    pub(crate) fn outcome(&self) -> crate::BodyOutcome {
        self.state()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .signal
            .as_ref()
            .map_or(crate::BodyOutcome::Open, BodySignal::outcome)
    }
    /// Install an outer body signal and release any predecessor outside the lock.
    pub(crate) fn replace(&self, value: BodySignal) {
        let old = self
            .state()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .signal
            .replace(value);
        drop(old);
    }
}
/// Inner response halves and whether first-run body resources were prepared.
type InnerPair<E, R> = (InnerProducer<E, R>, InnerReceiver<E, R>, bool);
/// Body observation and completion capacity reserved for the first inner run.
struct FirstInnerResources<E: Send + 'static> {
    /// Preadmitted listener for the outer response body.
    outer_wait: crate::body::BodySignalWait,
    /// Optional completion slots reserved for replies emitted by the first run.
    vacancies: [Option<crate::prepared_body_completion::ReplyBodyVacancy<E>>; 2],
}
// This pre-admitted owner deliberately contains no RequestControlRef: it may
// be stored in the root record without making that record own itself.
/// Unpublished reservations for one inner control and pipeline run.
struct InnerReservation<E: Send + 'static, R: Send + Sync + 'static> {
    /// Reserved pipeline backing awaiting transfer to the published control.
    pipeline: Vacancy<PipelineRun<E, R>>,
    /// Selected inner slot retained while admission remains unpublished.
    inner: InnerControlRef<E, R>,
    /// Sender reserved for the inner response channel.
    sender: PreparedSender<http::Response<Body>>,
    /// Receiver reserved for the inner response channel.
    receiver: PreparedReceiver<http::Response<Body>>,
    /// Additional body resources supplied only for the first prepared inner run.
    resources: Option<FirstInnerResources<E>>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> InnerReservation<E, R> {
    /// Transfer the reservation into its control and publish the response halves.
    fn publish(self, root: &RequestControlRef<E, R>) -> Result<InnerPair<E, R>, MemoryError> {
        let Self {
            pipeline,
            inner,
            sender,
            receiver,
            resources,
        } = self;
        let producer_inner = inner.try_clone()?;
        let producer_root = root.try_clone()?;
        let receiver_root = root.try_clone()?;
        let prepared = resources.is_some();
        if let Some(resources) = resources {
            *inner
                .value()
                .record
                .outer_wait
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(resources.outer_wait);
            *inner
                .value()
                .record
                .body_vacancies
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = resources.vacancies;
        }
        *inner
            .value()
            .record
            .sender
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(sender);
        *inner
            .value()
            .record
            .pipeline
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(pipeline);
        *inner
            .value()
            .record
            .producers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = 1;
        let producer = InnerProducer {
            inner: producer_inner,
            root: producer_root,
        };
        Ok((
            producer,
            InnerReceiver {
                receiver,
                _inner: inner,
                _root: receiver_root,
            },
            prepared,
        ))
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> InnerPool<E, R> {
    /// Compute exact fresh-partition bytes, alignment, and allocation count for `InnerPool`.
    fn partition_demand(count: usize) -> Result<crate::PartitionDemand, MemoryError> {
        use crate::partition_demand::{
            frame_pool_demand, prepared_oneshot_demand, slot_pool_demand,
        };
        let _ = Self::storage_bytes(count)?;
        slot_pool_demand::<InnerRecord<E, R>>(count)?
            .checked_add(frame_pool_demand(
                count,
                std::alloc::Layout::new::<InnerControl<E, R>>(),
            )?)?
            .checked_add(prepared_oneshot_demand::<http::Response<Body>>(1)?.checked_mul(count)?)?
            .checked_add(Pool::<PipelineRun<E, R>>::partition_demand(count)?)
    }
    /// Calculate the startup memory needed for the inner control frame pool and slots.
    fn storage_bytes(count: usize) -> Result<Bytes, MemoryError> {
        SlotPool::<InnerRecord<E, R>>::storage_bytes(count)?
            .checked_add(FramePool::storage_bytes(
                count,
                std::alloc::Layout::new::<InnerControl<E, R>>(),
            )?)?
            .checked_add(
                PreparedOneshotPool::<http::Response<Body>>::storage_bytes(1)?
                    .checked_mul(count)?,
            )?
            .checked_add(Pool::<PipelineRun<E, R>>::storage_bytes(count)?)
    }
    /// Prepare the fixed frame pool, slot pool, and pipeline storage in the selected region.
    fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        count: usize,
    ) -> Result<Self, MemoryError> {
        let records = memory.slots(region, count, |_| {
            Ok(InnerRecord {
                continuations: std::array::from_fn(|_| {
                    Mutex::new(ContinuationCell {
                        owners: 0,
                        generation: 0,
                        delivery: None,
                        root: None,
                    })
                }),
                producers: Mutex::new(0),
                sender: Mutex::new(None),
                channel: PreparedOneshotPool::prepare(memory, region, 1)?,
                outer_wait: Mutex::new(None),
                body_vacancies: Mutex::new([None, None]),
                body_signal: Mutex::new(SignalState::default()),
                pipeline: Mutex::new(None),
            })
        })?;
        let controls = memory.frames(
            region,
            count,
            std::alloc::Layout::new::<InnerControl<E, R>>(),
        )?;
        Ok(Self {
            records,
            controls,
            pipelines: Pool::prepare(memory, region, count)?,
        })
    }
    /// Reserve an inner slot and return its published response halves.
    fn reserve(&self, root: &RequestControlRef<E, R>) -> Result<InnerPair<E, R>, MemoryError> {
        self.reserve_vacancy()?.publish(root)
    }
    /// Reserve a free control frame, record slot, response channel, and pipeline vacancy.
    fn reserve_vacancy(&self) -> Result<InnerReservation<E, R>, MemoryError> {
        let record = self.records.checkout()?;
        let frame = self.controls.reserve::<InnerControl<E, R>>()?;
        let (sender, receiver) = record.channel.try_channel()?;
        let pipeline = self.pipelines.reserve(None)?;
        let inner = frame.initialize_shared(InnerControl { record });
        Ok(InnerReservation {
            pipeline,
            inner,
            sender,
            receiver,
            resources: None,
        })
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> InnerProducer<E, R> {
    /// Count another inner producer while retaining both request controls.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        let inner = self.inner.try_clone()?;
        let root = self.root.try_clone()?;
        {
            let mut producers = inner
                .value()
                .record
                .producers
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            *producers += 1;
        }
        Ok(Self { inner, root })
    }
    /// Transfer the reserved pipeline vacancy out of the inner control.
    pub(crate) fn take_pipeline(&self) -> Option<Vacancy<PipelineRun<E, R>>> {
        self.inner
            .value()
            .record
            .pipeline
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }

    /// Install delivery in a free continuation cell using its next generation.
    pub(crate) fn try_continuation(
        &self,
        delivery: crate::host::ReplyDelivery<E, R>,
    ) -> Result<PreparedReplyContinuation<E, R>, MemoryError> {
        let inner = self.inner.try_clone()?;
        let root = self.root.try_clone()?;
        let mut exhausted = false;
        for index in [ContinuationIndex::First, ContinuationIndex::Second] {
            let generation = {
                let mut cell = inner
                    .value()
                    .continuation(index)
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if cell.owners != 0 {
                    continue;
                }
                let Some(generation) = cell.generation.checked_add(1) else {
                    exhausted = true;
                    continue;
                };
                cell.generation = generation;
                cell.delivery = Some(delivery);
                cell.root = Some(root);
                cell.owners = 1;
                generation
            };
            return Ok(PreparedReplyContinuation(Ok(
                PreparedReplyContinuationLive {
                    inner,
                    index,
                    generation,
                },
            )));
        }
        drop(delivery);
        Err(if exhausted {
            MemoryError::OwnerLimit
        } else {
            MemoryError::NoSlot
        })
    }
    /// Retain body observation without granting an extra response-producer claim.
    pub(crate) fn body_state(&self) -> Result<InnerBodyState<E, R>, MemoryError> {
        let inner = self.inner.try_clone()?;
        let root = self.root.try_clone()?;
        inner
            .value()
            .record
            .body_signal
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .acquire();
        Ok(InnerBodyState { inner, root })
    }
    /// Install the preadmitted completion vacancies for later reply bodies.
    pub(crate) fn install_body_vacancies(
        &self,
        vacancies: [Option<crate::prepared_body_completion::ReplyBodyVacancy<E>>; 2],
    ) {
        *self
            .inner
            .value()
            .record
            .body_vacancies
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = vacancies;
    }
    /// Take the next available body completion vacancy.
    pub(crate) fn take_body_vacancy(
        &self,
    ) -> Option<crate::prepared_body_completion::ReplyBodyVacancy<E>> {
        let mut vacancies = self
            .inner
            .value()
            .record
            .body_vacancies
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        vacancies.iter_mut().find_map(Option::take)
    }
    /// Install the retained listener for outer response-body completion.
    pub(crate) fn install_outer_wait(&self, wait: crate::body::BodySignalWait) {
        *self
            .inner
            .value()
            .record
            .outer_wait
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(wait);
    }
    /// Transfer the listener for outer body completion to its waiting task.
    pub(crate) fn take_outer_wait(&self) -> Option<crate::body::BodySignalWait> {
        self.inner
            .value()
            .record
            .outer_wait
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
    /// Take the response sender once and release any unused body vacancies.
    pub(crate) fn take(&self) -> Result<InnerSenderTake<E, R>, MemoryError> {
        let cloned = self.try_clone()?;
        let sender = self
            .inner
            .value()
            .record
            .sender
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        if sender.is_some() {
            let vacancies = {
                let mut vacancies = self
                    .inner
                    .value()
                    .record
                    .body_vacancies
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                std::mem::take(&mut *vacancies)
            };
            drop(vacancies);
            Ok(sender.map(|sender| (sender, cloned)))
        } else {
            drop(cloned);
            Ok(None)
        }
    }
    /// Test whether the one-shot sender has already been taken.
    pub(crate) fn is_none(&self) -> bool {
        self.inner
            .value()
            .record
            .sender
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_none()
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for InnerProducer<E, R> {
    /// Retire the sender and remaining inner reservations when the final producer leaves.
    fn drop(&mut self) {
        let last = {
            let mut producers = self
                .inner
                .value()
                .record
                .producers
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            *producers -= 1;
            *producers == 0
        };
        if last {
            let sender = self
                .inner
                .value()
                .record
                .sender
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let wait = self
                .inner
                .value()
                .record
                .outer_wait
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let vacancies = {
                let mut vacancies = self
                    .inner
                    .value()
                    .record
                    .body_vacancies
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                std::mem::take(&mut *vacancies)
            };
            let pipeline = self.take_pipeline();
            let mut failures = effect::__private::CleanupUnwinds::new();
            failures.capture(|| drop(sender));
            failures.capture(|| drop(wait));
            for vacancy in vacancies {
                failures.capture(|| drop(vacancy));
            }
            failures.capture(|| drop(pipeline));
            failures.finish();
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> std::future::Future for InnerReceiver<E, R> {
    /// Native response or channel closure before publication.
    type Output = Result<http::Response<Body>, effect::PreparedOneshotClosed>;
    /// Poll the prepared response receiver while both controls stay retained.
    fn poll(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        std::pin::Pin::new(&mut self.get_mut().receiver).poll(cx)
    }
}
/// Result of taking the one-shot inner response sender paired with its retained producer handle.
pub type InnerSenderTake<E, R> =
    Option<(PreparedSender<http::Response<Body>>, InnerProducer<E, R>)>;
/// Regional lease for one fast-dispatch response transport origin slot.
pub type FastOriginLease<E, R> = SlotLease<
    'static,
    MetadataLock<Option<crate::prepared_transport_body::FastTransportOrigin<E, R>>>,
>;
/// Reserved regional cell and one-shot receiver for a fast deferred reply.
pub type FastDeferredReservation<E, R> = (
    FastDeferredOwner<E, R>,
    PreparedReceiver<http::Response<Body>>,
);
/// Pair of prepared watch producers for request classification and selection.
pub type WatchProducers<E, R> = (ClassificationProducer<E, R>, SelectionProducer<E, R>);

/// Regional cell holding the one-shot response sender and reply for fast deferred replies.
pub struct FastDeferredCell<E: Send + 'static, R: Send + Sync + 'static> {
    /// Prepared response sender transferred to the deferred host task.
    sender: Mutex<Option<PreparedSender<http::Response<Body>>>>,
    /// Non-immediate reply transferred to the deferred host task.
    reply: Mutex<Option<crate::Reply<E, R>>>,
}
/// Regional counted owner of one fast deferred-reply cell; clears both fields on final drop.
pub struct FastDeferredOwner<E: Send + 'static, R: Send + Sync + 'static>(
    ManuallyDrop<SharedSlot<'static, FastDeferredCell<E, R>>>,
);
impl<E: Send + 'static, R: Send + Sync + 'static> FastDeferredOwner<E, R> {
    /// Fallibly retain another reference to the same deferred-reply cell.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(ManuallyDrop::new(self.0.try_clone()?)))
    }
    /// Take the deferred reply once.
    pub(crate) fn take_reply(&self) -> Option<crate::Reply<E, R>> {
        self.0
            .reply
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
    /// Take the prepared response sender once.
    pub(crate) fn take_sender(&self) -> Option<PreparedSender<http::Response<Body>>> {
        self.0
            .sender
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
    /// Send a response on the prepared one-shot sender once.
    #[allow(clippy::result_large_err)]
    pub(crate) fn send_response(
        &self,
        response: http::Response<Body>,
    ) -> Result<(), http::Response<Body>> {
        match self.take_sender() {
            Some(sender) => sender.send(response),
            None => Err(response),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for FastDeferredOwner<E, R> {
    fn drop(&mut self) {
        // SAFETY: `self.0` is initialized once and taken only here.
        let slot = unsafe { ManuallyDrop::take(&mut self.0) };
        if let Some(slot) = slot.into_last() {
            let sender = slot
                .sender
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let reply = slot
                .reply
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let mut failures = effect::__private::CleanupUnwinds::new();
            failures.capture(|| drop(sender));
            failures.capture(|| drop(reply));
            failures.capture(|| drop(slot));
            failures.finish();
        }
    }
}

/// Counted outer request-control slot shared by request loans.
struct Control<E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared slot containing the reusable outer request record.
    record: SharedSlot<'static, Record<E, R>>,
}
/// Regional strong owner of one outer request control.
type ControlRef<E, R> = RegionalOwner<Control<E, R>, RegionAllocator<'static>>;
/// Regional strong owner of the startup request-control pool.
pub type RequestControlPoolOwner<E, R> =
    RegionalOwner<RequestControlPool<E, R>, RegionAllocator<'static>>;
/// Startup registry of outer control owners, claimed per-slot without a global lock.
type Controls<E, R> = FixedVector<'static, crate::TryCell<ControlRef<E, R>>>;
/// Fixed startup registry of reusable request channels, watches, fast-dispatch, and inner-run resources.
pub struct RequestControlPool<E: Send + 'static, R: Send + Sync + 'static> {
    /// Registry whose entries are reused only after all external loans retire.
    controls: SharedSlot<'static, Controls<E, R>>,
    /// Rotating start index for O(1) amortized free-slot lookup.
    cursor: AtomicUsize,
    /// Optional slot quota layered over the fixed backing registry.
    admission: Option<Admission<'static, 1>>,
    /// Regional handoff slots for fast-dispatch request payloads.
    fast_dispatch: SlotPool<'static, MetadataLock<Option<crate::host::FastDispatchPayload>>>,
    /// Regional origin slots for fast-dispatch streaming response bodies.
    fast_origins: SlotPool<
        'static,
        MetadataLock<Option<crate::prepared_transport_body::FastTransportOrigin<E, R>>>,
    >,
    /// Regional cells carrying reply + sender for fast deferred replies.
    fast_deferred_cells: SlotPool<'static, FastDeferredCell<E, R>>,
    /// Prepared one-shot response channels for fast deferred replies.
    fast_deferred_channels: PreparedOneshotPool<http::Response<Body>>,
    /// Regional upgrade-handoff slots for native WebSocket routes.
    #[cfg(feature = "websocket")]
    upgrade_slots: SlotPool<'static, Mutex<Option<axum::extract::ws::WebSocketUpgrade>>>,
}
/// Counted live request-control owner excluding registry reuse until retirement.
pub struct RequestControlRef<E: Send + 'static, R: Send + Sync + 'static> {
    /// Owned loan that retires the request slot on final release.
    control: ControlOwner<E, R>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Unpin for RequestControlRef<E, R> {}
/// Retained control whose drop callback releases the loan and final resources.
type RetiringControl<E, R> = std::mem::DropGuard<ControlRef<E, R>, fn(ControlRef<E, R>)>;
/// Retires the request control when its counted loan is released.
struct ControlOwner<E: Send + 'static, R: Send + Sync + 'static>(
    /// Wraps one outer request loan with its retirement callback.
    RetiringControl<E, R>,
);
impl<E: Send + 'static, R: Send + Sync + 'static> ControlOwner<E, R> {
    /// Arm request-control retirement for the newly retained loan.
    fn new(control: ControlRef<E, R>) -> Self {
        Self(std::mem::DropGuard::new(
            control,
            retire_request_control::<E, R>,
        ))
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> std::ops::Deref for ControlOwner<E, R> {
    /// Counted control backing the request loan.
    type Target = ControlRef<E, R>;
    /// Borrow the retained control while its retirement guard remains armed.
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}
/// Take queue and quota claims so final retirement can release them last.
fn take_request_admission<E: Send + 'static, R: Send + Sync + 'static>(
    record: &Record<E, R>,
) -> (
    Option<effect::PreparedSemaphorePermit>,
    Option<AdmissionBundle<'static, 1>>,
) {
    let queue_permit = record
        .queue_permit
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let quota = record
        .quota
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    (queue_permit, quota)
}
/// Reserve the first inner vacancy if the prepared inner pool is configured.
fn reserve_first_inner<E: Send + 'static, R: Send + Sync + 'static>(
    record: &Record<E, R>,
) -> Result<Option<InnerReservation<E, R>>, MemoryError> {
    record
        .inner
        .as_ref()
        .map(InnerPool::reserve_vacancy)
        .transpose()
}

/// Replace the output state with a vacant value, returning the prior owners.
fn take_request_output<E: Send + 'static, R: Send + Sync + 'static>(
    record: &Record<E, R>,
) -> NativeOutputState<E, R> {
    let mut output = record
        .output
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    std::mem::replace(&mut *output, NativeOutputState::empty())
}

/// Release the loan and retire request resources before returning admission claims.
fn retire_request_control<E: Send + 'static, R: Send + Sync + 'static>(control: ControlRef<E, R>) {
    // Strong control ownership excludes registry reuse until every retiring loan drops
    // its `ControlRef`; admission claims release after resources and control, even on unwind.
    let queue_permit;
    let quota;
    if control.record.loans.fetch_sub(1, Ordering::AcqRel) != 1 {
        drop(control);
        return;
    }
    (queue_permit, quota) = take_request_admission(&control.record);
    let first_inner = control
        .record
        .first_inner
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let inner_driver = control
        .record
        .inner_driver
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let output = take_request_output(&control.record);
    let routing = control
        .record
        .routing
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let gates = control
        .record
        .gates
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let start = control
        .record
        .start
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let selection = control
        .record
        .selection
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let watches = control
        .record
        .watches
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let classification_first = control
        .record
        .classification_first
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let selection_first = control
        .record
        .selection_first
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let classification_sender = control
        .record
        .classification_sender
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let selection_sender = control
        .record
        .selection_sender
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let mut failures = effect::__private::CleanupUnwinds::new();
    failures.capture(|| drop(first_inner));
    failures.capture(|| drop(inner_driver));
    failures.capture(|| drop(output));
    failures.capture(|| drop(routing));
    failures.capture(|| drop(gates));
    failures.capture(|| drop(start));
    failures.capture(|| drop(selection));
    failures.capture(|| drop(watches));
    failures.capture(|| drop(classification_first));
    failures.capture(|| drop(selection_first));
    failures.capture(|| drop(classification_sender));
    failures.capture(|| drop(selection_sender));
    failures.capture(|| drop(control));
    failures.capture(|| drop(quota));
    failures.capture(|| drop(queue_permit));
    failures.finish();
}
/// Newly admitted response channel paired with its live request-control owner.
pub struct RequestChannels<E: Send + 'static, R: Send + Sync + 'static> {
    /// One-shot publisher transferring response and optional prepared transport origin.
    pub response_sender: PreparedSender<NativeResponse<E, R>>,
    /// Receiver awaiting the one published native response.
    pub response_receiver: PreparedReceiver<NativeResponse<E, R>>,
    /// Control retained while this request's prepared resources are live.
    pub control: RequestControlRef<E, R>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> RequestControlPool<E, R> {
    /// Compute exact fresh-partition bytes, alignment, and allocation count for preparing
    /// a `RequestControlPoolOwner`.
    pub(crate) fn partition_demand_with(
        count: usize,
        config: Option<PreparedRequestControlCapacity>,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        use crate::partition_demand::{
            fixed_vector_demand, prepared_oneshot_demand, prepared_watch_demand,
            regional_owner_demand, slot_pool_demand,
        };
        let _ = Self::storage_bytes_with(count, config)?;
        let per_record = prepared_oneshot_demand::<NativeResponse<E, R>>(1)?
            .checked_add(prepared_oneshot_demand::<NativeContext>(2)?)?
            .checked_add(regional_owner_demand::<Control<E, R>>()?)?;
        let per_record = if let Some(config) = config {
            per_record
                .checked_add(InnerPool::<E, R>::partition_demand(config.inner_responses)?)?
                .checked_add(prepared_watch_demand::<Option<Request>>(
                    1,
                    config.classification_receivers,
                    config.classification_versions,
                )?)?
                .checked_add(prepared_watch_demand::<Option<NativeSelection<R>>>(
                    1,
                    config.selection_receivers,
                    config.selection_versions,
                )?)?
        } else {
            per_record
        };
        let demand = slot_pool_demand::<Record<E, R>>(count)?
            .checked_add(fixed_vector_demand::<crate::TryCell<ControlRef<E, R>>>(
                count,
            )?)?
            .checked_add(slot_pool_demand::<Controls<E, R>>(1)?)?
            .checked_add(per_record.checked_mul(count)?)?
            .checked_add(slot_pool_demand::<
                MetadataLock<Option<crate::host::FastDispatchPayload>>,
            >(count)?)?
            .checked_add(slot_pool_demand::<
                MetadataLock<Option<crate::prepared_transport_body::FastTransportOrigin<E, R>>>,
            >(count)?)?
            .checked_add(slot_pool_demand::<FastDeferredCell<E, R>>(count)?)?
            .checked_add(prepared_oneshot_demand::<http::Response<Body>>(count)?)?
            .checked_add(regional_owner_demand::<Self>()?)?;
        #[cfg(feature = "websocket")]
        let demand = demand.checked_add(slot_pool_demand::<
            Mutex<Option<axum::extract::ws::WebSocketUpgrade>>,
        >(count)?)?;
        Ok(demand)
    }
    /// Calculate startup storage for the default request-control configuration.
    pub(crate) fn storage_bytes(count: usize) -> Result<Bytes, MemoryError> {
        Self::storage_bytes_with(count, None)
    }
    /// Calculate startup storage for the selected request, fast-dispatch, and inner-control capacities.
    pub(crate) fn storage_bytes_with(
        count: usize,
        config: Option<PreparedRequestControlCapacity>,
    ) -> Result<Bytes, MemoryError> {
        let entries = std::alloc::Layout::array::<crate::TryCell<ControlRef<E, R>>>(count)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let mut bytes = SlotPool::<Record<E, R>>::storage_bytes(count)?
            .checked_add(SlotPool::<Controls<E, R>>::storage_bytes(1)?)?
            .checked_add(Bytes::new(entries.size()))?
            .checked_add(ControlRef::<E, R>::storage_bytes().checked_mul(count)?)?
            .checked_add(
                PreparedOneshotPool::<NativeResponse<E, R>>::storage_bytes(1)?
                    .checked_mul(count)?,
            )?
            .checked_add(
                PreparedOneshotPool::<NativeContext>::storage_bytes(2)?.checked_mul(count)?,
            )?
            .checked_add(SlotPool::<
                MetadataLock<Option<crate::host::FastDispatchPayload>>,
            >::storage_bytes(count)?)?
            .checked_add(SlotPool::<
                MetadataLock<Option<crate::prepared_transport_body::FastTransportOrigin<E, R>>>,
            >::storage_bytes(count)?)?
            .checked_add(SlotPool::<FastDeferredCell<E, R>>::storage_bytes(count)?)?
            .checked_add(PreparedOneshotPool::<http::Response<Body>>::storage_bytes(
                count,
            )?)?
            .checked_add(RequestControlPoolOwner::<E, R>::storage_bytes())?;
        #[cfg(feature = "websocket")]
        {
            bytes = bytes.checked_add(SlotPool::<
                Mutex<Option<axum::extract::ws::WebSocketUpgrade>>,
            >::storage_bytes(count)?)?;
        }
        if let Some(config) = config {
            let extra = InnerPool::<E, R>::storage_bytes(config.inner_responses)?
                .checked_add(PreparedWatchPool::<Option<Request>>::storage_bytes(
                    1,
                    config.classification_receivers,
                    config.classification_versions,
                )?)?
                .checked_add(
                    PreparedWatchPool::<Option<NativeSelection<R>>>::storage_bytes(
                        1,
                        config.selection_receivers,
                        config.selection_versions,
                    )?,
                )?;
            bytes = bytes.checked_add(extra.checked_mul(count)?)?;
        }
        Ok(bytes)
    }
    /// Create request-control slots and their regional pool owner in the selected region.
    pub(crate) fn prepare_owner(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        count: usize,
        config: Option<PreparedRequestControlCapacity>,
    ) -> Result<RequestControlPoolOwner<E, R>, MemoryError> {
        let pool = Self::prepare(memory, region, count, config)?;
        RegionalOwner::try_new_in(pool, memory.allocator(region)?)
    }
    /// Create request-control slots and their channel backing in the selected region.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        count: usize,
        config: Option<PreparedRequestControlCapacity>,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes_with(count, config)?;
        let records = memory.slots(region, count, |_| {
            Ok(Record {
                configured: config.is_some(),
                quota: Mutex::new(None),
                queue_permit: Mutex::new(None),
                loans: AtomicUsize::new(0),
                producers: Mutex::new(0),
                output: Mutex::new(NativeOutputState::empty()),
                inner_driver: Mutex::new(None),
                routing: Mutex::new(None),
                body_signal: Mutex::new(SignalState::default()),
                request_shadow: Mutex::new(RequestShadowState::default()),
                gates: Mutex::new(None),
                start: Mutex::new(None),
                selection: Mutex::new(None),
                responses: PreparedOneshotPool::prepare(memory, region, 1)?,
                contexts: PreparedOneshotPool::prepare(memory, region, 2)?,
                inner: config
                    .map(|config| {
                        InnerPool::<E, R>::prepare(memory, region, config.inner_responses)
                    })
                    .transpose()?,
                first_inner: Mutex::new(None),
                classification: config
                    .map(|config| {
                        PreparedWatchPool::prepare(
                            memory,
                            region,
                            1,
                            config.classification_receivers,
                            config.classification_versions,
                        )
                    })
                    .transpose()?,
                selection_watch: config
                    .map(|config| {
                        PreparedWatchPool::prepare(
                            memory,
                            region,
                            1,
                            config.selection_receivers,
                            config.selection_versions,
                        )
                    })
                    .transpose()?,
                watches: Mutex::new(None),
                classification_sender: Mutex::new(None),
                selection_sender: Mutex::new(None),
                classification_first: Mutex::new(None),
                selection_first: Mutex::new(None),
                classification_producers: Mutex::new(0),
                selection_producers: Mutex::new(0),
            })
        })?;
        let mut controls = FixedVector::prepare(memory.allocator(region)?, count)?;
        for _ in 0..count {
            let control = RegionalOwner::try_new_in(
                Control {
                    record: records.checkout()?.share(),
                },
                memory.allocator(region)?,
            )?;
            if let Err(cell) = controls.push(crate::TryCell::new(control)) {
                drop(cell);
                return Err(MemoryError::NoSlot);
            }
        }
        let mut controls = Some(controls);
        let registry = memory.slots(region, 1, |_| controls.take().ok_or(MemoryError::NoSlot))?;
        let fast_dispatch = memory.slots(region, count, |_| Ok(MetadataLock::new(None)))?;
        let fast_origins = memory.slots(region, count, |_| Ok(MetadataLock::new(None)))?;
        let fast_deferred_cells = memory.slots(region, count, |_| {
            Ok(FastDeferredCell {
                sender: Mutex::new(None),
                reply: Mutex::new(None),
            })
        })?;
        let fast_deferred_channels = PreparedOneshotPool::prepare(memory, region, count)?;
        #[cfg(feature = "websocket")]
        let upgrade_slots = memory.slots(region, count, |_| Ok(Mutex::new(None)))?;
        Ok(Self {
            controls: registry.checkout()?.share(),
            cursor: AtomicUsize::new(0),
            admission: None,
            fast_dispatch,
            fast_origins,
            fast_deferred_cells,
            fast_deferred_channels,
            #[cfg(feature = "websocket")]
            upgrade_slots,
        })
    }
    /// Reserve a regional slot for one fast-dispatch request handoff payload.
    pub(crate) fn reserve_fast_dispatch(
        &self,
    ) -> Result<
        SlotLease<'static, MetadataLock<Option<crate::host::FastDispatchPayload>>>,
        MemoryError,
    > {
        self.fast_dispatch.checkout()
    }
    /// Reserve a regional slot for one fast-dispatch response transport origin.
    pub(crate) fn reserve_fast_origin(&self) -> Result<FastOriginLease<E, R>, MemoryError> {
        self.fast_origins.checkout()
    }
    /// Reserve a regional cell and prepared one-shot channel for a fast deferred reply.
    #[allow(clippy::result_large_err)]
    pub(crate) fn reserve_fast_deferred(
        &self,
        reply: crate::Reply<E, R>,
    ) -> Result<FastDeferredReservation<E, R>, (MemoryError, crate::Reply<E, R>)> {
        let cell = match self.fast_deferred_cells.checkout() {
            Ok(cell) => cell,
            Err(error) => return Err((error, reply)),
        };
        let (sender, receiver) = match self.fast_deferred_channels.try_channel() {
            Ok(pair) => pair,
            Err(error) => return Err((error, reply)),
        };
        let old_sender = cell
            .sender
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(sender);
        let old_reply = cell
            .reply
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(reply);
        drop(old_sender);
        drop(old_reply);
        Ok((FastDeferredOwner(ManuallyDrop::new(cell.share())), receiver))
    }
    /// Reserve a regional slot for one native WebSocket upgrade extraction.
    #[cfg(feature = "websocket")]
    pub(crate) fn reserve_upgrade_slot(
        &self,
        upgrade: axum::extract::ws::WebSocketUpgrade,
    ) -> Result<crate::websocket::UpgradeSlot, MemoryError> {
        let slot = self.upgrade_slots.checkout()?;
        Ok(crate::websocket::UpgradeSlot::prepared(slot, upgrade))
    }
    /// Install an optional admission quota expressed in slots.
    pub(crate) fn install_admission(
        &mut self,
        admission: Admission<'static, 1>,
    ) -> Result<(), MemoryError> {
        if admission.capacities().first().map(|capacity| capacity.unit) != Some(CapacityUnit::Slots)
        {
            return Err(MemoryError::UnsupportedRunContract);
        }
        self.admission = Some(admission);
        Ok(())
    }
    /// Reserve only the optional slot quota for fast-dispatch requests that skip control channels.
    pub(crate) fn reserve_quota_only(
        &self,
    ) -> Option<Result<AdmissionBundle<'static, 1>, MemoryError>> {
        self.admission
            .as_ref()
            .map(|admission| admission.reserve([1], [0]))
    }
    /// Reserve one quota slot and retain it in this request control.
    pub(crate) fn admit_quota(&self, control: &RequestControlRef<E, R>) -> Result<(), MemoryError> {
        let Some(admission) = &self.admission else {
            return Ok(());
        };
        let quota = admission.reserve([1], [0])?;
        let mut slot = control
            .control
            .record
            .quota
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if slot.is_some() {
            drop(slot);
            drop(quota);
            return Err(MemoryError::Busy);
        }
        *slot = Some(quota);
        drop(slot);
        Ok(())
    }
    /// Loan a free outer control without reusing a slot held by a live alias.
    fn reserve_control(&self) -> Result<RequestControlRef<E, R>, MemoryError> {
        let slice = self.controls.as_slice();
        if slice.is_empty() {
            return Err(MemoryError::NoSlot);
        }
        let start = self.cursor.fetch_add(1, Ordering::Relaxed) % slice.len();
        let mut busy = false;
        let mut selected = None;
        if let Some((head, tail)) = slice.split_at_checked(start) {
            for slot in tail.iter().chain(head.iter()) {
                let Some(mut cell) = slot.try_lock() else {
                    busy = true;
                    continue;
                };
                if RegionalOwner::get_mut(&mut *cell).is_some() {
                    let cloned = cell.try_clone()?;
                    cloned.record.loans.store(1, Ordering::Release);
                    selected = Some(RequestControlRef {
                        control: ControlOwner::new(cloned),
                    });
                    break;
                }
            }
        }
        selected.ok_or(if busy {
            MemoryError::Busy
        } else {
            MemoryError::NoSlot
        })
    }
    /// Admit the outer control and its initial response and observation resources.
    pub(crate) fn reserve(&self) -> Result<RequestChannels<E, R>, MemoryError> {
        let control = self.reserve_control()?;
        let first_inner = reserve_first_inner(&control.control.record)?;
        let (response_sender, response_receiver) =
            control.control.record.responses.try_channel()?;
        let (start, start_receiver) = control.control.record.contexts.try_channel()?;
        let (selection, selection_receiver) = control.control.record.contexts.try_channel()?;
        let watches = match (
            &control.control.record.classification,
            &control.control.record.selection_watch,
        ) {
            (Some(classification), Some(selection)) => {
                let classification = classification.try_watch(None).map_err(|(error, _)| error)?;
                let selection = selection.try_watch(None).map_err(|(error, _)| error)?;
                let classification_first = classification.0.reserve_publication()?;
                let selection_first = selection.0.reserve_publication()?;
                Some((
                    classification,
                    selection,
                    classification_first,
                    selection_first,
                ))
            }
            (None, None) => None,
            _ => return Err(MemoryError::UnsupportedRunContract),
        };
        *control
            .control
            .record
            .start
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(start_receiver);
        *control
            .control
            .record
            .selection
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(selection_receiver);
        *control
            .control
            .record
            .gates
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) =
            Some(GateSenders { start, selection });

        if let Some((
            (classification_sender, classification),
            (selection_sender, selection),
            classification_first,
            selection_first,
        )) = watches
        {
            *control
                .control
                .record
                .classification_sender
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(classification_sender);
            *control
                .control
                .record
                .selection_sender
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(selection_sender);
            *control
                .control
                .record
                .classification_first
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(classification_first);
            *control
                .control
                .record
                .selection_first
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(selection_first);
            *control
                .control
                .record
                .watches
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(WatchPairs {
                classification,
                selection,
            });
        }
        *control
            .control
            .record
            .first_inner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = first_inner;
        Ok(RequestChannels {
            response_sender,
            response_receiver,
            control,
        })
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> RequestControlRef<E, R> {
    /// The front bundle has not yet published its actual first inner owner.
    pub(crate) fn has_first_inner_reservation(&self) -> bool {
        self.control
            .record
            .first_inner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_some()
    }
    /// Store the prepared outer listener and completion slots in the first inner reservation.
    pub(crate) fn install_first_inner_resources(
        &self,
        outer_wait: crate::body::BodySignalWait,
        vacancies: [Option<crate::prepared_body_completion::ReplyBodyVacancy<E>>; 2],
    ) -> Result<(), MemoryError> {
        let mut resources = Some(FirstInnerResources {
            outer_wait,
            vacancies,
        });
        let installed = {
            let mut first = self
                .control
                .record
                .first_inner
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            match first.as_mut() {
                Some(first) if first.resources.is_none() => {
                    first.resources = resources.take();
                    true
                }
                _ => false,
            }
        };
        drop(resources);
        if installed {
            Ok(())
        } else {
            Err(MemoryError::UnsupportedRunContract)
        }
    }
    #[allow(clippy::result_large_err)] // Preserve the actual request on invariant failure.
    /// Install the request copy and return its first owning shadow handle.
    pub(crate) fn request_shadow(
        &self,
        request: Request,
    ) -> Result<RequestShadow<E, R>, (MemoryError, Request)> {
        let owner = match self.try_clone() {
            Ok(owner) => owner,
            Err(error) => return Err((error, request)),
        };
        {
            let mut state = owner
                .control
                .record
                .request_shadow
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.handles != 0 || state.request.is_some() {
                return Err((MemoryError::Busy, request));
            }
            state.handles = 1;
            state.request = Some(request);
        }
        Ok(RequestShadow(owner))
    }
    /// Retain outer body observation independently of response production.
    pub(crate) fn body_state(&self) -> Result<OuterBodyState<E, R>, MemoryError> {
        let owner = self.try_clone()?;
        owner
            .control
            .record
            .body_signal
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .acquire();
        Ok(OuterBodyState(owner))
    }
    /// Install only in the pre-admitted vacant record. Return the actual owner
    /// unchanged if the private one-shot invariant is violated.
    #[allow(clippy::result_large_err)] // Preserve the actual routing owner on refusal.
    pub(crate) fn install_routing(&self, routing: RoutingRequest) -> Result<(), RoutingRequest> {
        let mut slot = self
            .control
            .record
            .routing
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if slot.is_some() {
            return Err(routing);
        }
        *slot = Some(routing);
        drop(slot);
        Ok(())
    }
    /// Transfer the routing request from its one-shot slot.
    pub(crate) fn take_routing(&self) -> Option<RoutingRequest> {
        self.control
            .record
            .routing
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
    /// Install the new driver handle and return any prior handle to the caller.
    pub(crate) fn replace_inner_driver(
        &self,
        fiber: effect::Fiber<(), E>,
    ) -> Option<effect::Fiber<(), E>> {
        self.control
            .record
            .inner_driver
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(fiber)
    }
    /// Take the retained inner driver for joining or retirement.
    pub(crate) fn take_inner_driver(&self) -> Option<effect::Fiber<(), E>> {
        self.control
            .record
            .inner_driver
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
    /// Publish the first reservation or admit another run when an inner pool exists.
    pub(crate) fn reserve_inner(&self) -> Option<Result<InnerPair<E, R>, MemoryError>> {
        match &self.control.record.inner {
            Some(pool) => {
                let first = self
                    .control
                    .record
                    .first_inner
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take();
                Some(first.map_or_else(|| pool.reserve(self), |first| first.publish(self)))
            }
            None if self.control.record.configured => {
                Some(Err(MemoryError::UnsupportedRunContract))
            }
            None => None,
        }
    }
    /// Transfer classification and environment-selection receivers to the observer.
    pub(crate) fn take_watches(&self) -> Option<WatchPairs<R>> {
        self.control
            .record
            .watches
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
    /// Report whether prepared classification and selection watches were configured.
    pub(crate) fn watches_configured(&self) -> bool {
        self.control.record.configured
    }
    /// Retain the control and count one producer for each admitted watch.
    pub(crate) fn watch_producers(&self) -> Result<WatchProducers<E, R>, MemoryError> {
        let classification = self.try_clone()?;
        let selection = self.try_clone()?;
        *self
            .control
            .record
            .classification_producers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) += 1;
        *self
            .control
            .record
            .selection_producers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) += 1;
        Ok((
            ClassificationProducer(classification),
            SelectionProducer(selection),
        ))
    }
    /// Keep the active queue permit alive in this request control.
    pub(crate) fn install_queue_permit(&self, permit: effect::PreparedSemaphorePermit) {
        *self
            .control
            .record
            .queue_permit
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(permit);
    }
    /// Test whether the request still holds an active queue permit.
    pub(crate) fn retains_queue_permit(&self) -> bool {
        self.control
            .record
            .queue_permit
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_some()
    }
    /// Acquire the guard for the native response handoff state.
    pub(crate) fn lock(&self) -> std::sync::LockResult<MutexGuard<'_, NativeOutputState<E, R>>> {
        self.control.record.output.lock()
    }
    /// Take both one-shot execution context publishers.
    pub(crate) fn take_gates(&self) -> Option<GateSenders> {
        self.control
            .record
            .gates
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
    /// Take either the start or selected-environment context receiver.
    pub(crate) fn take_gate(&self, selection: bool) -> Option<PreparedReceiver<NativeContext>> {
        let gate = if selection {
            &self.control.record.selection
        } else {
            &self.control.record.start
        };
        gate.lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
    /// Count a new response producer after it has retained the request control.
    pub(crate) fn add_producer(&self) {
        let mut count = self
            .control
            .record
            .producers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        // Each producer already owns a root loan, whose Arc count reaches its
        // own limit before this strictly smaller producer count can overflow.
        *count += 1;
    }
    /// Retire response ownership and release the queue claim on the last producer.
    pub(crate) fn retire_producer(&self) {
        let last = {
            let mut count = self
                .control
                .record
                .producers
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            *count -= 1;
            *count == 0
        };
        if last {
            // Release the active queue claim after the actual transport and
            // task producers, independently of retained diagnostic aliases.
            let queue_permit = self
                .control
                .record
                .queue_permit
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let (sender, retention, terminal) = {
                let mut output = self
                    .control
                    .record
                    .output
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                (
                    output.sender.take(),
                    output.retention.take(),
                    output.terminal.take(),
                )
            };
            drop(sender);
            // The native task, response body and emitted data buffers have all
            // retired. A diagnostic scope alias may still retain the control.
            drop(retention);
            drop(terminal);
            drop(queue_permit);
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> ClassificationProducer<E, R> {
    /// Reserve a classification update, consuming its prepared first publication when available.
    pub(crate) fn reserve(&self) -> Result<ClassificationPublication<E, R>, MemoryError> {
        let owner = self.0.try_clone()?;
        let record = &self.0.control.record;
        let first = record
            .classification_first
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let publication = match first {
            Some(first) => first,
            None => record
                .classification_sender
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .as_ref()
                .ok_or(MemoryError::Closed)?
                .reserve_publication()?,
        };
        Ok(ClassificationPublication(publication, owner))
    }
    /// Retain the root loan and increment the classification producer count.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        let root = self.0.try_clone()?;
        *root
            .control
            .record
            .classification_producers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) += 1;
        Ok(Self(root))
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> SelectionProducer<E, R> {
    /// Reserve a selection update, consuming its prepared first publication when available.
    pub(crate) fn reserve(&self) -> Result<SelectionPublication<E, R>, MemoryError> {
        let owner = self.0.try_clone()?;
        let record = &self.0.control.record;
        let first = record
            .selection_first
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let publication = match first {
            Some(first) => first,
            None => record
                .selection_sender
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .as_ref()
                .ok_or(MemoryError::Closed)?
                .reserve_publication()?,
        };
        Ok(SelectionPublication(publication, owner))
    }
    /// Retain the root loan and increment the selected-environment producer count.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        let root = self.0.try_clone()?;
        *root
            .control
            .record
            .selection_producers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) += 1;
        Ok(Self(root))
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for ClassificationProducer<E, R> {
    /// Retire the unused first publication and sender when the last classification producer leaves.
    fn drop(&mut self) {
        let record = &self.0.control.record;
        let last = {
            let mut count = record
                .classification_producers
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            *count -= 1;
            *count == 0
        };
        if last {
            let first = record
                .classification_first
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let sender = record
                .classification_sender
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let mut failures = effect::__private::CleanupUnwinds::new();
            failures.capture(|| drop(first));
            failures.capture(|| drop(sender));
            failures.finish();
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for SelectionProducer<E, R> {
    /// Retire the unused first publication and sender when the last selection producer leaves.
    fn drop(&mut self) {
        let record = &self.0.control.record;
        let last = {
            let mut count = record
                .selection_producers
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            *count -= 1;
            *count == 0
        };
        if last {
            let first = record
                .selection_first
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let sender = record
                .selection_sender
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let mut failures = effect::__private::CleanupUnwinds::new();
            failures.capture(|| drop(first));
            failures.capture(|| drop(sender));
            failures.finish();
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> ClassificationPublication<E, R> {
    /// Publish the classified request while the root control remains retained.
    pub(crate) fn publish(self, request: Request) {
        let Self(publication, root) = self;
        publication.publish(Some(request));
        drop(root);
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> SelectionPublication<E, R> {
    /// Publish the selected request and environment while retaining the root control.
    pub(crate) fn publish(self, selection: NativeSelection<R>) {
        let Self(publication, root) = self;
        publication.publish(Some(selection));
        drop(root);
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> RequestControlRef<E, R> {
    /// Clone the counted regional backing and record another loan before returning the handle.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        let control = self.control.try_clone()?;
        control.record.loans.fetch_add(1, Ordering::Relaxed);
        Ok(Self {
            control: ControlOwner::new(control),
        })
    }
}
