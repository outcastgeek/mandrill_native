//! Transport-neutral HTTP requests, responses, and body ownership.

use crate::internal::destruction::MetadataLock;
use crate::internal::runtime;
use crate::{Cancellation, Defect, Effect, Exit, ResourceValue, Scope};
use crate::{effect, effect_future, effect_scope_acquire};
use futures_util::FutureExt;
use futures_util::future::{Either, select};
use std::future::Future;
use std::num::NonZeroUsize;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;

mod transport_future;
pub use transport_future::{PreparedTransportFuture, TransportFuture};
mod request_memory;
pub use request_memory::{
    HttpRequestBytes, HttpRequestMemory, HttpRequestMemoryCapacity, HttpRequestText,
};
mod body_memory;
mod body_owner;
pub use body_memory::{
    HttpBodyBytes, HttpBodyMemory, HttpBodyMemoryCapacity, HttpBodyReadError, HttpBodyStorage,
    HttpBodyText,
};
use body_owner::HttpBodyOwner;
mod headers;
pub use headers::{
    HttpHeaders, HttpHeadersBuilder, HttpHeadersCapacity, HttpHeadersIter, HttpHeadersMemory,
};
#[derive(Debug, PartialEq, Eq)]
/// The HTTP method selected for a transport request.
pub enum HttpMethod {
    /// Read the selected stored value.
    Get,
    /// Use the current head position of the stream.
    Head,
    /// Run this middleware stage after the handler response.
    Post,
    /// Store or replace the selected value.
    Put,
    /// Delete the selected stored value.
    Delete,
    /// Apply a partial state update.
    Patch,
    /// The encoded value is an optional value.
    Options,
    /// The request uses an extension operation. Contains `HttpRequestText`.
    Extension(HttpRequestText),
}
impl HttpMethod {
    /// # Errors
    /// Returns the actual ownership admission error if a retained regional field or descriptor cannot acquire another owner.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(match self {
            Self::Get => Self::Get,
            Self::Head => Self::Head,
            Self::Post => Self::Post,
            Self::Put => Self::Put,
            Self::Delete => Self::Delete,
            Self::Patch => Self::Patch,
            Self::Options => Self::Options,
            Self::Extension(value) => Self::Extension(value.try_clone()?),
        })
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// A validated status code returned by an HTTP transport.
pub struct HttpStatus(
    /// Numeric status code supplied by the HTTP transport.
    pub u16,
);
/// Caller-supplied timeout, size, and response handling bounds for an HTTP request.
pub struct RequestOptions {
    /// HTTP method used by this request. Type: `HttpMethod`.
    pub method: HttpMethod,
    /// HTTP fields retained in caller-provisioned immutable storage. Type: `HttpHeaders`.
    pub headers: HttpHeaders,
    /// Application body invoked by this definition. Type: `Option<HttpRequestBytes>`.
    pub body: Option<HttpRequestBytes>,
}
/// The method, target, headers, and body submitted to an HTTP transport.
pub struct HttpRequest {
    /// Target URL supplied to the HTTP transport. Type: `HttpRequestText`.
    pub url: HttpRequestText,
    /// Timeout and resource policies for this request. Type: `RequestOptions`.
    pub options: RequestOptions,
}
impl RequestOptions {
    /// # Errors
    /// Returns the actual ownership admission error if a retained regional field or descriptor cannot acquire another owner.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            method: self.method.try_clone()?,
            headers: self.headers.try_clone()?,
            body: self
                .body
                .as_ref()
                .map(HttpRequestBytes::try_clone)
                .transpose()?,
        })
    }
}
impl HttpRequest {
    /// # Errors
    /// Returns the actual ownership admission error if a retained regional field or descriptor cannot acquire another owner.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            url: self.url.try_clone()?,
            options: self.options.try_clone()?,
        })
    }
}
/// Native failure or a rejected response whose preadmitted body retirement has
/// already completed. The original capacity error remains typed and distinct.
#[derive(Debug)]
pub enum HttpTransportError {
    /// Native transport failed outside the application error channel.
    Defect(Defect),
    /// Response metadata admission failed after its native body was retired.
    Rejected(HttpResponseRejection),
}
/// Typed metadata refusal paired with the completed native retirement outcome.
/// Only the response constructor creates this record, after closing its body.
pub struct HttpResponseRejection {
    data: crate::memory::PinnedValue<'static, HttpResponseRejectionData>,
}
#[derive(Debug)]
struct HttpResponseRejectionData {
    cause: HttpResponseRejectionCause,
    retirement: Exit<(), std::convert::Infallible>,
}
#[derive(Debug)]
/// Exact reason a newly acquired response could not be exposed to its caller.
pub enum HttpResponseRejectionCause {
    /// Physical metadata or owner admission was refused.
    Memory(crate::memory::MemoryError),
    /// Response metadata processing unwound.
    Panic(Defect),
}
impl HttpResponseRejection {
    #[must_use]
    /// Borrow the original response rejection reason.
    pub fn cause(&self) -> &HttpResponseRejectionCause {
        &self.data.as_pin_ref().get_ref().cause
    }
    #[must_use]
    /// Borrow the completed native body retirement outcome.
    pub fn retirement(&self) -> &Exit<(), std::convert::Infallible> {
        &self.data.as_pin_ref().get_ref().retirement
    }
}
impl std::fmt::Debug for HttpResponseRejection {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("HttpResponseRejection")
            .field("cause", self.cause())
            .field("retirement", self.retirement())
            .finish()
    }
}
impl From<Defect> for HttpTransportError {
    fn from(defect: Defect) -> Self {
        Self::Defect(defect)
    }
}
#[derive(Debug)]
/// A typed failure from status validation, body decoding, or transport execution.
pub enum FetchFailure {
    /// Caller-funded construction or cleanup admission was refused.
    Memory(crate::memory::MemoryError),
    /// The selected transport provider failed. Retains the `Defect` detail.
    Transport(Defect),
    /// The HTTP transport or response handling failed. Retains the `HttpStatus` detail.
    Http(HttpStatus),
    /// Decoding the stored or transported value failed. Retains the `Defect` detail.
    Decode(Defect),
}
/// Methods return owned futures; implementations retain their reactor/client
/// and join admitted reads before close completes. No global HTTP client exists.
///
/// An `Arc<dyn HttpBody>` dispatches these methods through a Rust vtable;
/// callers rely on this trait contract, not on a concrete vtable layout.
pub trait HttpBody: Send + Sync + 'static {
    /// # Parameters
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `TransportFuture<HttpBodyStorage, HttpBodyReadError>`.
    /// # Errors
    /// Returns memory admission refusal before starting the read; provider read failures are returned by the admitted future.
    fn read(
        &self,
        cancellation: Cancellation,
        frames: &crate::memory::FramePool<'static>,
        destination: HttpBodyStorage,
    ) -> Result<TransportFuture<HttpBodyStorage, HttpBodyReadError>, crate::memory::MemoryError>;
    /// # Returns
    /// Type: `Result<(), Defect>`.
    /// # Errors
    /// Returns the provider defect if aborting the body fails.
    fn abort(&self) -> Result<(), Defect>;
}
/// A response body transferred together with its already-admitted native close.
///
/// The provider reserves `PreparedTransportFuture` before opening native input,
/// then binds that actual input without another allocation or capacity check.
pub struct OwnedHttpBody {
    body: HttpBodyOwner,
    closing: TransportFuture<()>,
}
impl OwnedHttpBody {
    /// Pair an acquired native body owner with its already-admitted close operation.
    pub fn new(body: Arc<dyn HttpBody>, closing: TransportFuture<()>) -> Self {
        Self {
            body: HttpBodyOwner::Native(body),
            closing,
        }
    }
    /// Transfer an immutable regional body and its already-admitted close
    /// without allocating or retaining another control after native acquisition.
    #[must_use]
    pub fn from_regional<B: HttpBody>(
        body: crate::memory::SharedFrameValue<B>,
        closing: TransportFuture<()>,
    ) -> Self {
        Self {
            body: HttpBodyOwner::regional(body),
            closing,
        }
    }
}
enum ReadFailure {
    Memory(crate::memory::MemoryError),
    Provider(Defect),
}
/// Explicit response lifetimes, concurrent reads, and observer storage.
#[derive(Clone, Copy, Debug)]
pub struct HttpResponseMemoryCapacity {
    /// Maximum simultaneously live response owners.
    pub responses: usize,
    /// Maximum concurrent reads admitted for each response.
    pub concurrent_reads: NonZeroUsize,
    /// Prepared observers waiting for response operations to drain.
    pub drain_listeners: usize,
    /// Prepared observers waiting for response cancellation.
    pub cancellation_listeners: usize,
}
/// Startup-provisioned response controls, retained by each actual read owner.
pub struct HttpResponseMemory {
    bodies: HttpBodyMemory,
    reads: crate::memory::SlotPool<'static, crate::PreparedProviderAdmission>,
    lifetimes: crate::PreparedCancellationPool,
    headers: HttpHeadersMemory,
    panics: crate::PreparedPanicPool,
    utf8: crate::PreparedUtf8DiagnosticPool,
}
impl HttpResponseMemory {
    /// # Errors
    /// Returns regional allocation, provider or cancellation preparation errors, or checked ownership admission refusal.
    pub fn prepare(
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        capacity: HttpResponseMemoryCapacity,
        headers: &HttpHeadersMemory,
        panics: &crate::PreparedPanicPool,
        utf8: &crate::PreparedUtf8DiagnosticPool,
        bodies: &HttpBodyMemory,
    ) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            reads: memory.slots(region, capacity.responses, |_| {
                crate::PreparedProviderAdmission::prepare(
                    memory,
                    region,
                    capacity.concurrent_reads,
                    capacity.drain_listeners,
                )
            })?,
            lifetimes: crate::PreparedCancellationPool::prepare(
                memory,
                region,
                capacity.responses,
                capacity.cancellation_listeners,
            )?,
            headers: headers.try_clone()?,
            panics: panics.try_clone()?,
            utf8: utf8.try_clone()?,
            bodies: bodies.try_clone()?,
        })
    }
    /// # Errors
    /// Returns the actual ownership admission error if a retained regional field or descriptor cannot acquire another owner.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            reads: self.reads.try_clone()?,
            lifetimes: self.lifetimes.try_clone()?,
            headers: self.headers.try_clone()?,
            panics: self.panics.try_clone()?,
            utf8: self.utf8.try_clone()?,
            bodies: self.bodies.try_clone()?,
        })
    }
}
/// Affine metadata and controls admitted before invoking a transport. The
/// provider moves this exact token into its response.
struct ResponseControls {
    bodies: HttpBodyMemory,
    read_panics: crate::PreparedPanicPool,
    utf8: crate::PreparedUtf8DiagnosticPool,
    abort_panic: crate::PreparedPanicReservation,
    close_panic: crate::PreparedPanicReservation,
    draining: crate::PreparedProviderDrain,
    reads: crate::memory::SharedSlot<'static, crate::PreparedProviderAdmission>,
    lifetime: Cancellation,
    future_frames: crate::memory::FramePool<'static>,
}
/// Response construction storage retaining prepared body, header, and diagnostic owners.
pub struct HttpResponseStorage {
    controls: ResponseControls,
    headers: HttpHeadersBuilder,
    retirement: crate::CleanupFailures<std::convert::Infallible>,
    fill_panic: crate::PreparedPanicReservation,
    failure_ledger: crate::CleanupFailures<std::convert::Infallible>,
    diagnostics: crate::memory::FrameAlternatives<
        'static,
        MetadataLock<Option<crate::CleanupFailures<std::convert::Infallible>>>,
        HttpResponseRejectionData,
    >,
}

