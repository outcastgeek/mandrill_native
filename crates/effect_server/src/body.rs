//! Pull-driven native response bodies with explicit delivery acknowledgment.

use crate::{Request, ServerError};
use crate::{effect_from_result, effect_future, effect_sync, effect_try_future};
use axum::body::Body;
use bytes::Bytes;
use effect::effect;
use effect::{Cancellation, Effect, Exit, Scope, Stream};
use http::{HeaderMap, HeaderValue};
use http_body::{Body as HttpBody, Frame, SizeHint};
use std::future::Future;
use std::marker::PhantomData;
use std::num::NonZeroUsize;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use tokio::sync::{mpsc, oneshot, watch};

/// Explicit queue/chunk policy; no library-chosen resource capacity is implied.
#[derive(Clone, Copy)]
pub struct BodyPolicy {
    /// Number of pending native frames allowed for this body.
    pub frames: NonZeroUsize,
    /// Maximum data bytes transferred by one write operation.
    pub chunk_bytes: NonZeroUsize,
}
/// Caller-selected logical limits at the native response boundary.
#[derive(Clone, Copy, Debug)]
pub struct PreparedResponseLimits {
    /// Maximum number of response header occurrences.
    pub head_fields: usize,
    /// Maximum sum of response header names and values in bytes.
    pub head_bytes: usize,
    /// Maximum visible bytes in each individual DATA frame.
    pub data_frame_bytes: usize,
    /// Maximum number of trailer occurrences per frame.
    pub trailer_fields: usize,
    /// Maximum sum of trailer names and values in bytes per frame.
    pub trailer_bytes: usize,
}
/// The caller-selected output boundary which rejected a response.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OutputLimit {
    /// The response has too many header occurrences.
    HeadFields,
    /// Header names and values exceed their selected byte total.
    HeadBytes,
    /// One DATA frame exceeds its selected visible byte limit.
    DataFrameBytes,
    /// One trailer frame has too many field occurrences.
    TrailerFields,
    /// Trailer names and values exceed their selected byte total.
    TrailerBytes,
}
impl OutputLimit {
    /// Lowest atomic completion-state code reserved for `OutputLimit`.
    pub(crate) const MIN_CODE: u8 = Self::HeadFields.code();
    /// Highest atomic completion-state code reserved for `OutputLimit`.
    pub(crate) const MAX_CODE: u8 = Self::TrailerBytes.code();
    /// Encodes the limit in the reserved range of completion-state values.
    pub(crate) const fn code(self) -> u8 {
        match self {
            Self::HeadFields => 4,
            Self::HeadBytes => 5,
            Self::DataFrameBytes => 6,
            Self::TrailerFields => 7,
            Self::TrailerBytes => 8,
        }
    }
    /// Decodes a recorded limit and ignores values reserved for other body outcomes.
    pub(crate) const fn from_code(code: u8) -> Option<Self> {
        match code {
            4 => Some(Self::HeadFields),
            5 => Some(Self::HeadBytes),
            6 => Some(Self::DataFrameBytes),
            7 => Some(Self::TrailerFields),
            8 => Some(Self::TrailerBytes),
            _ => None,
        }
    }
}
///
/// # Errors
///
/// Returns the supplied field or byte limit error when counting overflows or
/// exceeds the corresponding selected bound.
pub fn check_output_headers(
    headers: &HeaderMap,
    fields: usize,
    bytes: usize,
    field_error: OutputLimit,
    byte_error: OutputLimit,
) -> Result<(), OutputLimit> {
    let mut count = 0usize;
    let mut total = 0usize;
    for (name, value) in headers {
        count = count.checked_add(1).ok_or(field_error)?;
        if count > fields {
            return Err(field_error);
        }
        total = total
            .checked_add(name.as_str().len())
            .and_then(|n| n.checked_add(value.as_bytes().len()))
            .ok_or(byte_error)?;
        if total > bytes {
            return Err(byte_error);
        }
    }
    Ok(())
}
/// Outcome at the native delivery boundary, before asynchronous scope cleanup.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BodyOutcome {
    /// Body remains owned by its native consumer.
    Open,
    /// Native consumer polled the body's terminal boundary.
    Completed,
    /// Consumer dropped the body before terminal delivery.
    Disconnected,
    /// Body encoding/native production failed after commitment.
    Failed,
}
/// Shared signal observes delivery but carries no application error payload.
#[derive(Clone)]
pub struct BodyCompletion {
    /// Last boundary state plus loss-free wait notification.
    state: watch::Sender<BodyOutcome>,
    /// Request cancellation is signaled by disconnect, never async cleanup in Drop.
    /// Only the actual committed transport body may signal request disconnection.
    armed: Arc<OrdinaryBodyState>,
}
/// Shared cancellation and output-limit state for the ordinary delivery path.
struct OrdinaryBodyState {
    /// Request cancellation capability exercised by an armed disconnection.
    cancellation: Cancellation,
    /// Whether the actual transport body may signal request cancellation.
    armed: std::sync::atomic::AtomicBool,
    /// Atomic code for the first recorded output-limit failure.
    limit: std::sync::atomic::AtomicU8,
}
impl BodyCompletion {
    /// Create one completion signal for a native response.
    pub(crate) fn new(cancellation: Cancellation) -> Self {
        let (state, _) = watch::channel(BodyOutcome::Open);
        Self {
            state,
            armed: Arc::new(OrdinaryBodyState {
                cancellation,
                armed: std::sync::atomic::AtomicBool::new(false),
                limit: std::sync::atomic::AtomicU8::new(0),
            }),
        }
    }
    /// Arm cancellation when response ownership reaches the actual transport boundary.
    pub(crate) fn arm(&self) {
        self.armed
            .armed
            .store(true, std::sync::atomic::Ordering::Release);
    }
    /// Borrow the acknowledged delivery state without waiting.
    #[must_use]
    pub fn outcome(&self) -> BodyOutcome {
        *self.state.borrow()
    }
    /// Await completion/disconnect; the request owner still joins its finalizers afterwards.
    pub async fn wait(&self) -> BodyOutcome {
        let mut state = self.state.subscribe();
        loop {
            let outcome = *state.borrow_and_update();
            if outcome != BodyOutcome::Open {
                return outcome;
            }
            if state.changed().await.is_err() {
                return BodyOutcome::Disconnected;
            }
        }
    }
    /// Record a committed producer failure; E remains in the request completion policy.
    pub(crate) fn fail(&self) {
        self.settle(BodyOutcome::Failed);
    }
    /// Settles as failed with a limit code if the ordinary body is still open.
    fn fail_limit(&self, limit: OutputLimit) {
        self.state.send_if_modified(|current| {
            if *current == BodyOutcome::Open {
                self.armed
                    .limit
                    .store(limit.code(), std::sync::atomic::Ordering::Release);
                *current = BodyOutcome::Failed;
                true
            } else {
                false
            }
        });
    }
    /// Returns the named limit when limit failure was recorded.
    fn output_limit(&self) -> Option<OutputLimit> {
        OutputLimit::from_code(self.armed.limit.load(std::sync::atomic::Ordering::Acquire))
    }
    /// Publish one terminal transition; concurrent Drop cannot replace completion.
    fn settle(&self, outcome: BodyOutcome) {
        let changed = self.state.send_if_modified(|current| {
            if *current == BodyOutcome::Open {
                *current = outcome;
                true
            } else {
                false
            }
        });
        if changed
            && outcome == BodyOutcome::Disconnected
            && self.armed.armed.load(std::sync::atomic::Ordering::Acquire)
        {
            let _ = self.armed.cancellation.request();
        }
    }
}
/// Internal signal; the public ordinary `BodyCompletion` contract remains unchanged.
pub enum BodySignal {
    /// Ordinary shared completion and cancellation state.
    Ordinary(
        /// Shared completion state with its native notification and cancellation handles.
        BodyCompletion,
    ),
    /// Completion record admitted from the selected startup pool.
    Prepared(
        /// Counted reference to the selected prepared completion slot.
        crate::prepared_body_completion::BodyRef,
    ),
}
/// Admitted waiter for either ordinary or prepared body completion.
/// The prepared form retains its physical listener and completion record.
pub enum BodySignalWait {
    /// Ordinary completion owner used as its observation waiter.
    Ordinary(
        /// Shared completion handle used to wait for publication.
        BodyCompletion,
    ),
    /// Preadmitted latch waiter retaining the prepared completion record.
    Prepared(
        /// Listener admitted for the selected prepared completion record.
        crate::prepared_body_completion::BodyWait,
    ),
}
/// Request extension retaining the selected prepared completion pool and cleanup policy.
/// A failed pool or cleanup retention remains explicit through subsequent extension clones.
pub struct BodyPoolAccess<E: Send + 'static>(
    /// Selected body pool, or the error that prevented retaining it.
    pub(crate) Result<crate::prepared_body_completion::BodyPoolOwner, effect::memory::MemoryError>,
    /// Cleanup configuration shared with writers from the selected pool.
    pub(crate) Result<effect::PreparedCleanupConfig<E>, effect::memory::MemoryError>,
);
impl<E: Send + 'static> Clone for BodyPoolAccess<E> {
    /// Retains the pool and cleanup config when possible and preserves any retention error.
    fn clone(&self) -> Self {
        Self(
            self.0
                .as_ref()
                .map_err(|error| *error)
                .and_then(crate::prepared_body_completion::BodyPoolOwner::try_clone),
            self.1
                .as_ref()
                .map_err(|error| *error)
                .and_then(effect::PreparedCleanupConfig::try_clone),
        )
    }
}
impl BodySignalWait {
    /// Retains the underlying completion signal independently of this waiter.
    pub(crate) fn signal(&self) -> Result<BodySignal, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(completion) => Ok(BodySignal::Ordinary(completion.clone())),
            Self::Prepared(wait) => Ok(BodySignal::Prepared(wait.signal()?)),
        }
    }
    /// Consumes the waiter and returns the observed terminal outcome.
    pub(crate) async fn wait(self) -> BodyOutcome {
        match self {
            Self::Ordinary(completion) => completion.wait().await,
            Self::Prepared(wait) => wait.await,
        }
    }
}
impl BodySignal {
    /// Shares ordinary ownership or fallibly retains the prepared record.
    pub(crate) fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(completion) => Ok(Self::Ordinary(completion.clone())),
            Self::Prepared(completion) => Ok(Self::Prepared(completion.try_clone()?)),
        }
    }

    /// Creates a native completion signal using the request cancellation capability.
    pub(crate) fn ordinary(cancellation: Cancellation) -> Self {
        Self::Ordinary(BodyCompletion::new(cancellation))
    }
    /// Admits an independent waiter from the selected completion mechanism.
    pub(crate) fn admit_wait(&self) -> Result<BodySignalWait, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(completion) => Ok(BodySignalWait::Ordinary(completion.clone())),
            Self::Prepared(completion) => completion.admit_wait().map(BodySignalWait::Prepared),
        }
    }
    /// Allows disconnection to request cancellation after response commitment.
    pub(crate) fn arm(&self) {
        match self {
            Self::Ordinary(completion) => completion.arm(),
            Self::Prepared(completion) => completion.arm(),
        }
    }
    /// Observes the selected completion mechanism's current delivery outcome.
    pub(crate) fn outcome(&self) -> BodyOutcome {
        match self {
            Self::Ordinary(completion) => completion.outcome(),
            Self::Prepared(completion) => completion.outcome(),
        }
    }
    /// Records producer failure if the body has yet to settle.
    pub(crate) fn fail(&self) {
        match self {
            Self::Ordinary(completion) => completion.fail(),
            Self::Prepared(completion) => completion.settle(BodyOutcome::Failed),
        }
    }
    /// Records the named enforced output limit and signals completion failure.
    pub(crate) fn fail_limit(&self, limit: OutputLimit) {
        match self {
            Self::Ordinary(c) => c.fail_limit(limit),
            Self::Prepared(c) => c.fail_limit(limit),
        }
    }
    /// Reads the first output-limit failure from the selected completion mechanism.
    pub(crate) fn output_limit(&self) -> Option<OutputLimit> {
        match self {
            Self::Ordinary(c) => c.output_limit(),
            Self::Prepared(c) => c.output_limit(),
        }
    }
    /// Forwards a terminal outcome to the selected completion mechanism.
    fn settle(&self, outcome: BodyOutcome) {
        match self {
            Self::Ordinary(completion) => completion.settle(outcome),
            Self::Prepared(completion) => completion.settle(outcome),
        }
    }
}
/// Preadmitted completion, waiter, optional channel and typed cleanup resources for one body.
pub struct BodyAdmission<E: Send + 'static> {
    /// Published prepared completion owner for the body.
    pub(crate) completion: crate::prepared_body_completion::BodyRef,
    /// Preadmitted physical waiter to observe body settlement.
    pub(crate) wait: crate::prepared_body_completion::BodyWait,
    /// Optional prepared channel reserved before producer startup.
    pub(crate) channel: Option<crate::prepared_streaming_channel::BodyChannelVacancy>,
    /// Optional typed exit mapping and cleanup resources for channel settlement.
    pub(crate) resources: Option<crate::prepared_body_completion::PreparedBodyExitResources<E>>,
}
#[must_use]
/// Consume prepared admission into its completion signal and waiter.
///
/// Without admission, create an ordinary completion bound to the supplied cancellation;
/// unused channel and exit resources retire before the pair is returned.
pub fn admitted_signal<E: Send + 'static>(
    cancellation: Cancellation,
    admission: Option<BodyAdmission<E>>,
) -> (BodySignal, BodySignalWait) {
    if let Some(BodyAdmission {
        completion,
        wait,
        channel,
        resources,
    }) = admission
    {
        drop(channel);
        drop(resources);
        (
            BodySignal::Prepared(completion),
            BodySignalWait::Prepared(wait),
        )
    } else {
        let completion = BodyCompletion::new(cancellation);
        (
            BodySignal::Ordinary(completion.clone()),
            BodySignalWait::Ordinary(completion),
        )
    }
}
/// Pending native frame plus producer acknowledgment; no detached producer task exists.
struct Delivery {
    /// Frame moves from producer to transport without copying data.
    frame: Frame<Bytes>,
    /// Producer may advance only after the consumer pulls this frame.
    accepted: oneshot::Sender<()>,
}
/// Shared writer state. Finishing removes its sender even if a writer handle was shared.
struct WriterState {
    /// Native frame sender exists only while the body program is active.
    sender: Mutex<Option<mpsc::Sender<Delivery>>>,
    /// Explicit per-write and queue limits.
    policy: BodyPolicy,
}
/// Effect-owned bounded body writer; handles share only one checked native sink.
pub struct BodyWriter<E: Send + 'static, R: Send + Sync + 'static> {
    /// Single sink owner shared with generated callbacks.
    state: WriterStorage<E, R>,
    /// Explicit native-input to application error mapping.
    map_error: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    /// R remains the sole application/provider selector.
    environment: PhantomData<fn() -> R>,
}
/// Prepared channel writer, cleanup configuration, chunk policy and optional construction storage.
struct PreparedWriterState<E: Send + 'static, R: Send + Sync + 'static> {
    /// Writer retaining the selected prepared channel.
    writer: crate::prepared_streaming_channel::Writer,
    /// Prepared cleanup configuration also used by sink adapters.
    cleanup: effect::PreparedCleanupConfig<E>,
    /// Policy that limits accepted chunks for this writer.
    policy: BodyPolicy,
    /// Optional prepared construction storage framing writer effects.
    storage: Option<effect::EffectConstruction<R, E>>,
}
/// The native or prepared sink state selected for response streaming.
enum WriterStorage<E: Send + 'static, R: Send + Sync + 'static> {
    /// Uses the ordinary writer state and native delivery channel.
    Ordinary(
        /// Shared state retaining the writer's native delivery sender.
        Arc<WriterState>,
    ),
    /// Writer using preadmitted delivery and cleanup storage (or deferred retention refusal).
    Prepared(Result<PreparedWriterState<E, R>, effect::memory::MemoryError>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for WriterStorage<E, R> {
    /// Shares the selected writer state without moving queued body data.
    fn clone(&self) -> Self {
        match self {
            Self::Ordinary(state) => Self::Ordinary(state.clone()),
            Self::Prepared(state) => {
                Self::Prepared(state.as_ref().map_err(|e| *e).and_then(|state| {
                    Ok(PreparedWriterState {
                        writer: state.writer.try_clone()?,
                        cleanup: state.cleanup.try_clone()?,
                        policy: state.policy,
                        storage: state
                            .storage
                            .as_ref()
                            .map(effect::EffectConstruction::try_clone)
                            .transpose()?,
                    })
                }))
            }
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for BodyWriter<E, R> {
    /// Share sink ownership without cloning E or body payloads.
    fn clone(&self) -> Self {
        Self {
            state: self.state.clone(),
            map_error: self.map_error.clone(),
            environment: PhantomData,
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> BodyWriter<E, R> {
    /// Borrow prepared effect construction storage attached to this writer, when present.
    pub(crate) const fn storage(&self) -> Option<&effect::EffectConstruction<R, E>> {
        match &self.state {
            WriterStorage::Prepared(Ok(state)) => state.storage.as_ref(),
            WriterStorage::Ordinary(_) | WriterStorage::Prepared(Err(_)) => None,
        }
    }
    /// Reserves a JSON sink from a prepared writer with prepared byte backing.
    pub(crate) fn reserve_json_writer(
        &self,
        policy: effect::JsonWriterPolicy,
    ) -> Result<
        effect::PreparedJsonWriterSinkReservation<NativeJsonSink>,
        effect::memory::MemoryError,
    > {
        match &self.state {
            WriterStorage::Prepared(Ok(state)) => {
                state
                    .writer
                    .bytes_pool()
                    .ok_or(effect::memory::MemoryError::MissingRuntimeStorage)?;
                state
                    .writer
                    .json_writers()
                    .ok_or(effect::memory::MemoryError::MissingRuntimeStorage)?
                    .reserve_sink(policy)
            }
            WriterStorage::Prepared(Err(error)) => Err(*error),
            WriterStorage::Ordinary(_) => Err(effect::memory::MemoryError::UnsupportedRunContract),
        }
    }
    /// Move one owned chunk into an awaited write. Reusing this one-shot Effect is a core defect.
    pub fn write(&self, bytes: Bytes) -> Effect<(), E, R> {
        match &self.state {
            WriterStorage::Ordinary(state) => {
                let state = state.clone();
                let map = self.map_error.clone();
                effect_try_future! { once; body: move |_| async move {
                    if bytes.len() > state.policy.chunk_bytes.get() { return Err(ServerError::Limit("response chunk bytes".into())); }
                    send_frame(&state, Frame::data(bytes)).await
                }, on_error: move |error| map(error), }
            }
            WriterStorage::Prepared(state) => {
                let map = self.map_error.clone();
                let (writer, cleanup, policy, storage) =
                    match state.as_ref().map_err(|e| *e).and_then(|state| {
                        Ok((
                            state.writer.try_clone()?,
                            state.cleanup.try_clone()?,
                            state.policy,
                            state.storage.as_ref(),
                        ))
                    }) {
                        Ok(retained) => retained,
                        Err(error) => {
                            return crate::endpoint::from_result_in(
                                state.as_ref().ok().and_then(|s| s.storage.as_ref()),
                                Err(map(ServerError::Memory(error))),
                            );
                        }
                    };
                crate::endpoint::native_once_in(storage, move |_, _| async move {
                    let mapper = match effect::effect_future! { exit_mapper_admit; cleanup: &cleanup, } {
                        Ok(mapper) => mapper,
                        Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
                    };
                    let permit = match writer.begin() {
                        Ok(permit) => permit,
                        Err(effect::memory::MemoryError::Closed) => {
                            return Exit::Fail(map(ServerError::Disconnected));
                        }
                        Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
                    };
                    if bytes.len() > policy.chunk_bytes.get() {
                        return Exit::Fail(map(ServerError::Limit("response chunk bytes".into())));
                    }
                    match permit.send(Frame::data(bytes)).await {
                        crate::prepared_streaming_channel::WriteStatus::Accepted => {
                            Exit::Success(())
                        }
                        crate::prepared_streaming_channel::WriteStatus::Disconnected => {
                            Exit::Fail(map(ServerError::Disconnected))
                        }
                        crate::prepared_streaming_channel::WriteStatus::QueueFailed(exit) => {
                            effect::effect_future! { exit_mapper_map; mapper: mapper, outcome: exit, on_error: |_| map(ServerError::Disconnected), }
                        }
                    }
                })
            }
        }
    }
    /// Transfer a region byte owner into an awaited write without copying.
    /// The native Bytes bridge allocates one owner control.
    pub fn write_lease(&self, view: effect::memory::BufferView<'static>) -> Effect<(), E, R> {
        self.write(Bytes::from_owner(view))
    }
    /// Transfer a prepared native frame into an awaited write.
    pub fn write_frame(&self, frame: crate::PreparedNativeFrame) -> Effect<(), E, R> {
        self.write(frame.into_bytes())
    }
    /// Flush at a native polling boundary. HTTP framing/coalescing remains transport-owned.
    pub fn flush(&self) -> Effect<(), E, R> {
        self.write(Bytes::new())
    }
    /// Move terminal HTTP trailers into the native body, preserving repeated fields.
    pub fn trailers(&self, trailers: HeaderMap) -> Effect<(), E, R> {
        if trailers.is_empty() {
            return self.storage().map_or_else(
                || effect_sync! { body: || (), },
                |storage| effect_sync! { storage: storage, body: || (), },
            );
        }
        match &self.state {
            WriterStorage::Ordinary(state) => {
                let state = state.clone();
                let map = self.map_error.clone();
                effect_try_future! { once; body: move |_| async move { send_frame(&state, Frame::trailers(trailers)).await }, on_error: move |error| map(error), }
            }
            WriterStorage::Prepared(state) => {
                let map = self.map_error.clone();
                let (writer, cleanup, storage) =
                    match state.as_ref().map_err(|e| *e).and_then(|state| {
                        Ok((
                            state.writer.try_clone()?,
                            state.cleanup.try_clone()?,
                            state.storage.as_ref(),
                        ))
                    }) {
                        Ok(retained) => retained,
                        Err(error) => {
                            return crate::endpoint::from_result_in(
                                state.as_ref().ok().and_then(|s| s.storage.as_ref()),
                                Err(map(ServerError::Memory(error))),
                            );
                        }
                    };
                crate::endpoint::native_once_in(storage, move |_, _| async move {
                    let mapper = match effect::effect_future! { exit_mapper_admit; cleanup: &cleanup, } {
                        Ok(mapper) => mapper,
                        Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
                    };
                    let permit = match writer.begin() {
                        Ok(permit) => permit,
                        Err(effect::memory::MemoryError::Closed) => {
                            return Exit::Fail(map(ServerError::Disconnected));
                        }
                        Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
                    };
                    match permit.send(Frame::trailers(trailers)).await {
                        crate::prepared_streaming_channel::WriteStatus::Accepted => {
                            Exit::Success(())
                        }
                        crate::prepared_streaming_channel::WriteStatus::Disconnected => {
                            Exit::Fail(map(ServerError::Disconnected))
                        }
                        crate::prepared_streaming_channel::WriteStatus::QueueFailed(exit) => {
                            effect::effect_future! { exit_mapper_map; mapper: mapper, outcome: exit, on_error: |_| map(ServerError::Disconnected), }
                        }
                    }
                })
            }
        }
    }
    /// Emit a checked SSE record with LF framing and no injected field lines.
    pub fn sse(&self, record: SseRecord, policy: SsePolicy) -> Effect<(), E, R> {
        if let WriterStorage::Prepared(state) = &self.state {
            let map = self.map_error.clone();
            let (writer, cleanup, body_policy, storage) =
                match state.as_ref().map_err(|e| *e).and_then(|state| {
                    Ok((
                        state.writer.try_clone()?,
                        state.cleanup.try_clone()?,
                        state.policy,
                        state.storage.as_ref(),
                    ))
                }) {
                    Ok(retained) => retained,
                    Err(error) => {
                        return crate::endpoint::from_result_in(
                            state.as_ref().ok().and_then(|s| s.storage.as_ref()),
                            Err(map(ServerError::Memory(error))),
                        );
                    }
                };
            return crate::endpoint::native_once_in(storage, move |_, _| async move {
                let Some(pool) = writer.bytes_pool() else {
                    return Exit::Fail(map(ServerError::Memory(
                        effect::memory::MemoryError::MissingRuntimeStorage,
                    )));
                };
                let len = match record.prepared_len(policy) {
                    Ok(len) => len,
                    Err(error) => return Exit::Fail(map(error)),
                };
                let mapper = match effect::effect_future! { exit_mapper_admit; cleanup: &cleanup, } {
                    Ok(mapper) => mapper,
                    Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
                };
                let permit = match writer.begin() {
                    Ok(permit) => permit,
                    Err(effect::memory::MemoryError::Closed) => {
                        return Exit::Fail(map(ServerError::Disconnected));
                    }
                    Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
                };
                if len > body_policy.chunk_bytes.get() {
                    return Exit::Fail(map(ServerError::Limit("response chunk bytes".into())));
                }
                let bytes = match pool.try_fill(len, |output| record.prepared_encode(output)) {
                    Ok(bytes) => bytes,
                    Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
                };
                match permit.send(Frame::data(bytes)).await {
                    crate::prepared_streaming_channel::WriteStatus::Accepted => Exit::Success(()),
                    crate::prepared_streaming_channel::WriteStatus::Disconnected => {
                        Exit::Fail(map(ServerError::Disconnected))
                    }
                    crate::prepared_streaming_channel::WriteStatus::QueueFailed(exit) => {
                        effect::effect_future! { exit_mapper_map; mapper: mapper, outcome: exit, on_error: |_| map(ServerError::Disconnected), }
                    }
                }
            });
        }
        let writer = self.clone();
        let map = self.map_error.clone();
        effect! {
            bind;
            program: effect_from_result! { once; result: record.frame(policy).map_err(|error| map(error)), },
            body: move |bytes| crate::stream! { write; writer: writer, bytes: bytes, },
        }
    }
    /// Close producer access; the effect still awaits the native body's terminal poll.
    pub(crate) fn finish(&self) {
        match &self.state {
            WriterStorage::Ordinary(state) => {
                let sender = state
                    .sender
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take();
                drop(sender);
            }
            WriterStorage::Prepared(Ok(state)) => state.writer.finish(),
            WriterStorage::Prepared(Err(_)) => {}
        }
    }
}
/// Send one frame and await native acceptance before the next producer step.
async fn send_frame(state: &WriterState, frame: Frame<Bytes>) -> Result<(), ServerError> {
    let sender = state
        .sender
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone()
        .ok_or(ServerError::Disconnected)?;
    let (accepted, wait) = oneshot::channel();
    sender
        .send(Delivery { frame, accepted })
        .await
        .map_err(|_| ServerError::Disconnected)?;
    wait.await.map_err(|_| ServerError::Disconnected)
}
/// Native body retained by axum; Drop only signals cancellation to its managed owner.
struct DeliveryBody {
    /// Receiver drives producer progress one frame at a time.
    receiver: mpsc::Receiver<Delivery>,
    /// Native terminal error/EOF is published at most once.
    ended: bool,
    /// Terminal delivery signal observed by the enclosing request Effect.
    completion: BodySignal,
}
impl HttpBody for DeliveryBody {
    /// Native encoded bytes, moved rather than copied.
    type Data = Bytes;
    /// Body failure terminates a committed response; E stays in request policy.
    type Error = std::io::Error;
    /// Pull one producer frame, acknowledging its backpressure boundary.
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, Self::Error>>> {
        if self.ended {
            return Poll::Ready(None);
        }
        match self.receiver.poll_recv(cx) {
            Poll::Ready(Some(delivery)) => {
                let _ = delivery.accepted.send(());
                Poll::Ready(Some(Ok(delivery.frame)))
            }
            Poll::Ready(None) => {
                self.ended = true;
                if self.completion.outcome() == BodyOutcome::Failed {
                    Poll::Ready(Some(Err(std::io::Error::other(
                        "committed response body failed",
                    ))))
                } else {
                    self.completion.settle(BodyOutcome::Completed);
                    Poll::Ready(None)
                }
            }
            Poll::Pending => Poll::Pending,
        }
    }
    /// Completion is explicit; queue emptiness alone is not terminal delivery.
    fn is_end_stream(&self) -> bool {
        self.ended
    }
    /// A streaming program has no truthful finite size hint.
    fn size_hint(&self) -> SizeHint {
        SizeHint::default()
    }
}
impl Drop for DeliveryBody {
    /// Signal disconnection; host/request ownership performs asynchronous cleanup.
    fn drop(&mut self) {
        self.completion.settle(BodyOutcome::Disconnected);
    }
}
/// Allocation-free marker for an already recorded native channel failure.
#[derive(Debug)]
struct PreparedBodyFailure;
impl std::fmt::Display for PreparedBodyFailure {
    /// Formats the marker for a body failure retained by the prepared channel.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("prepared body failed")
    }
}
impl std::error::Error for PreparedBodyFailure {}
/// The prepared receiver retains queue and acknowledgement owners through pull.
struct PreparedDeliveryBody {
    /// Native consumer side of the prepared channel, including pull acknowledgment.
    receiver: crate::prepared_streaming_channel::NativeReceiver,
    /// Delivery outcome shared with the request owner.
    completion: BodySignal,
    /// Whether the native body has already observed terminal channel state.
    ended: bool,
}
impl HttpBody for PreparedDeliveryBody {
    /// Native frame payload pulled from the prepared channel.
    type Data = Bytes;
    /// Marker for a failure whose details are held by the channel.
    type Error = PreparedBodyFailure;
    /// Pulls prepared frames and settles completion when the channel ends or fails.
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, Self::Error>>> {
        if self.ended {
            return Poll::Ready(None);
        }
        match self.receiver.poll_pull(cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(crate::prepared_streaming_channel::Pull::Item(frame)) => {
                Poll::Ready(Some(Ok(frame)))
            }
            Poll::Ready(crate::prepared_streaming_channel::Pull::End) => {
                self.ended = true;
                if self.completion.outcome() == BodyOutcome::Failed {
                    Poll::Ready(Some(Err(PreparedBodyFailure)))
                } else {
                    self.completion.settle(BodyOutcome::Completed);
                    Poll::Ready(None)
                }
            }
            Poll::Ready(crate::prepared_streaming_channel::Pull::Failed) => {
                self.ended = true;
                self.completion.fail();
                Poll::Ready(Some(Err(PreparedBodyFailure)))
            }
        }
    }
    /// Reports whether terminal channel state has been observed.
    fn is_end_stream(&self) -> bool {
        self.ended
    }
    /// Returns the default byte estimate for the incremental body.
    fn size_hint(&self) -> SizeHint {
        SizeHint::default()
    }
}
impl Drop for PreparedDeliveryBody {
    /// Signals disconnect while preserving any already recorded outcome.
    fn drop(&mut self) {
        self.completion.settle(BodyOutcome::Disconnected);
    }
}
/// Split an admitted channel into its native body, Effect writer and settlement owners.
/// Body polling acknowledges accepted frames; no producer is started here.
///
/// # Errors
///
/// Returns the regional writer retention refusal if the prepared channel writer
/// cannot be shared.
#[allow(clippy::type_complexity)]
pub fn prepared_channel<E: Send + 'static, R: Send + Sync + 'static>(
    policy: BodyPolicy,
    map_error: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    completion: BodySignal,
    vacancy: crate::prepared_streaming_channel::BodyChannelVacancy,
    cleanup: effect::PreparedCleanupConfig<E>,
    storage: Option<effect::EffectConstruction<R, E>>,
) -> Result<
    (
        Body,
        BodyWriter<E, R>,
        crate::prepared_streaming_channel::Writer,
        crate::prepared_streaming_channel::SettlementWait,
    ),
    effect::memory::MemoryError,
> {
    let (receiver, writer, settlement) = vacancy.split();
    let handle_writer = writer.try_clone()?;
    let body = Body::new(PreparedDeliveryBody {
        receiver,
        completion,
        ended: false,
    });
    let handle = BodyWriter {
        state: WriterStorage::Prepared(Ok(PreparedWriterState {
            writer: handle_writer,
            cleanup,
            policy,
            storage,
        })),
        map_error,
        environment: PhantomData,
    };
    Ok((body, handle, writer, settlement))
}
#[derive(Debug)]
/// Native body failure or an explicitly enforced response output limit.
pub enum ObservedBodyError {
    /// Original native response-body error.
    Native(
        /// Native body error retained for the caller.
        axum::Error,
    ),
    /// Response byte or time bound reached by the observer.
    Limit(
        /// Configured byte or time limit reported by the observer.
        OutputLimit,
    ),
}
impl std::fmt::Display for ObservedBodyError {
    /// Displays the native error or reports the configured output limit.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Native(error) => write!(f, "{error}"),
            Self::Limit(limit) => write!(f, "output limit exceeded: {limit:?}"),
        }
    }
}
impl std::error::Error for ObservedBodyError {
    /// Exposes the underlying error when failure came from the native body.
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Native(error) => Some(error),
            Self::Limit(_) => None,
        }
    }
}
/// Lightweight response-limit wrapper for immediate fast-dispatch replies without completion signals.
#[allow(clippy::redundant_pub_crate)] // Keep excluded from lib.rs's `pub use body::*;`.
pub(crate) struct LimitedBody {
    /// Underlying native response body.
    pub(crate) body: Body,
    /// Selected data-frame and trailer limits checked on each yielded frame.
    pub(crate) limits: PreparedResponseLimits,
    /// Whether a limit violation has already terminated delivery.
    pub(crate) failed: bool,
}
impl HttpBody for LimitedBody {
    type Data = Bytes;
    type Error = ObservedBodyError;
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, Self::Error>>> {
        if self.failed {
            return Poll::Ready(None);
        }
        match Pin::new(&mut self.body).poll_frame(cx) {
            Poll::Ready(None) => Poll::Ready(None),
            Poll::Ready(Some(Err(error))) => {
                Poll::Ready(Some(Err(ObservedBodyError::Native(error))))
            }
            Poll::Ready(Some(Ok(frame))) => {
                let error = if frame
                    .data_ref()
                    .is_some_and(|data| data.len() > self.limits.data_frame_bytes)
                {
                    Some(OutputLimit::DataFrameBytes)
                } else {
                    frame.trailers_ref().and_then(|headers| {
                        check_output_headers(
                            headers,
                            self.limits.trailer_fields,
                            self.limits.trailer_bytes,
                            OutputLimit::TrailerFields,
                            OutputLimit::TrailerBytes,
                        )
                        .err()
                    })
                };
                if let Some(error) = error {
                    self.failed = true;
                    drop(frame);
                    let body = std::mem::replace(&mut self.body, Body::empty());
                    drop(body);
                    Poll::Ready(Some(Err(ObservedBodyError::Limit(error))))
                } else {
                    Poll::Ready(Some(Ok(frame)))
                }
            }
            Poll::Pending => Poll::Pending,
        }
    }
    fn is_end_stream(&self) -> bool {
        self.failed || self.body.is_end_stream()
    }
    fn size_hint(&self) -> SizeHint {
        self.body.size_hint()
    }
}
/// Wrap any native body so response construction cannot prematurely finalize its resources.
pub struct ObservedBody {
    /// Native body remains the authoritative data/trailer producer.
    pub(crate) body: Body,
    /// Shared lifecycle gate retained by the request owner.
    pub(crate) completion: BodySignal,
    /// Optional limits checked on native response production.
    pub(crate) limits: Option<PreparedResponseLimits>,
    /// Whether an output-limit failure already terminated delivery.
    pub(crate) failed: bool,
}
impl HttpBody for ObservedBody {
    /// Native body output remains bytes.
    type Data = Bytes;
    /// Preserve native body failures at the committed transport boundary.
    type Error = ObservedBodyError;
    /// Forward frames and publish only actual terminal consumption.
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, Self::Error>>> {
        if self.failed {
            return Poll::Ready(None);
        }
        match Pin::new(&mut self.body).poll_frame(cx) {
            Poll::Ready(None) => {
                self.completion.settle(BodyOutcome::Completed);
                Poll::Ready(None)
            }
            Poll::Ready(Some(Err(error))) => {
                self.completion.settle(BodyOutcome::Failed);
                Poll::Ready(Some(Err(ObservedBodyError::Native(error))))
            }
            Poll::Ready(Some(Ok(frame))) => {
                let error = self.limits.and_then(|limits| {
                    if frame
                        .data_ref()
                        .is_some_and(|data| data.len() > limits.data_frame_bytes)
                    {
                        return Some(OutputLimit::DataFrameBytes);
                    }
                    frame.trailers_ref().and_then(|headers| {
                        check_output_headers(
                            headers,
                            limits.trailer_fields,
                            limits.trailer_bytes,
                            OutputLimit::TrailerFields,
                            OutputLimit::TrailerBytes,
                        )
                        .err()
                    })
                });
                if let Some(error) = error {
                    self.failed = true;
                    self.completion.fail_limit(error);
                    drop(frame);
                    let body = std::mem::replace(&mut self.body, Body::empty());
                    drop(body);
                    Poll::Ready(Some(Err(ObservedBodyError::Limit(error))))
                } else {
                    Poll::Ready(Some(Ok(frame)))
                }
            }
            Poll::Pending => Poll::Pending,
        }
    }
    /// Native empty bodies complete immediately when mounted, with no pending data to deliver.
    fn is_end_stream(&self) -> bool {
        self.failed || self.body.is_end_stream()
    }
    /// Preserve native finite-body sizing.
    fn size_hint(&self) -> SizeHint {
        self.body.size_hint()
    }
}
impl Drop for ObservedBody {
    /// Signal only an unfinished native body; cleanup remains managed asynchronous work.
    fn drop(&mut self) {
        self.completion.settle(if self.body.is_end_stream() {
            BodyOutcome::Completed
        } else {
            BodyOutcome::Disconnected
        });
    }
}
/// Build a native body and a bounded writer sharing one lifecycle gate.
///
/// # Errors
///
/// Returns the completion ownership refusal if its signal cannot be retained,
/// or `CollectionReservationFailed` if the frame capacity exceeds Tokio's
/// supported channel bound, before constructing the native body channel.
pub fn channel<E: Send + 'static, R: Send + Sync + 'static>(
    policy: BodyPolicy,
    map_error: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    completion: BodySignal,
) -> Result<(Body, BodyWriter<E, R>, BodySignal), effect::memory::MemoryError> {
    let delivered = completion.try_clone()?;
    if policy.frames.get() > tokio::sync::Semaphore::MAX_PERMITS {
        return Err(effect::memory::MemoryError::CollectionReservationFailed);
    }
    let (sender, receiver) = mpsc::channel(policy.frames.get());
    let writer = BodyWriter {
        state: WriterStorage::Ordinary(Arc::new(WriterState {
            sender: Mutex::new(Some(sender)),
            policy,
        })),
        map_error,
        environment: PhantomData,
    };
    Ok((
        Body::new(DeliveryBody {
            receiver,
            ended: false,
            completion: delivered,
        }),
        writer,
        completion,
    ))
}
/// Deferred server-body program; native sink execution belongs to the enclosing request scope.
pub struct BodyProgram<E: Send + 'static, R: Send + Sync + 'static> {
    /// Scope-aware callback, sharing descriptions only.
    body: Arc<BodyFactory<E, R>>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for BodyProgram<E, R> {
    /// Share a reusable body description, never a running producer.
    fn clone(&self) -> Self {
        Self {
            body: self.body.clone(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> BodyProgram<E, R> {
    /// Describe an extracted writer callback without executing it.
    pub fn new(
        body: impl Fn(BodyWriter<E, R>) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Self {
        Self {
            body: Arc::new(move |writer, _| body(writer)),
        }
    }
    /// Generated inline body uses the same Effect/resource binder under the request owner.
    #[doc(hidden)]
    pub fn from_body<F>(
        factory: impl Fn(BodyWriter<E, R>, effect::__private::MacroContext<E, R>) -> F
        + Send
        + Sync
        + 'static,
    ) -> Self
    where
        F: Future<Output = Result<(), Exit<(), E>>> + Send + 'static,
    {
        let factory = Arc::new(factory);
        Self {
            body: Arc::new(move |writer, scope| {
                let factory = factory.clone();
                effect::__private::ScopedBody::from_body(move |context| {
                    factory(writer.clone(), context)
                })
                .evaluate(scope)
            }),
        }
    }
    /// Adapt a core pull-driven stream without collecting it or changing its resource owner.
    /// Pull failures retain their typed error, defect, interruption or ordered finalization.
    pub fn source<A: Send + 'static>(
        source: Stream<A, E, R>,
        write: impl Fn(A, BodyWriter<E, R>) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Self {
        let write = Arc::new(write);
        Self {
            body: Arc::new(move |writer, scope| {
                let write = write.clone();
                if let Some(storage) = writer.storage() {
                    let outer_storage = match storage.try_clone() {
                        Ok(s) => s,
                        Err(error) => {
                            let err = (writer.map_error)(ServerError::Memory(error));
                            return effect_from_result! { once; storage: storage, result: Err(err), };
                        }
                    };
                    let inner_storage = match storage.try_clone() {
                        Ok(s) => s,
                        Err(error) => {
                            let err = (writer.map_error)(ServerError::Memory(error));
                            return effect_from_result! { once; storage: storage, result: Err(err), };
                        }
                    };
                    return effect! {
                        bind; storage: &outer_storage,
                        program: source.open(scope),
                        body: move |reader| {
                            let write = write.clone();
                            let writer = writer.clone();
                            effect_future! {
                                exit_with_context; storage: &inner_storage,
                                body: move |env: Arc<R>, context| {
                                    let reader = reader.clone();
                                    let write = write.clone();
                                    let writer = writer.clone();
                                    pump_body_source(reader, write, writer, env, context)
                                },
                            }
                        },
                    };
                }
                effect! {
                    bind;
                    program: source.open(scope),
                    body: move |reader| {
                        let write = write.clone();
                        let writer = writer.clone();
                        effect_future! {
                            exit_with_context; body: move |env: Arc<R>, context| {
                                let reader = reader.clone();
                                let write = write.clone();
                                let writer = writer.clone();
                                pump_body_source(reader, write, writer, env, context)
                            },
                        }
                    },
                }
            }),
        }
    }
    /// Pull and write owned region byte views, retaining the backing in native DATA.
    #[must_use]
    pub fn leases(source: Stream<effect::memory::BufferView<'static>, E, R>) -> Self {
        Self::source(
            source,
            |view, writer| crate::stream! { write_lease; writer: writer, view: view, },
        )
    }
    /// Pull and write prepared native DATA without copying the frames again.
    #[must_use]
    pub fn frames(source: Stream<crate::PreparedNativeFrame, E, R>) -> Self {
        Self::source(
            source,
            |frame, writer| crate::stream! { write_frame; writer: writer, frame: frame, },
        )
    }
    /// Execute with the supplied owner; no run boundary or native task is introduced.
    pub(crate) fn execute(&self, writer: BodyWriter<E, R>, scope: Scope<E>) -> Effect<(), E, R> {
        (self.body)(writer, scope)
    }
}
/// Element writer callback driving a streaming `BodyProgram::source`.
type BodySourceWriter<A, E, R> = Arc<dyn Fn(A, BodyWriter<E, R>) -> Effect<(), E, R> + Send + Sync>;

/// Pull chunks from an opened core stream and write each element into the bounded body sink.
async fn pump_body_source<A, E, R>(
    reader: effect::StreamReader<A, E, R>,
    write: BodySourceWriter<A, E, R>,
    writer: BodyWriter<E, R>,
    env: Arc<R>,
    context: effect::NativeContext,
) -> Exit<(), E>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    loop {
        match effect::effect! {
            run_in_context;
            context: context,
            program: effect::stream! { pull; reader: reader, },
            environment: env.clone(),
        }
        .await
        {
            Exit::Success(values @ (effect::Chunk::One(_) | effect::Chunk::Values(_))) => {
                for value in values {
                    let result = effect::effect! {
                        run_in_context;
                        context: context,
                        program: write(value, writer.clone()),
                        environment: env.clone(),
                    }
                    .await;
                    if !matches!(result, Exit::Success(())) {
                        return result;
                    }
                }
            }
            Exit::Success(effect::Chunk::End) => return Exit::Success(()),
            Exit::Fail(error) => return Exit::Fail(error),
            Exit::Die(defect) => return Exit::Die(defect),
            Exit::Interrupted => return Exit::Interrupted,
            Exit::FinalizationFailed(failure) => return Exit::FinalizationFailed(failure),
        }
    }
}
/// Caller-selected maximum SSE frame and cursor bytes.
#[derive(Clone, Copy)]
pub struct SsePolicy {
    /// Complete encoded event bytes, including delimiters.
    pub frame_bytes: NonZeroUsize,
    /// Maximum `id`/Last-Event-ID UTF-8 bytes.
    pub cursor_bytes: NonZeroUsize,
}
/// Owned SSE event fields; data may contain newlines and is framed per line.
pub struct SseRecord {
    /// Optional event type; CR/LF is rejected.
    pub event: Option<String>,
    /// Optional replay cursor; NUL/CR/LF is rejected.
    pub id: Option<String>,
    /// Optional client retry duration in milliseconds per the SSE protocol.
    pub retry: Option<std::time::Duration>,
    /// Event data moved into one bounded encoded frame.
    pub data: String,
}
impl SseRecord {
    // Visit exactly the same fields and normalized data lines as `frame`.
    /// Visits the SSE wire fragments without collecting a complete frame.
    fn prepared_fragments(&self, mut visit: impl FnMut(&[u8])) {
        if let Some(event) = &self.event {
            visit(b"event: ");
            visit(event.as_bytes());
            visit(b"\n");
        }
        if let Some(id) = &self.id {
            visit(b"id: ");
            visit(id.as_bytes());
            visit(b"\n");
        }
        if let Some(retry) = self.retry {
            let mut digits = std::fmt::NumBuffer::new();
            visit(b"retry: ");
            visit(retry.as_millis().format_into(&mut digits).as_bytes());
            visit(b"\n");
        }
        let data = self.data.as_bytes();
        let mut start = 0usize;
        let mut i = 0usize;
        while let Some(&byte) = data.get(i) {
            if byte == b'\r' || byte == b'\n' {
                visit(b"data: ");
                visit(data.get(start..i).unwrap_or_default());
                visit(b"\n");
                i += 1;
                if byte == b'\r' && data.get(i) == Some(&b'\n') {
                    i += 1;
                }
                start = i;
            } else {
                i += 1;
            }
        }
        visit(b"data: ");
        visit(data.get(start..).unwrap_or_default());
        visit(b"\n\n");
    }
    /// Validates event fields and determines the exact encoded size within policy.
    ///
    /// # Errors
    ///
    /// Returns `Invalid` if fields violate SSE wire framing rules or `Limit` if the
    /// cursor or total frame exceeds `policy`.
    pub fn prepared_len(&self, policy: SsePolicy) -> Result<usize, ServerError> {
        if self
            .event
            .as_ref()
            .is_some_and(|event| event.contains(['\r', '\n']))
        {
            return Err(ServerError::Invalid("SSE event".into()));
        }
        if let Some(id) = &self.id {
            validate_cursor(id, policy)?;
        }
        let mut len = Some(0usize);
        self.prepared_fragments(|fragment| {
            len = len.and_then(|value| value.checked_add(fragment.len()));
        });
        let len = len.ok_or_else(|| ServerError::Limit("SSE frame".into()))?;
        if len > policy.frame_bytes.get() {
            return Err(ServerError::Limit("SSE frame".into()));
        }
        Ok(len)
    }
    /// Writes the prepared SSE encoding into a slice of the expected length.
    ///
    /// # Errors
    ///
    /// Returns `MemoryError::CapacityExceeded` if `output` is shorter than `prepared_len`.
    pub fn prepared_encode(&self, output: &mut [u8]) -> Result<(), effect::memory::MemoryError> {
        let mut offset = 0usize;
        let mut valid = true;
        self.prepared_fragments(|fragment| {
            if let Some(end) = offset.checked_add(fragment.len())
                && let Some(target) = output.get_mut(offset..end)
            {
                target.copy_from_slice(fragment);
                offset = end;
            } else {
                valid = false;
            }
        });
        if valid && offset == output.len() {
            Ok(())
        } else {
            Err(effect::memory::MemoryError::InvalidRange)
        }
    }
    /// Encode an SSE event without hidden retries, event names or cursor defaults.
    ///
    /// # Errors
    ///
    /// Returns `Invalid` for an event containing line breaks or an invalid cursor,
    /// or `Limit` if cursor or encoded-frame bytes exceed the selected policy.
    pub fn frame(self, policy: SsePolicy) -> Result<Bytes, ServerError> {
        let mut output = String::new();
        if let Some(event) = self.event {
            if event.contains(['\r', '\n']) {
                return Err(ServerError::Invalid("SSE event".into()));
            }
            output.push_str("event: ");
            output.push_str(&event);
            output.push('\n');
        }
        if let Some(id) = self.id {
            validate_cursor(&id, policy)?;
            output.push_str("id: ");
            output.push_str(&id);
            output.push('\n');
        }
        if let Some(retry) = self.retry {
            use std::fmt::Write as _;
            // String's fmt::Write implementation cannot return a formatting refusal.
            let _ = writeln!(&mut output, "retry: {}", retry.as_millis());
        }
        let mut lines = self.data.split(['\r', '\n']);
        let mut offset = 0usize;
        while let Some(line) = lines.next() {
            output.push_str("data: ");
            output.push_str(line);
            output.push('\n');
            let end = offset + line.len();
            if self.data.as_bytes().get(end) == Some(&b'\r')
                && self.data.as_bytes().get(end + 1) == Some(&b'\n')
            {
                // The empty split field between CR and LF is one delimiter,
                // matching the prepared encoder without replacement Strings.
                let _ = lines.next();
                offset = end + 2;
            } else {
                offset = end + 1;
            }
        }
        output.push('\n');
        if output.len() > policy.frame_bytes.get() {
            return Err(ServerError::Limit("SSE frame".into()));
        }
        Ok(Bytes::from(output))
    }
}
/// Validate replay cursor syntax independently of event data bounds.
fn validate_cursor(cursor: &str, policy: SsePolicy) -> Result<(), ServerError> {
    if cursor.contains(['\0', '\r', '\n']) {
        return Err(ServerError::Invalid("SSE cursor".into()));
    }
    if cursor.len() > policy.cursor_bytes.get() {
        return Err(ServerError::Limit("SSE cursor".into()));
    }
    Ok(())
}
/// Read Last-Event-ID as one checked native header rather than a lossy query string.
///
/// # Errors
///
/// Returns `Duplicate` for repeated Last-Event-ID fields, `Invalid` for
/// invalid header text or cursor characters, or `Limit` for an oversized cursor.
pub fn sse_cursor(request: &Request, policy: SsePolicy) -> Result<Option<String>, ServerError> {
    let mut values = request.headers().get_all("last-event-id").iter();
    let Some(value) = values.next() else {
        return Ok(None);
    };
    if values.next().is_some() {
        return Err(ServerError::Duplicate("Last-Event-ID".into()));
    }
    let cursor = value
        .to_str()
        .map_err(|_| ServerError::Invalid("SSE cursor".into()))?;
    validate_cursor(cursor, policy)?;
    Ok(Some(cursor.to_owned()))
}
/// Apply the SSE media type as a named protocol value, independent of caller policies.
#[must_use]
pub const fn sse_content_type() -> HeaderValue {
    HeaderValue::from_static("text/event-stream; charset=utf-8")
}

/// Checked native JSON destination. Its synchronous calls must run on R's blocking provider.
pub struct NativeJsonSink {
    /// Sink ownership selected when the body writer admits a JSON destination.
    state: JsonSinkState,
}
/// Blocking JSON output path selected from the response writer's storage.
enum JsonSinkState {
    /// Uses the ordinary writer state and native delivery channel.
    Ordinary(
        /// Shared state retaining the writer's native delivery sender.
        Arc<WriterState>,
    ),
    /// Prepared byte and delivery backing reserved before the codec runs.
    Prepared {
        /// Blocking channel authority for acknowledged prepared writes.
        sink: crate::prepared_streaming_channel::BlockingSink,
        /// Maximum bytes offered in each prepared output chunk.
        chunk_bytes: usize,
    },
}
/// Prepared failure receiver, exit mapper and cleanup capacity admitted before a JSON codec runs.
pub struct JsonWitness<E: Send + 'static> {
    /// Receiver for a retained blocking-sink failure.
    pub(crate) receiver:
        effect::PreparedReceiver<crate::prepared_streaming_channel::RawBlockingFailure>,
    /// Preadmitted mapper for the codec's typed exit.
    pub(crate) mapper: effect::PreparedExitMapper<E>,
    /// Preadmitted storage for aggregation of cleanup failures.
    pub(crate) cleanup: effect::CleanupFailures<E>,
}
impl NativeJsonSink {
    /// Creates a sink only when the selected writer uses ordinary native storage.
    pub(crate) fn ordinary_from_writer<E: Send + 'static, R: Send + Sync + 'static>(
        writer: &BodyWriter<E, R>,
    ) -> Option<Self> {
        match &writer.state {
            WriterStorage::Ordinary(state) => Some(Self {
                state: JsonSinkState::Ordinary(state.clone()),
            }),
            WriterStorage::Prepared(_) => None,
        }
    }
    /// Preadmit all prepared sink authorities before the codec runs.
    pub(crate) fn from_writer<E: Send + 'static, R: Send + Sync + 'static>(
        writer: &BodyWriter<E, R>,
    ) -> Result<(Self, Option<JsonWitness<E>>), effect::memory::MemoryError> {
        match &writer.state {
            WriterStorage::Ordinary(state) => Ok((
                Self {
                    state: JsonSinkState::Ordinary(state.clone()),
                },
                None,
            )),
            WriterStorage::Prepared(Err(error)) => Err(*error),
            WriterStorage::Prepared(Ok(state)) => {
                state
                    .writer
                    .bytes_pool()
                    .ok_or(effect::memory::MemoryError::MissingRuntimeStorage)?;
                let mapper = effect::effect_future! { exit_mapper_admit; cleanup: &state.cleanup, }?;
                let carrier = state.cleanup.reserve_failures()?;
                let (sink, receiver) = state.writer.blocking_sink()?;
                Ok((
                    Self {
                        state: JsonSinkState::Prepared {
                            sink,
                            chunk_bytes: state.policy.chunk_bytes.get(),
                        },
                    },
                    Some(JsonWitness {
                        receiver,
                        mapper,
                        cleanup: carrier,
                    }),
                ))
            }
        }
    }
}
impl effect::JsonWriterSink for NativeJsonSink {
    /// Writes chunks to the selected channel and propagates delivery refusal.
    fn write(&mut self, bytes: &[u8]) -> Result<(), effect::SchemaIssue> {
        match &mut self.state {
            JsonSinkState::Ordinary(state) => {
                let sender = state
                    .sender
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .clone()
                    .ok_or_else(json_sink_issue)?;
                for chunk in bytes.chunks(state.policy.chunk_bytes.get()) {
                    let (accepted, wait) = oneshot::channel();
                    sender
                        .blocking_send(Delivery {
                            frame: Frame::data(Bytes::copy_from_slice(chunk)),
                            accepted,
                        })
                        .map_err(|_| json_sink_issue())?;
                    wait.blocking_recv().map_err(|_| json_sink_issue())?;
                }
            }
            JsonSinkState::Prepared { sink, chunk_bytes } => {
                for chunk in bytes.chunks(*chunk_bytes) {
                    sink.write_chunk(chunk).map_err(|()| json_sink_issue())?;
                }
            }
        }
        Ok(())
    }
    /// Reports codec-side completion after the writes have been accepted.
    fn finish(&mut self) -> Result<(), effect::SchemaIssue> {
        Ok(())
    }
}
/// Typed schema failure for a disconnected/closed checked native JSON destination.
const fn json_sink_issue() -> effect::SchemaIssue {
    effect::SchemaIssue::new(effect::SchemaIssueKind::InvalidDefinition)
}

/// Append staged trailers to finite/opaque native bodies without collecting their bytes.
struct TrailerBody {
    /// Authoritative upstream native body and its original trailers.
    body: Body,
    /// Additional staged fields emitted after upstream completion.
    trailers: Option<HeaderMap>,
    /// Upstream completion has been observed; only staged trailers may remain.
    ended: bool,
}
impl HttpBody for TrailerBody {
    /// Native frames remain byte buffers.
    type Data = Bytes;
    /// Preserve upstream native failures.
    type Error = axum::Error;
    /// Forward the native body then emit the staged terminal trailer frame exactly once.
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, Self::Error>>> {
        if !self.ended {
            match Pin::new(&mut self.body).poll_frame(cx) {
                Poll::Ready(None) => self.ended = true,
                frame @ (Poll::Ready(_) | Poll::Pending) => return frame,
            }
        }
        match self.trailers.take() {
            Some(trailers) if !trailers.is_empty() => {
                Poll::Ready(Some(Ok(Frame::trailers(trailers))))
            }
            Some(_) | None => Poll::Ready(None),
        }
    }
    /// Pending staged trailers prevent an empty-body shortcut from skipping delivery.
    fn is_end_stream(&self) -> bool {
        self.ended && self.trailers.is_none()
    }
    /// Native data size is unaffected by trailers.
    fn size_hint(&self) -> SizeHint {
        self.body.size_hint()
    }
}
/// Preserve finite/opaque trailer ownership through the same completion wrapper.
pub fn with_trailers(body: Body, trailers: HeaderMap) -> Body {
    if trailers.is_empty() {
        body
    } else {
        Body::new(TrailerBody {
            body,
            trailers: Some(trailers),
            ended: false,
        })
    }
}

/// Reusable producer description under its request scope.
type BodyFactory<E, R> = dyn Fn(BodyWriter<E, R>, Scope<E>) -> Effect<(), E, R> + Send + Sync;