impl HttpResponseStorage {
    /// Required payload layout for the response's single diagnostic frame.
    /// The frame holds the read ledger on publication or the completed rejection.
    ///
    /// # Errors
    /// Returns invalid layout if the combined size and alignment are unsupported.
    pub fn diagnostic_frame_layout() -> Result<std::alloc::Layout, crate::memory::MemoryError> {
        let ledger = std::alloc::Layout::new::<
            MetadataLock<Option<crate::CleanupFailures<std::convert::Infallible>>>,
        >();
        let rejection = std::alloc::Layout::new::<HttpResponseRejectionData>();
        std::alloc::Layout::from_size_align(
            ledger.size().max(rejection.size()),
            ledger.align().max(rejection.align()),
        )
        .map(|layout| layout.pad_to_align())
        .map_err(|_| crate::memory::MemoryError::InvalidLayout)
    }
    /// # Errors
    /// Returns actual header, diagnostic, cleanup, read-control, cancellation, frame or ownership admission refusal before transport I/O.
    pub fn reserve(
        frames: &crate::memory::FramePool<'static>,
        failures: &crate::PreparedCleanupConfig<std::convert::Infallible>,
        memory: &HttpResponseMemory,
    ) -> Result<Self, crate::memory::MemoryError> {
        let headers = memory.headers.builder()?;
        let fill_panic = memory.panics.try_reserve()?;
        let abort_panic = memory.panics.try_reserve()?;
        let close_panic = memory.panics.try_reserve()?;
        let retirement = failures.reserve_failures()?;
        let reads = memory.reads.checkout()?;
        reads.reset_idle()?;
        // A shutdown observer and lifetime are physical before transport I/O.
        let draining = reads.admit_drain()?;
        let lifetime = memory.lifetimes.reserve()?;
        let failure_ledger = failures.reserve_failures()?;
        let diagnostics = crate::memory::FrameAlternatives::reserve(frames)?;
        Ok(Self {
            headers,
            retirement,
            fill_panic,
            failure_ledger,
            diagnostics,
            controls: ResponseControls {
                read_panics: memory.panics.try_clone()?,
                utf8: memory.utf8.try_clone()?,
                bodies: memory.bodies.try_clone()?,
                abort_panic,
                close_panic,
                reads: reads.share(),
                draining,
                lifetime,
                future_frames: frames.try_clone()?,
            },
        })
    }
}

/// Sends requests through a provider-owned HTTP transport.
/// An environment may expose a concrete implementor or `dyn HttpTransport`;
/// only the latter uses trait-object vtable dispatch.
pub trait HttpTransport: Send + Sync + 'static {
    /// # Parameters
    /// - `request` (`HttpRequest`): The typed request to process.
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `TransportFuture<HttpResponse>`.
    /// # Errors
    /// Returns memory admission refusal before starting transport work; transport failures are returned by the admitted future.
    fn send(
        &self,
        request: HttpRequest,
        cancellation: Cancellation,
        response_storage: HttpResponseStorage,
        frames: &crate::memory::FramePool<'static>,
    ) -> Result<TransportFuture<HttpResponse, HttpTransportError>, crate::memory::MemoryError>;
}
/// Selects the HTTP transport in an application environment.
pub trait HasHttpTransport {
    /// Transport selected by this environment; an unsized trait object is permitted.
    type Transport: HttpTransport + ?Sized;
    /// # Returns
    /// Type: `&Self::Transport`.
    fn http_transport(&self) -> &Self::Transport;
}
/// A response whose body remains owned until it is consumed or closed.
pub struct HttpResponse {
    bodies: HttpBodyMemory,
    status: HttpStatus,
    headers: HttpHeaders,
    body: HttpBodyOwner,
    draining: crate::PreparedProviderDrain,
    reads: crate::memory::SharedSlot<'static, crate::PreparedProviderAdmission>,
    lifetime: Cancellation,
    closing: MetadataLock<Option<TransportFuture<()>>>,
    abort_panic: crate::PreparedPanicReservation,
    close_panic: crate::PreparedPanicReservation,
    read_panics: crate::PreparedPanicPool,
    utf8: crate::PreparedUtf8DiagnosticPool,
    future_frames: crate::memory::FramePool<'static>,
    failures: Option<
        crate::memory::SharedFrameValue<
            MetadataLock<Option<crate::CleanupFailures<std::convert::Infallible>>>,
        >,
    >,
}
impl HttpResponse {
    /// Construct a `HttpResponse` from its required inputs and explicit policies.
    ///
    /// # Parameters
    /// - `status` (`HttpStatus`): The status supplied to this operation.
    /// - `headers` (`HttpHeaders`): The headers supplied to this operation.
    /// - `body` (`OwnedHttpBody`): Native body paired with preadmitted close ownership.
    ///
    /// # Returns
    /// Type: `Self`.
    /// # Errors
    /// Returns a response rejection retaining header-fill memory errors or panic diagnostics together with any body-retirement failure.
    pub async fn new<'a, I>(
        status: HttpStatus,
        fields: I,
        body: OwnedHttpBody,
        storage: HttpResponseStorage,
    ) -> Result<Self, HttpTransportError>
    where
        I: IntoIterator<Item = (&'a str, &'a str)> + Send,
        I::IntoIter: Send,
    {
        enum FillFailure {
            Memory(crate::memory::MemoryError),
            Panic(Box<dyn std::any::Any + Send>),
        }
        let HttpResponseStorage {
            controls,
            mut headers,
            retirement,
            fill_panic,
            failure_ledger,
            diagnostics,
        } = storage;
        // Native ownership remains local across arbitrary fill iteration and
        // its unwind. Neither path drops the close authority before retirement.
        let completed = catch_unwind(AssertUnwindSafe(move || {
            for (key, value) in fields {
                headers.insert(key, value)?;
            }
            headers.finish()
        }));
        let failed = match completed {
            Ok(Ok(headers)) => {
                drop(retirement);
                drop(fill_panic);
                let failures = diagnostics
                    .first()
                    .initialize_shared(MetadataLock::new(Some(failure_ledger)));
                return Ok(Self::admitted(
                    status,
                    headers,
                    body,
                    controls,
                    Some(failures),
                ));
            }
            Ok(Err(memory)) => FillFailure::Memory(memory),
            Err(payload) => FillFailure::Panic(payload),
        };
        let response = Self::admitted(status, HttpHeaders::new(), body, controls, None);
        let retirement = response
            .close_with_failures(retirement, Some(failure_ledger))
            .await;
        let cause = match failed {
            FillFailure::Memory(memory) => {
                drop(fill_panic);
                HttpResponseRejectionCause::Memory(memory)
            }
            FillFailure::Panic(payload) => {
                HttpResponseRejectionCause::Panic(fill_panic.capture(payload))
            }
        };
        Err(HttpTransportError::Rejected(HttpResponseRejection {
            data: diagnostics
                .second()
                .initialize(HttpResponseRejectionData { cause, retirement }),
        }))
    }
    fn admitted(
        status: HttpStatus,
        headers: HttpHeaders,
        body: OwnedHttpBody,
        controls: ResponseControls,
        failures: Option<
            crate::memory::SharedFrameValue<
                MetadataLock<Option<crate::CleanupFailures<std::convert::Infallible>>>,
            >,
        >,
    ) -> Self {
        Self {
            status,
            headers,
            body: body.body,
            closing: MetadataLock::new(Some(body.closing)),
            abort_panic: controls.abort_panic,
            close_panic: controls.close_panic,
            read_panics: controls.read_panics,
            utf8: controls.utf8,
            bodies: controls.bodies,
            future_frames: controls.future_frames,
            reads: controls.reads,
            draining: controls.draining,
            lifetime: controls.lifetime,
            failures,
        }
    }
    #[must_use]
    /// # Returns
    /// Type: `HttpStatus`.
    pub const fn status(&self) -> HttpStatus {
        self.status
    }
    #[must_use]
    /// Borrow the request or response headers without copying their values.
    ///
    /// # Returns
    /// Type: `&HttpHeaders`.
    pub const fn headers(&self) -> &HttpHeaders {
        &self.headers
    }
    /// Admit the read and both diagnostic outcomes before the provider runs.
    fn read_text(
        &self,
        cancellation: Cancellation,
        cancellation_masked: bool,
    ) -> Result<
        (
            impl Future<Output = Result<HttpBodyStorage, ReadFailure>> + Send + 'static + use<>,
            crate::PreparedPanicReservation,
            crate::PreparedUtf8DiagnosticReservation,
        ),
        crate::memory::MemoryError,
    > {
        let panic = self.read_panics.try_reserve()?;
        let utf8 = self.utf8.try_reserve()?;
        let read = self.read(cancellation, cancellation_masked)?;
        Ok((read, panic, utf8))
    }
    /// Admit the read now and return the owned operation to the caller.
    fn read<C: std::borrow::Borrow<Cancellation>>(
        &self,
        cancellation: C,
        cancellation_masked: bool,
    ) -> Result<
        impl Future<Output = Result<HttpBodyStorage, ReadFailure>> + Send + 'static + use<C>,
        crate::memory::MemoryError,
    > {
        let cancellation: &Cancellation = std::borrow::Borrow::borrow(&cancellation);
        let (destination, authority) = self.bodies.reserve_read()?;
        let failures = self
            .failures
            .as_ref()
            .ok_or(crate::memory::MemoryError::UnsupportedRunContract)?
            .try_clone()?;
        let controls = self.reads.try_clone()?;
        let permit = match self.reads.admit() {
            Ok(permit) => Ok(permit),
            Err(crate::PreparedAdmissionError::Memory(error)) => return Err(error),
            Err(crate::PreparedAdmissionError::Admission(crate::AdmissionError::Closed)) => {
                Err(Defect::from(crate::AdmissionError::Closed))
            }
            Err(crate::PreparedAdmissionError::Admission(_)) => {
                return Err(crate::memory::MemoryError::NoSlot);
            }
        };
        let cancelled = if cancellation_masked {
            None
        } else {
            Some((
                cancellation.reserve_prepared_wait_owned()?,
                self.read_panics.try_reserve()?,
            ))
        };
        let body = self.body.try_clone()?;
        let lifetime = self.lifetime.try_clone()?;
        let provider_lifetime = lifetime.try_clone()?;
        let future_frames = self.future_frames.try_clone()?;
        Ok(async move {
            let permit = permit.map_err(ReadFailure::Provider)?;
            let read = body
                .read(provider_lifetime, &future_frames, destination)
                .map_err(ReadFailure::Memory)?;
            let result = match cancelled {
                None => read.await,
                Some((cancelled, abort_panic)) => {
                    match select(read, std::pin::pin!(cancelled.wait())).await {
                        Either::Left((result, _)) => result,
                        Either::Right(((), remaining)) => {
                            let _ = lifetime.request();
                            let aborted = catch_unwind(AssertUnwindSafe(|| body.abort()))
                                .unwrap_or_else(|panic| Err(abort_panic.capture(panic)));
                            let unrecorded = if let Err(defect) = aborted {
                                let mut ledger = failures.value().lock();
                                match ledger.as_mut() {
                                    Some(ledger) => {
                                        ledger.push(crate::CleanupFailure::ReleaseDefect(defect));
                                        None
                                    }
                                    None => Some(defect),
                                }
                            } else {
                                None
                            };
                            let result = remaining.await;
                            unrecorded.map_or_else(
                                || result,
                                |defect| Err(HttpBodyReadError::Defect(defect)),
                            )
                        }
                    }
                }
            };
            drop(permit);
            drop(controls);
            match result {
                Ok(body) if authority.accepts(&body) => Ok(body),
                Ok(_) => Err(ReadFailure::Memory(
                    crate::memory::MemoryError::UnsupportedRunContract,
                )),
                Err(HttpBodyReadError::Memory(error)) => Err(ReadFailure::Memory(error)),
                Err(HttpBodyReadError::Defect(defect)) => Err(ReadFailure::Provider(defect)),
            }
        })
    }
    /// Drain admitted reads and aggregate transport cleanup failures.
    async fn close<E: Send + 'static>(self, rest: crate::CleanupFailures<E>) -> Exit<(), E> {
        self.close_with_failures(rest, None).await
    }
    async fn close_with_failures<E: Send + 'static>(
        self,
        rest: crate::CleanupFailures<E>,
        unpublished_failures: Option<crate::CleanupFailures<std::convert::Infallible>>,
    ) -> Exit<(), E> {
        self.reads.stop_now();
        let draining = self.draining;
        let _ = self.lifetime.request();
        let aborted = catch_unwind(AssertUnwindSafe(|| self.body.abort()))
            .unwrap_or_else(|panic| Err(self.abort_panic.capture(panic)));
        draining.await;
        let closing = self.closing.lock().take();
        let closed = AssertUnwindSafe(async {
            match closing {
                Some(closing) => closing.await,
                None => Err(crate::LibraryDefect::ResourceReleasedTwice.into()),
            }
        })
        .catch_unwind()
        .await
        .unwrap_or_else(|panic| Err(self.close_panic.capture(panic)));
        let mut cleanup = crate::PreparedCleanupAccumulator::from_reserved(Exit::Success(()), rest);
        let failures = match unpublished_failures {
            Some(failures) => Some(failures),
            None => self
                .failures
                .as_ref()
                .and_then(|failures| failures.value().lock().take()),
        };
        match failures {
            Some(failures) => {
                for failure in failures {
                    match failure {
                        crate::CleanupFailure::ReleaseDefect(defect) => {
                            cleanup.append_cleanup(Exit::Die(defect));
                        }
                        crate::CleanupFailure::ReleaseInterrupted => {
                            cleanup.append_cleanup(Exit::Interrupted);
                        }
                        crate::CleanupFailure::ReleaseFailure(never) => match never {},
                    }
                }
            }
            None => cleanup.append_cleanup(Exit::Die(
                crate::LibraryDefect::ResourceReleasedTwice.into(),
            )),
        }
        for defect in aborted.err().into_iter().chain(closed.err()) {
            cleanup.append_cleanup(Exit::Die(defect));
        }
        cleanup.finish()
    }
}
fn append_retirement<A: Send + 'static, E: Send + 'static>(
    destination: &mut crate::PreparedCleanupAccumulator<A, E>,
    retirement: Exit<(), std::convert::Infallible>,
) {
    fn failure<A: Send + 'static, E: Send + 'static>(
        destination: &mut crate::PreparedCleanupAccumulator<A, E>,
        failure: crate::CleanupFailure<std::convert::Infallible>,
    ) {
        match failure {
            crate::CleanupFailure::ReleaseDefect(defect) => {
                destination.append_cleanup(Exit::Die(defect));
            }
            crate::CleanupFailure::ReleaseInterrupted => {
                destination.append_cleanup(Exit::Interrupted);
            }
            crate::CleanupFailure::ReleaseFailure(never) => match never {},
        }
    }
    match retirement {
        Exit::Success(()) => (),
        Exit::Fail(never) => match never {},
        Exit::Die(defect) => destination.append_cleanup(Exit::Die(defect)),
        Exit::Interrupted => destination.append_cleanup(Exit::Interrupted),
        Exit::FinalizationFailed(details) => {
            match details.primary {
                crate::PrimaryOutcome::Succeeded => (),
                crate::PrimaryOutcome::Failed(never) => match never {},
                crate::PrimaryOutcome::Defected(defect) => {
                    destination.append_cleanup(Exit::Die(defect));
                }
                crate::PrimaryOutcome::WasInterrupted => {
                    destination.append_cleanup(Exit::Interrupted);
                }
            }
            failure(destination, details.first);
            for item in details.rest {
                failure(destination, item);
            }
        }
    }
}

impl<E: Send + 'static, R: HasHttpTransport + Send + Sync + 'static> Effect<HttpResponse, E, R> {
    /// Construct a typed HTTP request with caller-supplied method, target, and body.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `HasHttpTransport + Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `request` (`HttpRequest`): The typed request to process.
    /// - `on_error` (`impl Fn(FetchFailure) -> E + Send + Sync + 'static`): Callback that maps a source error into the declared error type.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn http_request(
        storage: &crate::EffectConstruction<R, E>,
        cleanup: &crate::PreparedCleanupConfig<E>,
        response_failures: &crate::PreparedCleanupConfig<std::convert::Infallible>,
        response_memory: &HttpResponseMemory,
        request: HttpRequest,
        on_error: impl Fn(FetchFailure) -> E + Send + Sync + 'static,
    ) -> Self {
        let mapper = match storage.recipes.reserve() {
            Ok(frame) => frame.initialize_shared(on_error),
            Err(error) => return Self::construction_refused(storage, error),
        };
        let frames = match storage.recipes.try_clone() {
            Ok(frames) => frames,
            Err(error) => return Self::construction_refused(storage, error),
        };
        let provider_frames = match frames.try_clone() {
            Ok(frames) => frames,
            Err(error) => return Self::construction_refused(storage, error),
        };
        let response_failures = match response_failures.try_clone() {
            Ok(failures) => failures,
            Err(error) => return Self::construction_refused(storage, error),
        };
        let response_memory = match response_memory.try_clone() {
            Ok(memory) => memory,
            Err(error) => return Self::construction_refused(storage, error),
        };
        let translation = match cleanup.try_clone() {
            Ok(cleanup) => cleanup,
            Err(error) => return Self::construction_refused(storage, error),
        };
        let selected = match storage.try_clone() {
            Ok(selected) => selected,
            Err(error) => return Self::construction_refused(storage, error),
        };
        let on_capacity = storage.on_capacity;
        let metadata = crate::effect_try_sync! {storage:storage,body:move ||HttpResponseStorage::reserve(&frames,&response_failures,&response_memory),on_error:on_capacity,};
        effect! {bind;storage:storage,program:metadata,body:move |metadata| {
            let error_mapper=match mapper.try_clone(){Ok(mapper)=>mapper,Err(error)=>return Self::construction_refused(&selected,error)};
            let request=match request.try_clone(){Ok(request)=>request,Err(error)=>return Self::construction_refused(&selected,error)};
            let provider_frames=match provider_frames.try_clone(){Ok(frames)=>frames,Err(error)=>return Self::construction_refused(&selected,error)};
            let translation=match translation.try_clone(){Ok(cleanup)=>cleanup,Err(error)=>return Self::construction_refused(&selected,error)};
            let metadata=MetadataLock::new(Some(metadata));
            effect_future! {exit_with_context;storage:&selected,body:move |environment:Arc<R>,native| {
                enum AdmissionError { Memory(crate::memory::MemoryError), Consumed }
                let admitted=(|| {
                    let mapper=error_mapper.try_clone().map_err(AdmissionError::Memory)?;
                    let request=request.try_clone().map_err(AdmissionError::Memory)?;
                    let frames=provider_frames.try_clone().map_err(AdmissionError::Memory)?;
                    // This actual E-domain ledger precedes native send. A
                    // rejected response never needs a post-I/O mapping buffer.
                    let rest=translation.reserve_failures().map_err(AdmissionError::Memory)?;
                    let cancellation=native.cancellation().and_then(crate::Cancellation::try_clone).map_err(AdmissionError::Memory)?;
                    let metadata=metadata.lock().take().ok_or(AdmissionError::Consumed)?;
                    Ok::<_,AdmissionError>((mapper,request,frames,rest,cancellation,metadata))
                })();
                async move {
                    let (mapper,request,frames,rest,cancellation,metadata)=match admitted {
                        Ok(admitted)=>admitted,
                        Err(AdmissionError::Memory(error))=>return runtime::capacity_failure(on_capacity,error),
                        Err(AdmissionError::Consumed)=>return Exit::Die(crate::LibraryDefect::FutureFactoryConsumed.into()),
                    };
                    let future=match environment.http_transport().send(request,cancellation,metadata,&frames) {
                        Ok(future)=>future,
                        Err(error)=>return Exit::Fail((mapper.value())(FetchFailure::Memory(error))),
                    };
                    match future.await {
                        Ok(response)=>Exit::Success(response),
                        Err(HttpTransportError::Defect(defect))=>Exit::Fail((mapper.value())(FetchFailure::Transport(defect))),
                        Err(HttpTransportError::Rejected(rejected))=>{
                            let rejected=rejected.data.into_inner();
                            let primary=match rejected.cause {HttpResponseRejectionCause::Memory(memory)=>Exit::Fail((mapper.value())(FetchFailure::Memory(memory))),HttpResponseRejectionCause::Panic(defect)=>Exit::Die(defect)};
                            let mut outcome=crate::PreparedCleanupAccumulator::from_reserved(primary,rest);
                            append_retirement(&mut outcome,rejected.retirement);outcome.finish()
                        }
                    }
                }
            },}
        },}
    }
}
/// Borrowed caller-funded storage for response acquisition and retirement.
/// Grouping these references does not reserve or retain additional storage.
pub struct HttpResponseContext<'a, E: Send + 'static> {
    /// Domain-error cleanup storage for response retirement and failure translation.
    pub cleanup: &'a crate::PreparedCleanupConfig<E>,
    /// Transport-domain failure storage reserved before response acquisition.
    pub response_failures: &'a crate::PreparedCleanupConfig<std::convert::Infallible>,
    /// Response control and header storage reserved before native I/O.
    pub response_memory: &'a HttpResponseMemory,
}

/// Execute a request through the HTTP transport selected by the environment.
///
/// # Type parameters
/// - `E`: Domain-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type. Additional bound: `HasHttpTransport + Send + Sync + 'static`.
///
/// # Parameters
/// - `scope` (`Scope<E>`): Owner that joins child work and releases resources at close.
/// - `request` (`HttpRequest`): The typed request to process.
/// - `accept_status` (`impl Fn(HttpStatus) -> bool + Send + Sync + 'static`): The accept status supplied to this operation.
/// - `on_error` (`impl Fn(FetchFailure) -> E + Send + Sync + 'static`): Callback that maps a source error into the declared error type.
///
/// # Returns
/// Type: `Effect<ResourceValue<HttpResponse>, E, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
pub fn request<E, R>(
    storage: &crate::EffectConstruction<R, E>,
    response: &HttpResponseContext<'_, E>,
    scope: Scope<E>,
    request: HttpRequest,
    accept_status: impl Fn(HttpStatus) -> bool + Send + Sync + 'static,
    on_error: impl Fn(FetchFailure) -> E + Send + Sync + 'static,
) -> Effect<ResourceValue<HttpResponse>, E, R>
where
    E: Send + 'static,
    R: HasHttpTransport + Send + Sync + 'static,
{
    let &HttpResponseContext {
        cleanup,
        response_failures,
        response_memory,
    } = response;
    let on_error = match storage.recipes.reserve() {
        Ok(frame) => frame.initialize_shared(on_error),
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let transport_error = match on_error.try_clone() {
        Ok(mapper) => mapper,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let selected = match storage.try_clone() {
        Ok(selected) => selected,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let acquire = Effect::http_request(
        storage,
        cleanup,
        response_failures,
        response_memory,
        request,
        move |error| (transport_error.value())(error),
    );
    let close_cleanup = match cleanup.try_clone() {
        Ok(cleanup) => cleanup,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let rejection_cleanup = match cleanup.try_clone() {
        Ok(cleanup) => cleanup,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let release_storage = match storage.try_clone() {
        Ok(selected) => selected,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let on_capacity = storage.on_capacity;
    // The response's complete failure tail is physical storage, admitted before
    // even constructing the transport acquisition's executable continuation.
    let close_buffer = crate::effect_try_sync! {
        storage: storage, body: move || close_cleanup.reserve_failures(), on_error: on_capacity,
    };
    let owned = effect! {
        bind; storage: storage, program: close_buffer,
        body: move |rest| {
            let acquire = match acquire.try_clone_preserving_refusal() {
                Ok(acquire) => acquire,
                Err(error) => return Effect::construction_refused(&release_storage, error),
            };
            let scope = match scope.try_clone() {
                Ok(scope) => scope,
                Err(error) => return Effect::construction_refused(&release_storage, error),
            };
            let rest = MetadataLock::new(Some(rest));
            effect_scope_acquire! {
                future; storage: &release_storage, cleanup: &rejection_cleanup,
                scope: scope, acquire: acquire,
                release: move |response, _, _, _| {
                    let rest = rest.lock().take();
                    async move {
                        match rest {
                            Some(rest) => response.close(rest).await,
                            None => Exit::Die(crate::LibraryDefect::ResourceReleasedTwice.into()),
                        }
                    }
                },
            }
        },
    };
    effect! {
        bind; storage: storage, program: owned,
        body: move |response| {
            let outcome = match response.with(HttpResponse::status) {
                Ok(status) if accept_status(status) => Exit::Success(response),
                Ok(status) => Exit::Fail((on_error.value())(FetchFailure::Http(status))),
                Err(defect) => Exit::Die(defect),
            };
            effect! { from_exit_once; storage: &selected, exit: outcome, }
        },
    }
}
/// Decode a response body as UTF-8 after honoring status and size policies.
///
/// # Type parameters
/// - `E`: Domain-error type. Bounds: `Send + 'static`.
/// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
///
/// # Parameters
/// - `response` (`ResourceValue<HttpResponse>`): The response supplied to this operation.
/// - `on_error` (`impl Fn(FetchFailure) -> E + Send + Sync + 'static`): Callback that maps a source error into the declared error type.
///
/// # Returns
/// Type: `Effect<HttpBodyText, E, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn finish_read_text(
    body: HttpBodyStorage,
    diagnostic: crate::PreparedUtf8DiagnosticReservation,
) -> Result<HttpBodyText, ReadFailure> {
    match body.finish_text() {
        Ok(text) => Ok(text),
        Err(body_memory::TextFailure::Memory(error)) => Err(ReadFailure::Memory(error)),
        Err(body_memory::TextFailure::Utf8 { error, body }) => {
            let captured = diagnostic.capture(error);
            drop(body);
            match captured {
                Ok(defect) => Err(ReadFailure::Provider(defect)),
                Err(error) => Err(ReadFailure::Memory(error)),
            }
        }
    }
}
/// Read the scoped response body as UTF-8 text using the supplied recipe storage.
/// Read, decoding, and native failures are passed through `on_error`.
pub fn text<E: Send + 'static, R: Send + Sync + 'static>(
    storage: &crate::EffectConstruction<R, E>,
    response: ResourceValue<HttpResponse>,
    on_error: impl Fn(FetchFailure) -> E + Send + Sync + 'static,
) -> Effect<HttpBodyText, E, R> {
    let mapper = match storage.recipes.reserve() {
        Ok(frame) => frame.initialize_shared(on_error),
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let on_capacity = storage.on_capacity;
    effect_future! {
        exit_with_context; storage: storage,
        body: move |_: Arc<R>, context| {
            let prepared = mapper.try_clone().map(|mapper| {
                let future = response.with(|response| {
                    let cancellation = context.cancellation()?.try_clone()?;
                    response.read_text(cancellation,context.cancellation_is_masked()?)
                });
                (mapper, future)
            });
            async move {
                let (mapper, future) = match prepared {
                    Ok(prepared) => prepared,
                    Err(error) => return runtime::capacity_failure(on_capacity, error),
                };
                let (future, panic, utf8) = match future {
                    Ok(Ok(future)) => future,
                    Ok(Err(error)) => return runtime::capacity_failure(on_capacity, error),
                    Err(defect) => return Exit::Die(defect),
                };
                match AssertUnwindSafe(future).catch_unwind().await {
                    Ok(Ok(body)) => match finish_read_text(body,utf8) {
                        Ok(text)=>Exit::Success(text),
                        Err(ReadFailure::Provider(defect))=>Exit::Fail((mapper.value())(FetchFailure::Decode(defect))),
                        Err(ReadFailure::Memory(error))=>runtime::capacity_failure(on_capacity,error),
                    },
                    Ok(Err(ReadFailure::Provider(defect))) => Exit::Fail((mapper.value())(FetchFailure::Decode(defect))),
                    Ok(Err(ReadFailure::Memory(error)))=>runtime::capacity_failure(on_capacity,error),
                    Err(payload) => Exit::Die(panic.capture(payload)),
                }
            }
        },
    }
}
/// Fetch a response and decode its body as bounded UTF-8 text.
///
/// # Type parameters
/// - `E`: Domain-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type. Additional bound: `HasHttpTransport + Send + Sync + 'static`.
///
/// # Parameters
/// - `request_value` (`HttpRequest`): The request value supplied to this operation.
/// - `accept_status` (`impl Fn(HttpStatus) -> bool + Send + Sync + 'static`): The accept status supplied to this operation.
/// - `on_error` (`impl Fn(FetchFailure) -> E + Send + Sync + 'static`): Callback that maps a source error into the declared error type.
///
/// # Returns
/// Type: `Effect<HttpBodyText, E, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
/// Acquire and retire one HTTP response through caller-funded lexical scope
/// ownership. Status refusal and body failure still close the actual response.
pub fn with_response<A, E, R>(
    storage: &crate::EffectConstruction<R, E>,
    response: &HttpResponseContext<'_, E>,
    execution: &crate::PreparedScopedExecution<E>,
    request_value: HttpRequest,
    accept_status: impl Fn(HttpStatus) -> bool + Send + Sync + 'static,
    on_error: impl Fn(FetchFailure) -> E + Send + Sync + 'static,
    use_response: impl Fn(ResourceValue<HttpResponse>) -> Effect<A, E, R> + Send + Sync + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasHttpTransport + Send + Sync + 'static,
{
    let &HttpResponseContext {
        cleanup,
        response_failures,
        response_memory,
    } = response;
    let selected = match storage.try_clone() {
        Ok(selected) => selected,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let execution = match execution.try_clone() {
        Ok(execution) => execution,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let close_cleanup = match cleanup.try_clone() {
        Ok(cleanup) => cleanup,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let callbacks = match storage.recipes.reserve() {
        Ok(frame) => {
            frame.initialize_shared((accept_status, on_error, use_response, selected, execution))
        }
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let error_mapper = match callbacks.try_clone() {
        Ok(mapper) => mapper,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let acquire = Effect::http_request(
        storage,
        cleanup,
        response_failures,
        response_memory,
        request_value,
        move |error| (error_mapper.value().1)(error),
    );
    let close_buffer = crate::effect_try_sync! {storage:storage,body:move ||close_cleanup.reserve_failures(),on_error:storage.on_capacity,};
    effect! {bind;storage:storage,program:close_buffer,body:move |rest| {
        let body=match callbacks.try_clone(){Ok(body)=>body,Err(error)=>return Effect::construction_refused(&callbacks.value().3,error)};
        let acquire=match acquire.try_clone_recipe(){Ok(acquire)=>acquire,Err(error)=>return Effect::construction_refused(&callbacks.value().3,error)};
        let rest=MetadataLock::new(Some(rest));
        let selected=&callbacks.value().3;
        let binding=crate::effect_resource! {binding_future;storage:selected,acquire:acquire,
            release:move |response,_,_,_| {
                let rest=rest.lock().take();
                async move {match rest {Some(rest)=>response.close(rest).await,None=>Exit::Die(crate::LibraryDefect::ResourceReleasedTwice.into())}}
            },
        };
        crate::effect_resource! {use;storage:selected,execution:&callbacks.value().4,binding:binding,
            body:move |response| {
                let outcome=match response.with(HttpResponse::status) {
                    Ok(status) if (body.value().0)(status)=>return (body.value().2)(response),
                    Ok(status)=>Exit::Fail((body.value().1)(FetchFailure::Http(status))),
                    Err(defect)=>Exit::Die(defect),
                };
                crate::effect! {from_exit_once;storage:&body.value().3,exit:outcome,}
            },
        }
    },}
}

/// Fetch a response, enforce the caller status predicate, and read its UTF-8 body.
/// The response remains scoped through body consumption and native retirement.
pub fn fetch_text<E, R>(
    storage: &crate::EffectConstruction<R, E>,
    response: &HttpResponseContext<'_, E>,
    execution: &crate::PreparedScopedExecution<E>,
    request_value: HttpRequest,
    accept_status: impl Fn(HttpStatus) -> bool + Send + Sync + 'static,
    on_error: impl Fn(FetchFailure) -> E + Send + Sync + 'static,
) -> Effect<HttpBodyText, E, R>
where
    E: Send + 'static,
    R: HasHttpTransport + Send + Sync + 'static,
{
    let selected = match storage.try_clone() {
        Ok(selected) => selected,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let mapper = match storage.recipes.reserve() {
        Ok(frame) => frame.initialize_shared(on_error),
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let request_mapper = match mapper.try_clone() {
        Ok(mapper) => mapper,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    with_response(
        storage,
        response,
        execution,
        request_value,
        accept_status,
        move |error| (request_mapper.value())(error),
        move |response| {
            let mapper = match mapper.try_clone() {
                Ok(mapper) => mapper,
                Err(error) => return Effect::construction_refused(&selected, error),
            };
            text(&selected, response, move |error| (mapper.value())(error))
        },
    )
}

#[cfg(test)]
mod regional_controls_tests {
    use super::*;
    use crate::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId};
    use crate::telemetry::counted_test_allocations;
    use std::sync::atomic::{AtomicUsize, Ordering};
    #[derive(Debug)]
    enum ControlError {
        Memory(MemoryError),
        Constructor(HttpTransportError),
        Pending,
    }
    impl From<MemoryError> for ControlError {
        fn from(error: MemoryError) -> Self {
            Self::Memory(error)
        }
    }
    impl std::fmt::Display for ControlError {
        fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            match self {
                Self::Memory(error) => write!(formatter, "control memory: {error:?}"),
                Self::Constructor(error) => write!(formatter, "response constructor: {error:?}"),
                Self::Pending => formatter.write_str("response constructor remained pending"),
            }
        }
    }
    impl std::error::Error for ControlError {}
    struct Body(AtomicUsize);
    impl HttpBody for Body {
        fn read(
            &self,
            _: Cancellation,
            frames: &crate::memory::FramePool<'static>,
            destination: HttpBodyStorage,
        ) -> Result<TransportFuture<HttpBodyStorage, HttpBodyReadError>, crate::memory::MemoryError>
        {
            let admitted = PreparedTransportFuture::reserve(frames, std::future::ready)?;
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(admitted.bind(Ok(destination)))
        }
        fn abort(&self) -> Result<(), Defect> {
            Ok(())
        }
    }
    async fn close_body(_: Arc<Body>) -> Result<(), Defect> {
        Ok(())
    }
    struct PanicBody {
        done: Arc<std::sync::atomic::AtomicBool>,
        reads: AtomicUsize,
    }
    impl HttpBody for PanicBody {
        fn read(
            &self,
            _: Cancellation,
            frames: &crate::memory::FramePool<'static>,
            destination: HttpBodyStorage,
        ) -> Result<TransportFuture<HttpBodyStorage, HttpBodyReadError>, MemoryError> {
            let done = self.done.clone();
            let admitted = PreparedTransportFuture::reserve(frames, move |destination| {
                let mut destination = Some(destination);
                std::future::poll_fn(move |_| {
                    if done.load(Ordering::SeqCst) {
                        std::task::Poll::Ready(
                            destination
                                .take()
                                .ok_or_else(|| MemoryError::UnsupportedRunContract.into()),
                        )
                    } else {
                        std::task::Poll::Pending
                    }
                })
            })?;
            self.reads.fetch_add(1, Ordering::SeqCst);
            Ok(admitted.bind(destination))
        }
        fn abort(&self) -> Result<(), Defect> {
            if !self.done.swap(true, Ordering::SeqCst) {
                std::panic::resume_unwind(Box::new("read abort panic"));
            }
            Ok(())
        }
    }
    async fn close_panic_body(_: Arc<PanicBody>) -> Result<(), Defect> {
        Ok(())
    }

    struct ColdResponseFixture {
        _memory: crate::memory::Memory<'static>,
        frames: crate::memory::FramePool<'static>,
        failures: crate::PreparedCleanupConfig<std::convert::Infallible>,
        panics: crate::PreparedPanicPool,
        utf8: crate::PreparedUtf8DiagnosticPool,
        controls: HttpResponseMemory,
        cancellation: Cancellation,
    }

    fn prepare_cold_response_fixture() -> Result<ColdResponseFixture, Box<dyn std::error::Error>> {
        let region = RegionId(0);
        let bytes = Bytes::new(1024 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let frames = memory.frames(
            region,
            8,
            std::alloc::Layout::from_size_align(2048, 64)
                .map_err(|_| MemoryError::InvalidLayout)?,
        )?;
        let failures = crate::PreparedCleanupConfig::new(
            crate::PreparedCleanupPool::prepare(&memory, region, 4, 4)?,
            memory.frames(
                region,
                4,
                crate::PreparedCleanupPool::<std::convert::Infallible>::frame_layout(),
            )?,
        );
        let header_memory = HttpHeadersMemory::prepare(
            &memory,
            region,
            HttpHeadersCapacity {
                tables: 2,
                headers: 2,
                key_bytes: 8,
                value_bytes: 8,
            },
        )?;
        let panics = crate::PreparedPanicPool::prepare(
            &memory,
            region,
            crate::PreparedPanicConfig {
                slots: 8,
                bytes_per_message: Bytes::new(128),
                overflow: crate::PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let utf8 = crate::PreparedUtf8DiagnosticPool::prepare(&memory, region, 1)?;
        let bodies = HttpBodyMemory::prepare(
            &memory,
            region,
            HttpBodyMemoryCapacity {
                retained_bodies: 2,
                body_bytes: 64,
            },
        )?;
        let controls = HttpResponseMemory::prepare(
            &memory,
            region,
            HttpResponseMemoryCapacity {
                responses: 1,
                concurrent_reads: NonZeroUsize::MIN,
                drain_listeners: 1,
                cancellation_listeners: 1,
            },
            &header_memory,
            &panics,
            &utf8,
            &bodies,
        )?;
        let cancellations = crate::PreparedCancellationPool::prepare(&memory, region, 1, 1)?;
        let cancellation = cancellations.reserve()?;
        let sealed = memory.seal();
        Ok(ColdResponseFixture {
            _memory: sealed,
            frames,
            failures,
            panics,
            utf8,
            controls,
            cancellation,
        })
    }

    fn verify_panic_body_abort(
        f: &ColdResponseFixture,
    ) -> Result<(), Box<dyn std::error::Error>> {
        let body = Arc::new(PanicBody {
            done: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            reads: AtomicUsize::new(0),
        });
        let metadata = HttpResponseStorage::reserve(&f.frames, &f.failures, &f.controls)?;
        let closing =
            PreparedTransportFuture::reserve(&f.frames, close_panic_body)?.bind(body.clone());
        let mut context = std::task::Context::from_waker(std::task::Waker::noop());
        let response = {
            let constructor = HttpResponse::new(
                HttpStatus(200),
                std::iter::empty::<(&str, &str)>(),
                OwnedHttpBody::new(body.clone(), closing),
                metadata,
            );
            let mut constructor = std::pin::pin!(constructor);
            match constructor.as_mut().poll(&mut context) {
                std::task::Poll::Ready(Ok(response)) => response,
                std::task::Poll::Ready(Err(_)) | std::task::Poll::Pending => {
                    return Err("panic-body constructor failed".into());
                }
            }
        };
        let read = response.read(f.cancellation.try_clone()?, false)?;
        {
            let mut read = std::pin::pin!(read);
            assert!(read.as_mut().poll(&mut context).is_pending());
            let _ = f.cancellation.request();
            assert!(
                matches!(read.as_mut().poll(&mut context), std::task::Poll::Ready(Ok(bytes)) if bytes.as_slice().is_ok_and(<[u8]>::is_empty))
            );
        }
        assert_eq!(body.reads.load(Ordering::SeqCst), 1);
        let close = response.close(f.failures.reserve_failures()?);
        let mut close = std::pin::pin!(close);
        match close.as_mut().poll(&mut context) {
            std::task::Poll::Ready(Exit::FinalizationFailed(details)) => {
                assert!(matches!(details.primary, crate::PrimaryOutcome::Succeeded));
                assert!(
                    matches!(details.first, crate::CleanupFailure::ReleaseDefect(defect) if defect.kind() == crate::DefectKind::CallbackPanic && defect.message() == "read abort panic")
                );
                assert!(details.rest.is_empty());
            }
            std::task::Poll::Ready(
                Exit::Success(()) | Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted,
            )
            | std::task::Poll::Pending => {
                return Err("read abort panic cleanup missing".into());
            }
        }
        Ok(())
    }

    #[test]
    fn cold_response_controls_refuse_before_io_and_survive_escaped_reads()
    -> Result<(), Box<dyn std::error::Error>> {
        let f = prepare_cold_response_fixture()?;
        let body = Arc::new(Body(AtomicUsize::new(0)));
        let (result, allocations) = counted_test_allocations(|| {
            let storage = HttpResponseStorage::reserve(&f.frames, &f.failures, &f.controls)?;
            let closing =
                PreparedTransportFuture::reserve(&f.frames, close_body)?.bind(body.clone());
            let response = {
                let constructor = HttpResponse::new(
                    HttpStatus(200),
                    std::iter::empty::<(&str, &str)>(),
                    OwnedHttpBody::new(body.clone(), closing),
                    storage,
                );
                let mut constructor = std::pin::pin!(constructor);
                match constructor
                    .as_mut()
                    .poll(&mut std::task::Context::from_waker(std::task::Waker::noop()))
                {
                    std::task::Poll::Ready(Ok(response)) => response,
                    std::task::Poll::Ready(Err(error)) => {
                        return Err(ControlError::Constructor(error));
                    }
                    std::task::Poll::Pending => return Err(ControlError::Pending),
                }
            };
            let mut diagnostics: [Option<crate::PreparedPanicReservation>; 8] =
                std::array::from_fn(|_| None);
            for slot in &mut diagnostics {
                match f.panics.try_reserve() {
                    Ok(reservation) => *slot = Some(reservation),
                    Err(MemoryError::NoSlot) => break,
                    Err(error) => return Err(error.into()),
                }
            }
            assert!(matches!(
                response.read(f.cancellation.try_clone()?, false),
                Err(MemoryError::NoSlot)
            ));
            assert_eq!(body.0.load(Ordering::SeqCst), 0);
            drop(diagnostics);
            let occupied_utf8 = f.utf8.try_reserve()?;
            assert!(matches!(
                response.read_text(f.cancellation.try_clone()?, false),
                Err(MemoryError::NoSlot)
            ));
            assert_eq!(
                body.0.load(Ordering::SeqCst),
                0,
                "diagnostic refusal started body I/O"
            );
            drop(occupied_utf8);
            let pending = response.read(f.cancellation.try_clone()?, false)?;
            assert!(matches!(
                response.read(f.cancellation.try_clone()?, false),
                Err(MemoryError::NoSlot)
            ));
            assert_eq!(
                body.0.load(Ordering::SeqCst),
                0,
                "admission invoked provider I/O"
            );
            drop(response);
            assert!(matches!(
                HttpResponseStorage::reserve(&f.frames, &f.failures, &f.controls),
                Err(MemoryError::NoSlot)
            ));
            drop(pending);
            let replacement = HttpResponseStorage::reserve(&f.frames, &f.failures, &f.controls)?;
            drop(replacement);
            Ok::<_, ControlError>(())
        });
        result?;
        assert_eq!(
            allocations, 0,
            "cold response control lifecycle allocated globally"
        );
        verify_panic_body_abort(&f)
    }
}

#[cfg(test)]
mod response_rejection_tests {
    use super::*;
    use crate::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
    use std::alloc::Layout;
    use std::pin::pin;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::task::{Context, Poll, Waker};
    struct Body {
        closed: Arc<AtomicUsize>,
        fail_close: bool,
    }
    impl HttpBody for Body {
        fn read(
            &self,
            _: Cancellation,
            frames: &crate::memory::FramePool<'static>,
            destination: HttpBodyStorage,
        ) -> Result<TransportFuture<HttpBodyStorage, HttpBodyReadError>, MemoryError> {
            TransportFuture::prepare(frames, move || std::future::ready(Ok(destination)))
        }
        fn abort(&self) -> Result<(), Defect> {
            Ok(())
        }
    }
    async fn close_body(body: crate::memory::SharedFrameValue<Body>) -> Result<(), Defect> {
        body.value().closed.fetch_add(1, Ordering::SeqCst);
        if body.value().fail_close {
            Err(crate::LibraryDefect::ProviderClosed.into())
        } else {
            Ok(())
        }
    }
    struct Provider {
        started: Arc<AtomicUsize>,
        closed: Arc<AtomicUsize>,
        fail_close: bool,
        panic_fill: bool,
    }
    struct Fields {
        next: usize,
        panic_fill: bool,
    }
    impl Iterator for Fields {
        type Item = (&'static str, &'static str);
        fn next(&mut self) -> Option<Self::Item> {
            let index = self.next;
            self.next += 1;
            match index {
                0 => Some(("one", "1")),
                1 => {
                    if self.panic_fill {
                        std::panic::resume_unwind(Box::new("header fill panic"));
                    }
                    Some(("two", "2"))
                }
                _ => None,
            }
        }
    }
    impl HttpTransport for Provider {
        fn send(
            &self,
            _: HttpRequest,
            _: Cancellation,
            storage: HttpResponseStorage,
            frames: &crate::memory::FramePool<'static>,
        ) -> Result<TransportFuture<HttpResponse, HttpTransportError>, MemoryError> {
            let body = frames.reserve::<Body>()?.initialize_shared(Body {
                closed: self.closed.clone(),
                fail_close: self.fail_close,
            });
            let close_owner = body.try_clone()?;
            let closing = PreparedTransportFuture::reserve(frames, close_body)?.bind(close_owner);
            let started = self.started.clone();
            let panic_fill = self.panic_fill;
            TransportFuture::prepare(frames, move || async move {
                started.fetch_add(1, Ordering::SeqCst);
                HttpResponse::new(
                    HttpStatus(200),
                    Fields {
                        next: 0,
                        panic_fill,
                    },
                    OwnedHttpBody::from_regional(body, closing),
                    storage,
                )
                .await
            })
        }
    }
    impl HasHttpTransport for Provider {
        type Transport = Self;
        fn http_transport(&self) -> &Self {
            self
        }
    }
    struct RejectionFixture {
        _memory: crate::memory::Memory<'static>,
        frames: RunFrames,
        cleanup: crate::PreparedCleanupConfig<FetchFailure>,
        failures: crate::PreparedCleanupConfig<std::convert::Infallible>,
        headers: HttpHeadersMemory,
        responses: HttpResponseMemory,
        scopes: crate::PreparedScopePool<FetchFailure>,
        execution: crate::PreparedScopedExecution<FetchFailure>,
        storage: crate::EffectConstruction<Provider, FetchFailure>,
        requests: HttpRequestMemory,
    }

    fn prepare_rejection_responses(
        memory: &crate::memory::PreparedMemory<'static>,
        region: RegionId,
    ) -> Result<(HttpHeadersMemory, HttpResponseMemory), Box<dyn std::error::Error>> {
        let headers = HttpHeadersMemory::prepare(
            memory,
            region,
            HttpHeadersCapacity {
                tables: 1,
                headers: 1,
                key_bytes: 8,
                value_bytes: 8,
            },
        )?;
        let panics = crate::PreparedPanicPool::prepare(
            memory,
            region,
            crate::PreparedPanicConfig {
                slots: 8,
                bytes_per_message: Bytes::new(128),
                overflow: crate::PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let utf8 = crate::PreparedUtf8DiagnosticPool::prepare(memory, region, 1)?;
        let bodies = HttpBodyMemory::prepare(
            memory,
            region,
            HttpBodyMemoryCapacity {
                retained_bodies: 1,
                body_bytes: 64,
            },
        )?;
        let responses = HttpResponseMemory::prepare(
            memory,
            region,
            HttpResponseMemoryCapacity {
                responses: 1,
                concurrent_reads: NonZeroUsize::MIN,
                drain_listeners: 1,
                cancellation_listeners: 1,
            },
            &headers,
            &panics,
            &utf8,
            &bodies,
        )?;
        Ok((headers, responses))
    }

    fn prepare_rejection_fixture() -> Result<RejectionFixture, Box<dyn std::error::Error>> {
        let region = RegionId(0);
        let bytes = Bytes::new(8 * 1024 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let layout = Layout::from_size_align(16384, 64)?;
        let recipes = memory.frames(region, 64, layout)?;
        let frames = RunFrames::new(
            memory.frames(region, 128, layout)?,
            memory.frames(region, 64, layout)?,
        )?
        .with_cancellation(&memory, region, 4, 4)?;
        let cleanup = crate::PreparedCleanupConfig::new(
            crate::PreparedCleanupPool::<FetchFailure>::prepare(&memory, region, 16, 4)?,
            memory.frames(
                region,
                16,
                crate::PreparedCleanupPool::<FetchFailure>::frame_layout(),
            )?,
        );
        let failures = crate::PreparedCleanupConfig::new(
            crate::PreparedCleanupPool::<std::convert::Infallible>::prepare(
                &memory, region, 8, 4,
            )?,
            memory.frames(
                region,
                8,
                crate::PreparedCleanupPool::<std::convert::Infallible>::frame_layout(),
            )?,
        );
        let (headers, responses) = prepare_rejection_responses(&memory, region)?;
        let scopes = crate::effect_scope! {prepare_pool;memory:memory,metadata:region,scopes:1,limits:crate::PreparedScopeLimits {finalizers:1,segments:0},callbacks:memory.frames(region,16,layout)?,cleanup:cleanup.try_clone()?,}?;
        let execution =
            crate::effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
        let storage =
            crate::effect! {construction;pool:&recipes,on_capacity:FetchFailure::Memory,}?;
        let requests = HttpRequestMemory::prepare(
            &memory,
            region,
            HttpRequestMemoryCapacity {
                urls: 1,
                url_bytes: 128,
                extension_methods: 0,
                extension_method_bytes: 0,
                bodies: 0,
                body_bytes: 0,
            },
        )?;
        let sealed = memory.seal();
        Ok(RejectionFixture {
            _memory: sealed,
            frames,
            cleanup,
            failures,
            headers,
            responses,
            scopes,
            execution,
            storage,
            requests,
        })
    }

    fn run_rejection_case(
        fail_close: bool,
        panic_fill: bool,
    ) -> Result<(), Box<dyn std::error::Error>> {
        let f = prepare_rejection_fixture()?;
        let started = Arc::new(AtomicUsize::new(0));
        let closed = Arc::new(AtomicUsize::new(0));
        let body_calls = Arc::new(AtomicUsize::new(0));
        let provider = Arc::new(Provider {
            started: started.clone(),
            closed: closed.clone(),
            fail_close,
            panic_fill,
        });
        let called = body_calls.clone();
        let body_storage = f.storage.try_clone()?;
        let program = with_response(
            &f.storage,
            &HttpResponseContext {
                cleanup: &f.cleanup,
                response_failures: &f.failures,
                response_memory: &f.responses,
            },
            &f.execution,
            f.requests.request(
                "http://fixture.invalid/headers",
                HttpMethod::Get,
                HttpHeaders::new(),
                None,
            )?,
            |_| true,
            |error| error,
            move |_| {
                called.fetch_add(1, Ordering::SeqCst);
                crate::effect_sync! {storage:&body_storage,body:||(),}
            },
        );
        let (outcome, allocations) = crate::telemetry::counted_test_allocations(|| {
            let mut pending = pin!(program.run_with_frames(provider, f.frames.try_clone()?));
            let mut outcome = None;
            for _ in 0..4096 {
                if let Poll::Ready(exit) = pending
                    .as_mut()
                    .poll(&mut Context::from_waker(Waker::noop()))
                {
                    outcome = Some(exit);
                    break;
                }
            }
            outcome.ok_or(MemoryError::Busy)
        });
        let outcome = outcome?;
        if !panic_fill {
            assert_eq!(
                allocations, 0,
                "response header rejection/retirement allocated globally"
            );
        }
        drop(program);
        match (fail_close, panic_fill, outcome) {
            (false, false, Exit::Fail(FetchFailure::Memory(MemoryError::NoSlot))) => (),
            (true, panic_fill, Exit::FinalizationFailed(details)) => {
                if panic_fill {
                    assert!(
                        matches!(details.primary, crate::PrimaryOutcome::Defected(defect) if defect.kind() == crate::DefectKind::CallbackPanic)
                    );
                } else {
                    assert!(matches!(
                        details.primary,
                        crate::PrimaryOutcome::Failed(FetchFailure::Memory(MemoryError::NoSlot))
                    ));
                }
                assert!(
                    matches!(details.first, crate::CleanupFailure::ReleaseDefect(defect) if defect.kind() == crate::DefectKind::Library(crate::LibraryDefect::ProviderClosed))
                );
                assert!(details.rest.is_empty());
            }
            (_, _, outcome) => {
                return Err(format!("response overflow lost typed outcome: {outcome:?}").into());
            }
        }
        assert_eq!(started.load(Ordering::SeqCst), 1);
        assert_eq!(closed.load(Ordering::SeqCst), 1);
        assert_eq!(body_calls.load(Ordering::SeqCst), 0);
        assert_eq!(f.scopes.active(), 0);
        assert_eq!(f.frames.work.active(), 0);
        assert_eq!(f.frames.cleanup.active(), 0);
        assert!(f.responses.reads.try_checkout().is_ok());
        assert!(f.headers.builder().is_ok());
        Ok(())
    }

    #[test]
    fn oversized_response_headers_retire_before_typed_refusal_and_preserve_close_failure()
    -> Result<(), Box<dyn std::error::Error>> {
        let (_, positive) =
            crate::telemetry::counted_test_allocations(|| std::hint::black_box(Box::new(1usize)));
        assert!(positive > 0, "allocation counter positive control");
        for (fail_close, panic_fill) in [(false, false), (true, false), (true, true)] {
            run_rejection_case(fail_close, panic_fill)?;
        }
        Ok(())
    }
}
