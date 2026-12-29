//! Scoped axum host and the single native request interpretation boundary.

use crate::body::{BodySignal, BodySignalWait};
use crate::{
    BodyOutcome, BodyPolicy, Endpoint, Pipeline, Reply, Request, RequestCompletion,
    ResponseHeaders, Router, ServerError,
};
use crate::{
    effect_die, effect_from_result, effect_future, effect_recover, effect_resource, effect_scope,
    effect_uninterruptible, endpoint, pipeline, registered,
};
use axum::body::{Body, Bytes};
use axum::extract::FromRequestParts;
use effect::effect;
use effect::{
    Cancellation, Defect, Effect, Exit, HasCancellation, HasTaskSpawner, NativeContext,
    PreparedSemaphore, PreparedSemaphoreError, PreparedSemaphorePermit, Scope,
    memory::{MemoryError, MetadataLock},
};
use futures_util::StreamExt;
use http::{HeaderValue, Method, StatusCode};
use http_body::Body as _;
use std::collections::BTreeMap;
use std::convert::Infallible;
use std::future::Future;
use std::net::SocketAddr;
use std::num::NonZeroUsize;
use std::ops::ControlFlow::{self, Break, Continue};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::{oneshot, watch};
use tokio::{pin, select};
use tower::service_fn;

/// Static response metadata and payload for an admission-capacity refusal.
#[derive(Clone, Copy)]
pub struct StaticOverloadReply {
    /// Status for the static response sent on admission refusal.
    status: crate::BodyStatus,
    /// Static payload shared without copying when the refusal response is built.
    body: &'static [u8],
}
impl StaticOverloadReply {
    /// Select an HTTP status that accepts a body and a static response payload.
    #[must_use]
    pub const fn new(status: crate::BodyStatus, body: &'static [u8]) -> Self {
        Self { status, body }
    }

    fn response(self) -> http::Response<Body> {
        let mut response = http::Response::new(Body::from(Bytes::from_static(self.body)));
        *response.status_mut() = self.status.native();
        response
    }
}

/// Move the request and its mutually exclusive terminal outcomes together.
struct NativeResponseState<E: Send + 'static> {
    /// Owned request whose headers, cancellation and response policy survive selection.
    request: Request,
    /// Already prepared response, consumed instead of observing the routed fiber.
    ready: Option<http::Response<Body>>,
    /// Retained driver joined when selection has not already produced a response or failure.
    routed: Option<effect::Fiber<http::Response<Body>, E>>,
    /// Primary failure moved intact into terminal response and cleanup processing.
    failure: Option<Exit<(), E>>,
    /// Capacity refusal used during terminal response selection.
    capacity: Option<effect::memory::MemoryError>,
}

/// Resources and refusal policy selected before endpoint dispatch.
struct EndpointDispatchResources {
    /// Static response selected for a capacity refusal.
    on_capacity: Option<StaticOverloadReply>,
    /// Preadmitted byte leases passed to endpoint interpretation.
    bytes: Option<crate::prepared_endpoint::EndpointByteLeases>,
}

/// Selection handshake gates retain their existing owners and send order.
struct NativeSelectionGates<E: Send + 'static, R: Send + Sync + 'static> {
    /// Observe the chosen request/environment before transferring the routed driver.
    selected: SelectionReceiver<E, R>,
    /// Release terminal execution with its decorated native context.
    start: NativeContextSender<E, R>,
    /// Release matched authentication with the outer selection context.
    selection_start: NativeContextSender<E, R>,
}

/// The serving adapter's Tokio reactor is selected explicitly through R.
pub trait HasTokio {
    /// Borrow a caller-owned Tokio handle. The caller keeps its runtime alive through drain.
    fn tokio(&self) -> &tokio::runtime::Handle;
}
/// Native protocol selection. axum's compiled serving stack supplies these transports.
#[derive(Clone, Copy)]
pub enum HttpProtocols {
    /// HTTP/1 requires the crate's `http1` feature.
    Http1,
    /// HTTP/2 requires the crate's `http2` feature.
    Http2,
    /// Negotiate HTTP/1 and HTTP/2 through the compiled native serving stack.
    Http1And2,
}
type ConnectionServing = (
    HttpProtocols,
    Cancellation,
    Duration,
    Option<Duration>,
    Option<PreparedHttpLimits>,
    Option<PreparedHttp2ResetLimits>,
    Option<PreparedHttpTimeouts>,
);
/// Caller-selected HTTP/1 native parser controls. Configuring `max_headers` causes
/// Hyper to allocate header metadata per request; these are not region-backed.
#[derive(Clone, Copy, Debug)]
pub struct PreparedHttp1Limits {
    /// Maximum header field count.
    pub max_headers: usize,
    /// Native incomplete-head read-buffer limit; at least 8192 bytes.
    /// Allocator rounding and other native buffers are separate.
    pub read_buffer_bytes: usize,
}
/// Caller-selected HTTP/2 protocol and native buffer controls.
///
/// Upstream header abuse handling permits up to four times the nominal list
/// size and additional protocol overhead; native storage is not region-backed.
#[derive(Clone, Copy, Debug)]
pub struct PreparedHttp2Limits {
    /// Advertised maximum decoded header-list size.
    pub max_header_list_bytes: u32,
    /// Maximum frame payload size.
    pub max_frame_bytes: u32,
    /// Initial stream receive window.
    pub stream_window_bytes: u32,
    /// Initial connection receive window.
    pub connection_window_bytes: u32,
    /// Native per-stream send-capacity target; an individual application
    /// buffer and its backing can exceed this value.
    pub max_send_buffer_bytes: usize,
}
/// Explicit optional native limits for the selected protocols; no defaults.
#[derive(Clone, Copy, Debug)]
pub struct PreparedHttpLimits {
    /// HTTP/1 controls, when selected.
    pub http1: Option<PreparedHttp1Limits>,
    /// HTTP/2 controls, when selected.
    pub http2: Option<PreparedHttp2Limits>,
}
/// Caller-selected native HTTP/2 reset-retention limits. These control protocol
/// behavior, not allocator bytes; zero keeps the native zero-limit meaning.
#[derive(Clone, Copy, Debug)]
pub struct PreparedHttp2ResetLimits {
    /// Maximum pending accepted streams reset by the peer.
    pub pending_accept_resets: usize,
    /// Maximum locally generated error resets before GOAWAY.
    pub local_error_resets: usize,
}
/// Caller-selected tracked HTTP connection deadlines. No timeout is implied.
#[derive(Clone, Copy, Debug)]
pub struct PreparedHttpTimeouts {
    /// Time from socket acceptance through the first fully parsed request head,
    /// including protocol/preface detection. This is not a TLS handshake deadline.
    pub first_head: Option<Duration>,
    /// Time without positive-byte network reads or writes while HTTP owns the socket.
    /// Separately upgraded sessions are outside this deadline.
    pub idle: Option<Duration>,
}
#[derive(Clone)]
/// Prepared queue admission authority paired with the configured wait bound.
struct PreparedRequestQueue {
    /// Semaphore owning prepared request queue permits.
    gate: Arc<PreparedSemaphore>,
    /// Maximum time spent waiting for queue admission.
    wait: Duration,
}
impl PreparedRequestQueue {
    async fn admit(&self, stop: &Cancellation) -> Result<PreparedSemaphorePermit, MemoryError> {
        if stop.is_requested() {
            return Err(MemoryError::NoSlot);
        }
        if let Some(permit) = self
            .gate
            .try_acquire_now(NonZeroUsize::MIN)
            .map_err(|error| match error {
                PreparedSemaphoreError::Memory(error) => error,
                PreparedSemaphoreError::Semaphore(_) => MemoryError::NoSlot,
            })?
        {
            if stop.is_requested() {
                return Err(MemoryError::NoSlot);
            }
            return Ok(permit);
        }
        let deadline = tokio::time::Instant::now()
            .checked_add(self.wait)
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let acquire = self
            .gate
            .acquire(NonZeroUsize::MIN)
            .map_err(|error| match error {
                PreparedSemaphoreError::Memory(error) => error,
                PreparedSemaphoreError::Semaphore(_) => MemoryError::NoSlot,
            })?;
        let stopped = stop.try_cancelled()?;
        select! {
            biased;
            () = stopped => Err(MemoryError::NoSlot),
            result = tokio::time::timeout_at(deadline, acquire) => {
                let permit = result.map_err(|_| MemoryError::NoSlot)?
                    .map_err(|_| MemoryError::NoSlot)?;
                if stop.is_requested() || tokio::time::Instant::now() >= deadline {
                    return Err(MemoryError::NoSlot);
                }
                Ok(permit)
            }
        }
    }
}
/// Explicit graceful-drain policy, measured in wall-clock duration.
#[derive(Clone, Copy)]
pub struct HostPolicy {
    /// Time allowed for native connections to drain before request cancellation.
    pub drain: Duration,
}
/// A request environment resolver runs after native routing and ordered pre-environment hooks.
pub struct RequestBinding<E: Send + 'static, R: Send + Sync + 'static> {
    /// Resolver receives request ownership and the original environment through Effect.
    resolve: Arc<dyn Fn(Request) -> Effect<Arc<R>, E, R> + Send + Sync>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for RequestBinding<E, R> {
    /// Share environment selection code without cloning request/application values.
    fn clone(&self) -> Self {
        Self {
            resolve: self.resolve.clone(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> RequestBinding<E, R> {
    /// Select fresh request state through the same application R; no second runtime generic exists.
    pub fn new(resolve: impl Fn(Request) -> Effect<Arc<R>, E, R> + Send + Sync + 'static) -> Self {
        Self {
            resolve: Arc::new(resolve),
        }
    }
}
/// Explicit terminal/native policy. E remains typed; defects and ordered cleanup are retained.
pub struct ServerPolicy<E: Send + 'static, R: Send + Sync + 'static> {
    /// Response queue/chunk policy applied only after selecting this request environment.
    pub body: BodyPolicy,
    /// Native transport/input/configuration errors enter the application's E channel once.
    pub(crate) native_error: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    /// One scoped application-error renderer; its own failure is never rendered recursively.
    pub(crate) on_error: Arc<ErrorRenderer<E, R>>,
    /// Completion sees selected R and the full final exit after joined asynchronous cleanup.
    observers: Arc<Vec<Arc<CompletionObserver<E, R>>>>,
    /// Host drain policy retains request cleanup after native shutdown.
    pub host: HostPolicy,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for ServerPolicy<E, R> {
    /// Share immutable selected policies, never application failures.
    fn clone(&self) -> Self {
        Self {
            body: self.body,
            native_error: self.native_error.clone(),
            on_error: self.on_error.clone(),
            observers: self.observers.clone(),
            host: self.host,
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> ServerPolicy<E, R> {
    /// Construct the explicit error/body/drain boundary without acquiring a host.
    pub fn new(
        body: BodyPolicy,
        host: HostPolicy,
        native_error: impl Fn(ServerError) -> E + Send + Sync + 'static,
        on_error: impl Fn(E) -> Effect<Reply<E, R>, E, R> + Send + Sync + 'static,
    ) -> Self {
        Self {
            body,
            host,
            native_error: Arc::new(native_error),
            on_error: Arc::new(on_error),
            observers: Arc::new(Vec::new()),
        }
    }
    /// Append ordered final-body observation after request cleanup. Callback construction borrows E;
    /// its returned Effect owns any selected observation data and cannot retain borrowed errors.
    #[must_use]
    pub fn on_exit(
        mut self,
        observe: impl Fn(&R, &Request, &RequestCompletion<E>) -> Effect<(), E, R>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        Arc::make_mut(&mut self.observers).push(Arc::new(observe));
        self
    }
}
/// Native insertion point before environment resolution, after route classification is installed.
///
/// Matched endpoints also expose registration metadata/captures; native short circuits expose
/// [`RouteKind::Native`] so integrations can retain the native service's policy decision.
pub type RequestHook<E, R> = Arc<dyn Fn(Request) -> Effect<(), E, R> + Send + Sync>;
/// A mutable native request stage before actual router selection. The supplied scope
/// retains explicitly registered resources until all response work and cleanup settle.
pub type RoutingHook<E, R> = Arc<
    dyn Fn(crate::RoutingRequest, Scope<E>) -> Effect<crate::RoutingRequest, E, R> + Send + Sync,
>;
type RoutingStageResult = Result<crate::RoutingRequest, effect::memory::MemoryError>;
type CheckedRoutingHook<E, R> = Arc<
    dyn Fn(
            crate::RoutingRequest,
            Request,
            Option<crate::RoutingSnapshotReservation>,
            Scope<E>,
        ) -> Effect<RoutingStageResult, E, R>
        + Send
        + Sync,
>;
enum RoutingStage<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(RoutingHook<E, R>),
    Checked {
        updated_head: bool,
        stage: CheckedRoutingHook<E, R>,
    },
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for RoutingStage<E, R> {
    fn clone(&self) -> Self {
        match self {
            Self::Ordinary(stage) => Self::Ordinary(stage.clone()),
            Self::Checked {
                updated_head,
                stage,
            } => Self::Checked {
                updated_head: *updated_head,
                stage: stage.clone(),
            },
        }
    }
}
/// Typed all-response decoration after native/Effect route execution and before commitment.
/// Request metadata includes the exact transport peer and any forwarding/nonce state.
pub type ResponseHook<E, R> =
    Arc<dyn Fn(Request, http::Response<Body>) -> Effect<http::Response<Body>, E, R> + Send + Sync>;
/// Outer request decorator receives the complete scoped program, including joined cleanup and
/// terminal observers. Optional integrations supply it without introducing dependencies into Server.
pub type RequestDecorator<E, R> =
    Arc<dyn Fn(Request, Effect<(), E, R>) -> Effect<(), E, R> + Send + Sync>;
/// Inert application description. Acquiring/listening starts only at `run`/`with_host`.
pub struct Server<E: Send + 'static, R: Send + Sync + 'static> {
    /// Explicit application/native failure and ownership boundary.
    pub policy: ServerPolicy<E, R>,
    /// Fresh environment resolver selected through R.
    pub environment: RequestBinding<E, R>,
    /// Caller-selected native listener address; no hidden port exists.
    pub listen: SocketAddr,
    /// Native compiled transport selection.
    pub protocols: HttpProtocols,
    /// Ordered lazy registration descriptions.
    pub routes: Router<E, R>,
    /// Explicit HTTP/1 header deadline; absent preserves native builder behavior.
    http1_header_timeout: Option<Duration>,
    /// Optional parser and buffer limits for enabled HTTP protocols.
    prepared_http_limits: Option<PreparedHttpLimits>,
    /// Optional native HTTP/2 reset limits.
    prepared_http2_reset_limits: Option<PreparedHttp2ResetLimits>,
    /// Optional first-head and idle deadlines for tracked connections.
    prepared_http_timeouts: Option<PreparedHttpTimeouts>,
    /// Prepared request admission queue, when installed.
    request_queue: Option<PreparedRequestQueue>,
    /// Optional limits applied to native response observation.
    response_limits: Option<crate::PreparedResponseLimits>,
    /// Static body response available for admission refusal.
    overload_reply: Option<StaticOverloadReply>,
    /// Prepared pool retaining connections through child and request retirement.
    endpoint_hosting:
        Option<crate::prepared_connection_retention::ConnectionRetentionPoolOwner<E, R>>,
    /// Registry containing reusable native request slots.
    native_slots: Option<crate::prepared_native_slot::NativeSlotRegistryOwner<E, R>>,
    /// Pool of prepared request channels and their owning controls.
    request_controls: Option<crate::prepared_request_control::RequestControlPoolOwner<E, R>>,
    /// Prepared completion and channel backing selected at startup.
    body_pool: Option<crate::prepared_body_completion::BodyPoolOwner>,
    /// Pool of prepared endpoint observation batches.
    observer_batches: Option<crate::prepared_observers::ObserverBatchPoolOwner<E, R>>,
    /// Prepared request and snapshot storage owner.
    request_storage: Option<crate::PreparedRequestStorageOwner>,
    /// Prepared byte leases used by endpoint execution.
    request_byte_pools: Option<Arc<crate::PreparedEndpointBytePools>>,
    /// Prepared pool for request-local native response headers.
    response_headers: Option<Arc<crate::PreparedResponseHeadersPool>>,
    /// Ordered native auth/culture/correlation stages before resolving R.
    pub(crate) request_hooks: Vec<RequestHook<E, R>>,
    /// Ordered mutable native stages run before axum matches a route.
    routing_hooks: Vec<RoutingStage<E, R>>,
    /// Ordered typed response stages cover every native/application response.
    response_hooks: Vec<ResponseHook<E, R>>,
    /// Outer middleware surrounds all request short circuits and body completion.
    pub(crate) middleware: Pipeline<E, R>,
    /// Outer decorators wrap complete scoped execution and terminal observation in declaration order.
    decorators: Vec<RequestDecorator<E, R>>,
    /// Root-environment decorators begin after classification and before authentication/selection.
    selection_decorators: Vec<RequestDecorator<E, R>>,
    /// Native builder/app hooks are applied before startup.
    pub(crate) configure: Vec<Arc<RouterConfigurator>>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Server<E, R> {
    pub(crate) const fn select_response_limits(&mut self, limits: crate::PreparedResponseLimits) {
        self.response_limits = Some(limits);
    }
    /// Select the reply for capacity refusal before a prepared request enters routing.
    #[must_use]
    pub const fn with_overload_reply(mut self, reply: StaticOverloadReply) -> Self {
        self.overload_reply = Some(reply);
        self
    }
    pub(crate) fn observer_count(&self) -> usize {
        self.policy.observers.len()
    }
    pub(crate) const fn has_prepared_request_storage(&self) -> bool {
        self.request_storage.is_some()
    }
    pub(crate) const fn has_prepared_response_headers(&self) -> bool {
        self.response_headers.is_some()
    }
    /// Construct an inert server with all runtime/listener/policy selections explicit.
    #[must_use]
    pub fn new(
        policy: ServerPolicy<E, R>,
        environment: RequestBinding<E, R>,
        listen: SocketAddr,
        protocols: HttpProtocols,
        routes: Router<E, R>,
    ) -> Self {
        Self {
            policy,
            environment,
            listen,
            protocols,
            routes,
            http1_header_timeout: None,
            prepared_http_limits: None,
            prepared_http2_reset_limits: None,
            prepared_http_timeouts: None,
            request_queue: None,
            response_limits: None,
            overload_reply: None,
            endpoint_hosting: None,
            native_slots: None,
            request_controls: None,
            body_pool: None,
            observer_batches: None,
            request_storage: None,
            request_byte_pools: None,
            response_headers: None,
            request_hooks: Vec::new(),
            routing_hooks: Vec::new(),
            response_hooks: Vec::new(),
            middleware: Pipeline::new(),
            decorators: Vec::new(),
            selection_decorators: Vec::new(),
            configure: Vec::new(),
        }
    }
    /// Select the HTTP/1 request-header deadline without changing HTTP/2 policy.
    /// Before listening, the host rejects this setting when HTTP/1 is disabled
    /// or unselected, or the duration exceeds the selected Tokio clock range.
    /// The selected runtime needs a time driver; the native timer and its sleep
    /// allocations remain ordinary runtime storage.
    #[must_use]
    pub const fn with_http1_header_timeout(mut self, timeout: Duration) -> Self {
        self.http1_header_timeout = Some(timeout);
        self
    }
    /// Prepare finite endpoint/lifecycle tracking storage at startup. Hyper
    /// parser and Tokio task allocations remain ordinary native allocations.
    #[allow(dead_code)] // Kept internal until prepared host results retain terminal origins.
    pub(crate) fn with_prepared_endpoint_hosting(
        mut self,
        memory: &effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
        connections: usize,
        requests_per_connection: usize,
        children_per_connection: usize,
        controls: Option<crate::PreparedRequestControlCapacity>,
    ) -> Result<Self, effect::memory::MemoryError> {
        let request_slots = connections
            .checked_mul(requests_per_connection)
            .ok_or(effect::memory::MemoryError::ArithmeticOverflow)?;
        let native_slots = effect::memory::RegionalOwner::try_new_in(
            crate::prepared_native_slot::NativeSlotRegistry::prepare(
                memory,
                region,
                request_slots,
            )?,
            memory.allocator(region)?,
        )?;
        let request_controls = crate::prepared_request_control::RequestControlPool::prepare_owner(
            memory,
            region,
            request_slots,
            controls,
        )?;
        let body_pool = controls
            .map(|controls| {
                crate::prepared_body_completion::BodyPool::prepare(
                    memory,
                    region,
                    controls.body_records,
                    controls.body_listeners,
                )
                .and_then(|pool| {
                    effect::memory::RegionalOwner::try_new_in(pool, memory.allocator(region)?)
                })
            })
            .transpose()?;
        let observer_batches = crate::prepared_observers::ObserverBatchPool::prepare_owner(
            memory,
            region,
            request_slots,
            self.policy.observers.len(),
        )?;
        self.endpoint_hosting = Some(
            crate::prepared_connection_retention::ConnectionRetentionPool::prepare_owner(
                memory,
                region,
                connections,
                requests_per_connection,
                children_per_connection,
            )?,
        );
        self.native_slots = Some(native_slots);
        self.request_controls = Some(request_controls);
        self.body_pool = body_pool;
        self.observer_batches = Some(observer_batches);
        Ok(self)
    }
    pub(crate) fn install_request_storage(&mut self, pool: crate::PreparedRequestStorageOwner) {
        self.request_storage = Some(pool);
    }
    pub(crate) fn install_request_byte_pools(
        &mut self,
        pools: Arc<crate::PreparedEndpointBytePools>,
    ) {
        self.request_byte_pools = Some(pools);
    }
    pub(crate) fn install_response_headers(
        &mut self,
        pool: Arc<crate::PreparedResponseHeadersPool>,
    ) {
        self.response_headers = Some(pool);
    }
    pub(crate) fn install_request_control_admission(
        &mut self,
        admission: effect::memory::Admission<'static, 1>,
    ) -> Result<(), effect::memory::MemoryError> {
        let pool = self
            .request_controls
            .as_mut()
            .ok_or(effect::memory::MemoryError::UnsupportedRunContract)?;
        effect::memory::RegionalOwner::get_mut(pool)
            .ok_or(effect::memory::MemoryError::Busy)?
            .install_admission(admission)
    }
    pub(crate) const fn select_http_timeouts(&mut self, timeouts: PreparedHttpTimeouts) {
        self.prepared_http_timeouts = Some(timeouts);
    }
    pub(crate) fn select_request_queue(&mut self, gate: Arc<PreparedSemaphore>, wait: Duration) {
        self.request_queue = Some(PreparedRequestQueue { gate, wait });
    }
    pub(crate) fn select_http_limits(
        &mut self,
        limits: PreparedHttpLimits,
    ) -> Result<(), ServerError> {
        if limits.http1.is_some()
            && (!cfg!(feature = "http1") || matches!(self.protocols, HttpProtocols::Http2))
        {
            return Err(ServerError::Configuration(
                "HTTP/1 limits require HTTP/1".into(),
            ));
        }
        if limits.http2.is_some()
            && (!cfg!(feature = "http2") || matches!(self.protocols, HttpProtocols::Http1))
        {
            return Err(ServerError::Configuration(
                "HTTP/2 limits require HTTP/2".into(),
            ));
        }
        if limits
            .http1
            .is_some_and(|limit| limit.read_buffer_bytes < 8192)
        {
            return Err(ServerError::Configuration(
                "HTTP/1 read buffer must be at least 8192 bytes".into(),
            ));
        }
        if limits.http2.is_some_and(|limit| {
            !(16_384..=16_777_215).contains(&limit.max_frame_bytes)
                || limit.stream_window_bytes > i32::MAX as u32
                || limit.connection_window_bytes > i32::MAX as u32
                || limit.max_send_buffer_bytes > u32::MAX as usize
        }) {
            return Err(ServerError::Configuration(
                "HTTP/2 native limit out of range".into(),
            ));
        }
        self.prepared_http_limits = Some(limits);
        Ok(())
    }
    pub(crate) fn select_http2_reset_limits(
        &mut self,
        limits: PreparedHttp2ResetLimits,
    ) -> Result<(), ServerError> {
        if !cfg!(feature = "http2") || matches!(self.protocols, HttpProtocols::Http1) {
            return Err(ServerError::Configuration(
                "HTTP/2 reset limits require HTTP/2".into(),
            ));
        }
        self.prepared_http2_reset_limits = Some(limits);
        Ok(())
    }
    pub(crate) fn body_channel_demand(
        &self,
        capacity: crate::PreparedBodyChannelCapacity,
    ) -> Result<crate::PreparedBodyChannelDemand, effect::memory::MemoryError> {
        capacity.demand(self.policy.body)
    }
    pub(crate) fn install_body_channels(
        &mut self,
        memory: &effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
        capacity: crate::PreparedBodyChannelCapacity,
        cleanup: &effect::PreparedCleanupConfig<effect::QueueError>,
        panics: &effect::PreparedPanicPool,
    ) -> Result<(), effect::memory::MemoryError> {
        let pool = self
            .body_pool
            .as_mut()
            .ok_or(effect::memory::MemoryError::UnsupportedRunContract)?;
        let pool = effect::memory::RegionalOwner::get_mut(pool)
            .ok_or(effect::memory::MemoryError::Busy)?;
        if pool.channels_configured() {
            return Err(effect::memory::MemoryError::Busy);
        }
        let channels = crate::prepared_streaming_channel::BodyChannelPool::prepare_owner(
            memory,
            region,
            self.policy.body,
            capacity,
            cleanup,
            panics,
        )?;
        pool.install_channels(channels)
    }
    pub(crate) fn install_native_bytes_pool(
        &mut self,
        bytes: crate::PreparedNativeBytesPool,
    ) -> Result<(), effect::memory::MemoryError> {
        let pool = self
            .body_pool
            .as_mut()
            .ok_or(effect::memory::MemoryError::UnsupportedRunContract)?;
        effect::memory::RegionalOwner::get_mut(pool)
            .ok_or(effect::memory::MemoryError::Busy)?
            .install_bytes_pool(bytes)
    }
    pub(crate) fn install_json_writers(
        &mut self,
        writers: Arc<effect::PreparedJsonWriterPool>,
    ) -> Result<(), effect::memory::MemoryError> {
        let pool = self
            .body_pool
            .as_mut()
            .ok_or(effect::memory::MemoryError::UnsupportedRunContract)?;
        effect::memory::RegionalOwner::get_mut(pool)
            .ok_or(effect::memory::MemoryError::Busy)?
            .install_json_writers(writers)
    }
    pub(crate) fn install_body_completion_admission(
        &mut self,
        admission: effect::memory::Admission<'static, 1>,
    ) -> Result<(), effect::memory::MemoryError> {
        let pool = self
            .body_pool
            .as_mut()
            .ok_or(effect::memory::MemoryError::UnsupportedRunContract)?;
        effect::memory::RegionalOwner::get_mut(pool)
            .ok_or(effect::memory::MemoryError::Busy)?
            .install_admission(admission)
    }
    pub(crate) fn install_connection_admission(
        &mut self,
        admission: effect::memory::Admission<'static, 1>,
    ) -> Result<(), effect::memory::MemoryError> {
        let pool = self
            .endpoint_hosting
            .as_mut()
            .ok_or(effect::memory::MemoryError::UnsupportedRunContract)?;
        effect::memory::RegionalOwner::get_mut(pool)
            .ok_or(effect::memory::MemoryError::Busy)?
            .install_admission(admission)
    }
    pub(crate) fn install_observer_batch_admission(
        &mut self,
        admission: effect::memory::Admission<'static, 1>,
    ) -> Result<(), effect::memory::MemoryError> {
        let pool = self
            .observer_batches
            .as_mut()
            .ok_or(effect::memory::MemoryError::UnsupportedRunContract)?;
        effect::memory::RegionalOwner::get_mut(pool)
            .ok_or(effect::memory::MemoryError::Busy)?
            .install_admission(admission)
    }
    /// Transform mutable native metadata before actual axum route selection. Method override
    /// can parse a selected bounded compatible form through `routing.request()`; unread bodies
    /// transfer without buffering, and the form cache stays shared with the endpoint.
    #[must_use]
    pub fn before_routing(
        mut self,
        stage: impl Fn(crate::RoutingRequest, Scope<E>) -> Effect<crate::RoutingRequest, E, R>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        self.routing_hooks
            .push(RoutingStage::Ordinary(Arc::new(stage)));
        self
    }
    /// Transform routing with an admitted initial request and optional updated-head vacancy.
    /// A checked stage may report a typed memory refusal before authentication or body work.
    #[must_use]
    pub fn before_routing_checked(
        mut self,
        updated_head: bool,
        stage: impl Fn(
            crate::RoutingRequest,
            Request,
            Option<crate::RoutingSnapshotReservation>,
            Scope<E>,
        ) -> Effect<RoutingStageResult, E, R>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        self.routing_hooks.push(RoutingStage::Checked {
            updated_head,
            stage: Arc::new(stage),
        });
        self
    }
    /// Decorate every response before commitment, including native CORS/static/404/405 paths.
    /// Typed failures invoke the selected error renderer once; no detached body task is created.
    #[must_use]
    pub fn after_response(
        mut self,
        stage: impl Fn(Request, http::Response<Body>) -> Effect<http::Response<Body>, E, R>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        self.response_hooks.push(Arc::new(stage));
        self
    }
    /// Insert ordered request-native work after routing and before application environment resolution.
    /// This runs for matched endpoints and native short circuits. Inspect [`RouteKind`] when a
    /// policy applies only to endpoints; registration metadata and captures exist only when matched.
    #[must_use]
    pub fn before_environment(
        mut self,
        hook: impl Fn(Request) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Self {
        self.request_hooks.push(Arc::new(hook));
        self
    }
    /// Wrap the already-owned complete request program after selecting R. The decorator retains
    /// body delivery, ordered asynchronous cleanup and terminal observation inside one Effect.
    #[must_use]
    pub fn around_request(
        mut self,
        decorate: impl Fn(Request, Effect<(), E, R>) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Self {
        self.decorators.push(Arc::new(decorate));
        self
    }
    /// Wrap classification through terminal completion under the original host R. This begins
    /// after [`RouteKind`] and matched endpoint metadata/captures are installed, before every
    /// `before_environment` hook and the request resolver. The decorated interpreter context is
    /// handed to authentication/resolution, then retained when selected R runs endpoint work,
    /// final native body delivery, ordered cleanup and observers. Native short circuits use the
    /// same boundary. The decorator itself keeps root R; `around_request` and observers use
    /// selected R (or root R on selection failure). An integration needing one request span
    /// installs it here once, rather than also installing that span with `around_request`.
    #[must_use]
    pub fn around_selection(
        mut self,
        decorate: impl Fn(Request, Effect<(), E, R>) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Self {
        self.selection_decorators.push(Arc::new(decorate));
        self
    }
    /// Wrap every Effect request, including downstream short circuits, through body settlement.
    #[must_use]
    pub fn middleware(mut self, pipeline: Pipeline<E, R>) -> Self {
        self.middleware = self.middleware.append(pipeline);
        self
    }
    /// Retain a native axum/Tower configuration hook before accepting traffic. These layers run
    /// inside `before_routing`/`after_response` ownership, including native short-circuit responses.
    #[must_use]
    pub fn configure_app(
        mut self,
        configure: impl Fn(axum::Router) -> Result<axum::Router, ServerError> + Send + Sync + 'static,
    ) -> Self {
        self.configure.push(Arc::new(configure));
        self
    }
    /// Native builder configuration runs at the same explicit pre-start construction point.
    #[must_use]
    pub fn configure_builder(
        self,
        configure: impl Fn(axum::Router) -> Result<axum::Router, ServerError> + Send + Sync + 'static,
    ) -> Self {
        self.configure_app(configure)
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Server<E, R> {
    /// Share only inert configuration/registration descriptions; each run acquires a new native host.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if the selected regional request or body storage
    /// cannot be retained. No new native host is acquired by this operation.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            policy: self.policy.clone(),
            environment: self.environment.clone(),
            listen: self.listen,
            protocols: self.protocols,
            routes: self.routes.clone(),
            http1_header_timeout: self.http1_header_timeout,
            prepared_http_limits: self.prepared_http_limits,
            prepared_http2_reset_limits: self.prepared_http2_reset_limits,
            prepared_http_timeouts: self.prepared_http_timeouts,
            request_queue: self.request_queue.clone(),
            response_limits: self.response_limits,
            overload_reply: self.overload_reply,
            endpoint_hosting: self
                .endpoint_hosting
                .as_ref()
                .map(effect::memory::RegionalOwner::try_clone)
                .transpose()?,
            native_slots: self
                .native_slots
                .as_ref()
                .map(effect::memory::RegionalOwner::try_clone)
                .transpose()?,
            request_controls: self
                .request_controls
                .as_ref()
                .map(effect::memory::RegionalOwner::try_clone)
                .transpose()?,
            body_pool: self
                .body_pool
                .as_ref()
                .map(effect::memory::RegionalOwner::try_clone)
                .transpose()?,
            observer_batches: self
                .observer_batches
                .as_ref()
                .map(effect::memory::RegionalOwner::try_clone)
                .transpose()?,
            request_storage: self
                .request_storage
                .as_ref()
                .map(crate::PreparedRequestStorageOwner::try_clone)
                .transpose()?,
            request_byte_pools: self.request_byte_pools.clone(),
            response_headers: self.response_headers.clone(),
            request_hooks: self.request_hooks.clone(),
            routing_hooks: self.routing_hooks.clone(),
            response_hooks: self.response_hooks.clone(),
            middleware: self.middleware.clone(),
            decorators: self.decorators.clone(),
            selection_decorators: self.selection_decorators.clone(),
            configure: self.configure.clone(),
        })
    }
}
/// Running host handle; requesting stop signals native drain and never aborts request finalizers.
pub struct ServerHost {
    /// Actual listener address, including OS-selected port when explicitly requested.
    pub address: SocketAddr,
    /// Native graceful stop request.
    stop: Cancellation,
    /// Startup/shutdown acknowledgment shared by use/close paths.
    stopped: watch::Receiver<bool>,
}
impl ServerHost {
    ///
    /// # Errors
    ///
    /// Returns the checked cancellation-owner refusal if the stop token cannot
    /// be retained. The original host remains live.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            address: self.address,
            stop: self.stop.try_clone()?,
            stopped: self.stopped.clone(),
        })
    }
    /// Begin native graceful drain. Repeated calls share one terminal request.
    pub fn stop(&self) {
        let _ = self.stop.request();
    }
    /// Await native serving completion; enclosing Effect scope additionally joins request cleanup.
    pub async fn drained(&self) {
        let mut stopped = self.stopped.clone();
        while !*stopped.borrow_and_update() {
            if stopped.changed().await.is_err() {
                break;
            }
        }
    }
}
/// Scope authority selected by the caller before any host acquisition.
struct HostScopes<E: Send + 'static, R: Send + Sync + 'static> {
    /// Caller-selected region used to construct host effects.
    storage: effect::EffectConstruction<R, E>,
    /// Prepared authority used to admit scoped host work.
    execution: effect::PreparedScopedExecution<E>,
    /// One-shot startup resources guarded until the host takes them.
    startup: MetadataLock<HostStartup<E, R>>,
}

/// Invocation-owned terminal and cleanup resources moved into the running host.
/// Optional fields are consumed as startup establishes each corresponding owner.
pub struct HostStartup<E: Send + 'static, R: Send + Sync + 'static> {
    /// Prepared terminal handoff selected for the running host.
    pub(crate) terminal: Option<crate::prepared_terminal::TerminalHandle<E, R>>,
    /// Cleanup accumulators reserved for connection serving.
    pub(crate) serving_cleanup: Option<[effect::CleanupFailures<E>; 2]>,
    /// Cleanup capacity reserved for host termination.
    pub(crate) host_cleanup: Option<effect::CleanupFailures<E>>,
    /// Prepared waiter for cleanup-capacity return.
    pub(crate) cleanup_waiter: Option<effect::CleanupReturnWaiter<E>>,
}
/// Retained native host/request interpretation context, never a global service locator.
struct Boundary<E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared caller-selected authority for host and request scopes.
    scopes: effect::memory::SharedFrameValue<HostScopes<E, R>>,
    /// Optional prepared cancellation tree used by requests.
    request_cancellations: Option<effect::PreparedCancellationTree>,
    /// Optional bounds applied when observing the native response.
    response_limits: Option<crate::PreparedResponseLimits>,
    /// Static capacity-refusal policy available to the boundary.
    overload_reply: Option<StaticOverloadReply>,
    /// Prepared request admission queue selected during startup.
    request_queue: Option<PreparedRequestQueue>,
    /// Registry from which native request slots are retained.
    native_slots: Option<crate::prepared_native_slot::NativeSlotRegistryOwner<E, R>>,
    /// Pool for prepared native response and selection channels.
    request_controls: Option<crate::prepared_request_control::RequestControlPoolOwner<E, R>>,
    /// Prepared backing used to track body completion.
    body_pool: Option<crate::prepared_body_completion::BodyPoolOwner>,
    /// Pool admitting terminal observer batches.
    observer_batches: Option<crate::prepared_observers::ObserverBatchPoolOwner<E, R>>,
    /// Prepared storage for request owners and snapshots.
    request_storage: Option<crate::PreparedRequestStorageOwner>,
    /// Prepared byte pools retained for endpoint execution.
    request_byte_pools: Option<Arc<crate::PreparedEndpointBytePools>>,
    /// Prepared backing for applying request-local response headers.
    response_headers: Option<Arc<crate::PreparedResponseHeadersPool>>,
    /// Prepared terminal handler retained across request execution.
    terminal: Option<crate::prepared_terminal::TerminalHandle<E, R>>,
    /// Cleanup configuration selected for native request work.
    cleanup: Option<effect::PreparedCleanupConfig<E>>,
    /// Optional prepared dispatcher for native child work.
    native_tasks: Option<Arc<dyn crate::prepared_native_task::NativeTaskDispatch<E, R>>>,
    /// Optional prepared selector for connection tasks.
    connection_tasks: Option<PreparedConnectionSelectionOwner<E, R>>,
    /// One-shot pair of cleanup accumulators taken by connection serving.
    serving_cleanup: Mutex<Option<[effect::CleanupFailures<E>; 2]>>,
    /// One-shot waiter for the return of cleanup capacity.
    cleanup_waiter: Mutex<Option<effect::CleanupReturnWaiter<E>>>,
    /// Host scope owns all admitted request fibers until their asynchronous cleanup settles.
    scope: Scope<E>,
    /// Existing interpreter context carries tracing and selected native instrumentation.
    context: NativeContext,
    /// Original application environment used only for pre-request selection.
    environment: Arc<R>,
    /// Shared immutable terminal/body policy.
    policy: ServerPolicy<E, R>,
    /// Selected fresh environment resolver.
    binding: RequestBinding<E, R>,
    /// Ordered native request stages after route matching.
    hooks: Vec<RequestHook<E, R>>,
    /// Actual outer native request transforms and response decoration.
    routing_hooks: Vec<RoutingStage<E, R>>,
    /// All-response stages under selected request ownership.
    response_hooks: Arc<[ResponseHook<E, R>]>,
    /// Outer Effect middleware around short circuits and endpoint bodies.
    middleware: Pipeline<E, R>,
    /// Integrations wrap complete scope/finalization and terminal observation.
    decorators: Vec<RequestDecorator<E, R>>,
    /// Root-R outer context begins before native authentication and request selection.
    selection_decorators: Arc<[RequestDecorator<E, R>]>,
    /// True when every registered route/fallback is an unscoped direct `Effect` without prepared-graph hooks.
    fast_direct_routes: bool,
    /// True when the root router installs an Effect fallback covering unmatched paths/methods.
    has_effect_fallback: bool,
}
/// Native route classification is installed by Server before post-route policy selection.
/// It carries no authentication authority; native layers retain their own ordered policy.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RouteKind {
    /// A matched Effect endpoint runs scoped application/authentication stages.
    Endpoint,
    /// A native service/layer/404/405 short circuit owns its native response decision.
    Native,
}
#[cfg(feature = "websocket")]
/// Native request extension retaining the pending upgrade or its retention refusal.
/// Cloning preserves a failure instead of manufacturing an admitted upgrade.
pub struct PendingUpgradeExtension(
    pub(crate) Result<crate::websocket::PendingUpgrade, effect::memory::MemoryError>,
);
#[cfg(feature = "websocket")]
impl Clone for PendingUpgradeExtension {
    fn clone(&self) -> Self {
        Self(match &self.0 {
            Ok(pending) => pending.try_clone(),
            Err(error) => Err(*error),
        })
    }
}

/// Actual outer transport completion also keeps endpoint resources alive through
/// native compression/layers that may finish reading upstream before wire framing ends.
struct OuterDelivery(Result<BodySignal, effect::memory::MemoryError>);
impl Clone for OuterDelivery {
    fn clone(&self) -> Self {
        Self(
            self.0
                .as_ref()
                .map_err(|error| *error)
                .and_then(BodySignal::try_clone),
        )
    }
}
/// Upstream completion is distinct from final layered transport completion.
struct EndpointDelivery(Result<BodySignal, effect::memory::MemoryError>);
impl Clone for EndpointDelivery {
    fn clone(&self) -> Self {
        Self(
            self.0
                .as_ref()
                .map_err(|error| *error)
                .and_then(BodySignal::try_clone),
        )
    }
}
/// Selected environment handshake before endpoint work starts; native short circuits
/// perform the same post-route selection in the retained outer owner.
pub struct NativeSelection<R> {
    /// Final routed/native metadata and its checked body owner.
    request: Request,
    /// Actual selected request capabilities.
    environment: Arc<R>,
    /// A failed selection uses original services without rebasing root cancellation.
    selected: bool,
}
enum ClassificationSender<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(watch::Sender<Option<Request>>),
    Prepared(crate::prepared_request_control::ClassificationProducer<E, R>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> ClassificationSender<E, R> {
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(sender) => Ok(Self::Ordinary(sender.clone())),
            Self::Prepared(sender) => Ok(Self::Prepared(sender.try_clone()?)),
        }
    }
}
enum ClassificationPublication<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(watch::Sender<Option<Request>>),
    Prepared(crate::prepared_request_control::ClassificationPublication<E, R>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> ClassificationSender<E, R> {
    fn reserve(&self) -> Result<ClassificationPublication<E, R>, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(sender) => Ok(ClassificationPublication::Ordinary(sender.clone())),
            Self::Prepared(sender) => sender.reserve().map(ClassificationPublication::Prepared),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> ClassificationPublication<E, R> {
    fn publish(self, request: Request) {
        match self {
            Self::Ordinary(sender) => {
                sender.send_replace(Some(request));
            }
            Self::Prepared(publication) => publication.publish(request),
        }
    }
}
enum SelectionSender<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(watch::Sender<Option<Arc<NativeSelection<R>>>>),
    Prepared(crate::prepared_request_control::SelectionProducer<E, R>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> SelectionSender<E, R> {
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(sender) => Ok(Self::Ordinary(sender.clone())),
            Self::Prepared(sender) => Ok(Self::Prepared(sender.try_clone()?)),
        }
    }
}
enum SelectionPublication<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(watch::Sender<Option<Arc<NativeSelection<R>>>>),
    Prepared(crate::prepared_request_control::SelectionPublication<E, R>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> SelectionSender<E, R> {
    fn reserve(&self) -> Result<SelectionPublication<E, R>, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(sender) => Ok(SelectionPublication::Ordinary(sender.clone())),
            Self::Prepared(sender) => sender.reserve().map(SelectionPublication::Prepared),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> SelectionPublication<E, R> {
    fn publish(self, selection: NativeSelection<R>) {
        match self {
            Self::Ordinary(sender) => {
                sender.send_replace(Some(Arc::new(selection)));
            }
            Self::Prepared(publication) => publication.publish(selection),
        }
    }
}
enum ClassificationReceiver<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(watch::Receiver<Option<Request>>),
    Prepared {
        receiver: effect::PreparedWatchReceiver<Option<Request>>,
        _owner: crate::prepared_request_control::RequestControlRef<E, R>,
    },
}
impl<E: Send + 'static, R: Send + Sync + 'static> ClassificationReceiver<E, R> {
    fn snapshot(&mut self) -> Result<Option<Request>, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(receiver) => receiver
                .borrow_and_update()
                .as_ref()
                .map(Request::try_clone)
                .transpose(),
            Self::Prepared { receiver, .. } => {
                let Some(view) = receiver.borrow_and_update()? else {
                    return Ok(None);
                };
                let borrow = view.borrow();
                borrow
                    .as_ref()
                    .and_then(|borrow| borrow.get())
                    .and_then(Option::as_ref)
                    .map(Request::try_clone)
                    .transpose()
            }
        }
    }
    async fn changed(&mut self) -> Result<(), ()> {
        match self {
            Self::Ordinary(receiver) => receiver.changed().await.map_err(|_| ()),
            Self::Prepared { receiver, .. } => receiver.changed().await.map_err(|_| ()),
        }
    }
}
enum SelectionReceiver<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(watch::Receiver<Option<Arc<NativeSelection<R>>>>),
    Prepared {
        receiver: effect::PreparedWatchReceiver<Option<NativeSelection<R>>>,
        _owner: crate::prepared_request_control::RequestControlRef<E, R>,
    },
}
impl<E: Send + 'static, R: Send + Sync + 'static> SelectionReceiver<E, R> {
    fn snapshot(&mut self) -> Result<Option<(Request, Arc<R>, bool)>, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(receiver) => receiver
                .borrow_and_update()
                .as_ref()
                .map(|selection| {
                    Ok((
                        selection.request.try_clone()?,
                        selection.environment.clone(),
                        selection.selected,
                    ))
                })
                .transpose(),
            Self::Prepared { receiver, .. } => {
                let Some(view) = receiver.borrow_and_update()? else {
                    return Ok(None);
                };
                let borrow = view.borrow();
                borrow
                    .as_ref()
                    .and_then(|borrow| borrow.get())
                    .and_then(|selection| selection.as_ref())
                    .map(|selection| {
                        Ok((
                            selection.request.try_clone()?,
                            selection.environment.clone(),
                            selection.selected,
                        ))
                    })
                    .transpose()
            }
        }
    }
    async fn changed(&mut self) -> Result<(), ()> {
        match self {
            Self::Ordinary(receiver) => receiver.changed().await.map_err(|_| ()),
            Self::Prepared { receiver, .. } => receiver.changed().await.map_err(|_| ()),
        }
    }
}
type PreparedOrigin<E, R> = effect::LeasedRunResult<(), Reply<E, R>, E>;
/// Native response paired with optional prepared ownership for transport retention.
pub type NativeResponse<E, R> = (
    http::Response<Body>,
    Option<crate::prepared_transport_body::TransportOrigin<E, R>>,
);
enum ObserverEffects<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(std::vec::IntoIter<Effect<(), E, R>>),
    Prepared(crate::prepared_observers::ObserverBatch<E, R>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> Iterator for ObserverEffects<E, R> {
    type Item = Effect<(), E, R>;
    fn next(&mut self) -> Option<Self::Item> {
        match self {
            Self::Ordinary(effects) => effects.next(),
            Self::Prepared(effects) => effects.pop_front(),
        }
    }
}
/// Complete front-phase request bundle. Failed acquisition drops all earlier
/// owners before returning, without mutating the incoming request.
/// Minimal request admission for hookless fast-dispatch requests that skip control channels.
struct FastRequestAdmission<E: Send + 'static, R: Send + Sync + 'static> {
    /// Optional prepared response headers slot.
    response_headers: Option<ResponseHeaders>,
    /// Optional prepared request base + initial snapshot slot.
    request_storage: Option<crate::prepared_request_storage::PreparedRequestStorageReservation>,
    /// Optional request-scoped endpoint byte leases.
    endpoint_bytes: Option<crate::prepared_endpoint::EndpointByteLeases>,
    /// Regional handoff slot for moving `FastDispatchPayload` into `dispatch_fast`.
    fast_dispatch:
        Option<effect::memory::SlotLease<'static, MetadataLock<Option<FastDispatchPayload>>>>,
    /// Regional origin slot for non-end-stream fast-dispatch response bodies.
    fast_origin: Option<crate::prepared_request_control::FastOriginLease<E, R>>,
    /// Connection request retention released once response transmission ends.
    retention: crate::prepared_connection_retention::RequestRetention<E, R>,
    /// Optional slot quota from `request_controls` released before the queue permit.
    quota: Option<effect::memory::AdmissionBundle<'static, 1>>,
    /// Optional queue permit released strictly last once response transmission ends.
    queue_permit: Option<PreparedSemaphorePermit>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> FastRequestAdmission<E, R> {
    fn reserve(
        tracking: &crate::prepared_connection_retention::TrackedExecutor<E, R>,
        boundary: &Boundary<E, R>,
        queue_permit: Option<PreparedSemaphorePermit>,
    ) -> Result<Self, effect::memory::MemoryError> {
        let response_headers = boundary
            .response_headers
            .as_deref()
            .map(crate::PreparedResponseHeadersPool::reserve)
            .transpose()?;
        let request_storage = boundary
            .request_storage
            .as_ref()
            .map(crate::PreparedRequestStorageOwner::reserve_request)
            .transpose()?;
        let endpoint_bytes = boundary
            .request_byte_pools
            .as_deref()
            .map(|pools| pools.reserve(None))
            .transpose()?;
        let (fast_dispatch, fast_origin) = match boundary.request_controls.as_deref() {
            Some(controls) => (
                Some(controls.reserve_fast_dispatch()?),
                Some(controls.reserve_fast_origin()?),
            ),
            None => (None, None),
        };
        let retention = tracking.try_handle()?.reserve_request()?;
        let quota = boundary
            .request_controls
            .as_deref()
            .and_then(crate::prepared_request_control::RequestControlPool::reserve_quota_only)
            .transpose()?;
        Ok(Self {
            response_headers,
            request_storage,
            endpoint_bytes,
            fast_dispatch,
            fast_origin,
            retention,
            quota,
            queue_permit,
        })
    }
}

/// Owned per-request handoff state moved once into `Boundary::dispatch_fast`.
pub struct FastDispatchPayload {
    /// Request cancellation token linked to the host cancellation tree.
    cancellation: Cancellation,
    /// Optional pre-reserved prepared request storage.
    request_storage: Option<crate::prepared_request_storage::PreparedRequestStorageReservation>,
    /// Optional pre-reserved prepared response headers handle.
    response_headers: Option<ResponseHeaders>,
    /// Optional request-scoped endpoint byte leases.
    endpoint_bytes: Option<crate::prepared_endpoint::EndpointByteLeases>,
}

/// Regional fast-dispatch slot that clears any unconsumed payload before returning to its pool.
struct RetiringFastDispatchSlot(
    std::mem::ManuallyDrop<
        effect::memory::SharedSlot<'static, MetadataLock<Option<FastDispatchPayload>>>,
    >,
);
impl RetiringFastDispatchSlot {
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(std::mem::ManuallyDrop::new(self.0.try_clone()?)))
    }
}
impl Drop for RetiringFastDispatchSlot {
    fn drop(&mut self) {
        // SAFETY: `self.0` is taken once during drop.
        let slot = unsafe { std::mem::ManuallyDrop::take(&mut self.0) };
        if let Some(last) = slot.into_last() {
            let payload = last.with(Option::take);
            let mut failures = effect::__private::CleanupUnwinds::new();
            failures.capture(|| drop(payload));
            failures.capture(|| drop(last));
            failures.finish();
        }
    }
}

/// Backing selected for one fast-dispatch request handoff extension.
enum FastDispatchSlotInner {
    Ordinary(Arc<MetadataLock<Option<FastDispatchPayload>>>),
    Prepared(Result<RetiringFastDispatchSlot, MemoryError>),
}

/// Request-local handoff installed on `http::Request` extensions during hookless fast dispatch.
struct FastDispatchSlot(FastDispatchSlotInner);

impl Clone for FastDispatchSlot {
    fn clone(&self) -> Self {
        Self(match &self.0 {
            FastDispatchSlotInner::Ordinary(slot) => {
                FastDispatchSlotInner::Ordinary(Arc::clone(slot))
            }
            FastDispatchSlotInner::Prepared(slot) => FastDispatchSlotInner::Prepared(
                slot.as_ref()
                    .map_err(|error| *error)
                    .and_then(RetiringFastDispatchSlot::try_clone),
            ),
        })
    }
}

impl FastDispatchSlot {
    fn ordinary(payload: FastDispatchPayload) -> Self {
        Self(FastDispatchSlotInner::Ordinary(Arc::new(
            MetadataLock::new(Some(payload)),
        )))
    }
    fn prepared(
        slot: effect::memory::SlotLease<'static, MetadataLock<Option<FastDispatchPayload>>>,
        payload: FastDispatchPayload,
    ) -> Self {
        let old = slot.with(|cell| cell.replace(payload));
        drop(old);
        Self(FastDispatchSlotInner::Prepared(Ok(
            RetiringFastDispatchSlot(std::mem::ManuallyDrop::new(slot.share())),
        )))
    }
    fn take(&self) -> Result<Option<FastDispatchPayload>, MemoryError> {
        match &self.0 {
            FastDispatchSlotInner::Ordinary(slot) => Ok(slot.with(Option::take)),
            FastDispatchSlotInner::Prepared(Ok(slot)) => Ok(slot.0.with(Option::take)),
            FastDispatchSlotInner::Prepared(Err(error)) => Err(*error),
        }
    }
}

/// Zero-sized response marker indicating `Boundary::dispatch_fast` already applied response hooks/limits.
#[derive(Clone, Copy)]
struct FastEndpointHandled;

/// Selected admission bundle for tracked connections (lightweight fast-dispatch or full bridge).
#[allow(clippy::large_enum_variant)] // Keep prepared admission inline with zero extra heap allocation.
enum TrackedAdmission<E: Send + 'static, R: Send + Sync + 'static> {
    /// Full prepared request admission supporting outer hooks, decorators, observers, and prepared graphs.
    Full(PreparedRequestAdmission<E, R>),
    /// Minimal fast-dispatch admission skipping bridge channels, watches, slots, and observer batches.
    Fast(FastRequestAdmission<E, R>),
}

/// Prepared request owner and admission resources handed into native routing.
struct PreparedRequestAdmission<E: Send + 'static, R: Send + Sync + 'static> {
    /// Response headers admitted before installing the request state.
    response_headers: Option<ResponseHeaders>,
    /// Prepared observer batch for the admitted request.
    observers: crate::prepared_observers::ObserverBatch<E, R>,
    /// Reserved request owner and two preadmitted snapshot slots.
    request_storage: Option<(
        crate::prepared_request_storage::PreparedRequestStorageReservation,
        crate::prepared_request_storage::SnapshotVacancy,
        crate::prepared_request_storage::SnapshotVacancy,
    )>,
    /// Prepared endpoint data leases awaiting execution.
    endpoint_bytes: Option<crate::prepared_endpoint::EndpointByteLeases>,
    /// Optional outer body completion backing awaiting publication.
    body: Option<crate::prepared_body_completion::BodyVacancy>,
    /// Optional body completion capacity for error response paths.
    error_bodies: [Option<crate::prepared_body_completion::ReplyBodyVacancy<E>>; 2],
    /// Vacant native routing slot admitted for the request.
    native_slot: crate::prepared_native_slot::NativeSlotVacancy<E, R>,
    /// Prepared response and selection channels retained through handoff.
    channels: crate::prepared_request_control::RequestChannels<E, R>,
    /// Connection-owned request record kept through retirement.
    retention: crate::prepared_connection_retention::RequestRetention<E, R>,
    /// Optional prepared terminal run for this request.
    terminal: Option<crate::prepared_terminal::TerminalRequest<E, R>>,
    /// Pair of preadmitted request cleanup aggregators.
    cleanup: [Option<effect::CleanupFailures<E>>; 2],
    /// Queue claim retained until response production retires.
    queue_permit: Option<PreparedSemaphorePermit>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> PreparedRequestAdmission<E, R> {
    fn reserve(
        tracking: &crate::prepared_connection_retention::TrackedExecutor<E, R>,
        boundary: &Boundary<E, R>,
        permit: Option<PreparedSemaphorePermit>,
    ) -> Result<Self, effect::memory::MemoryError> {
        // Tracked hosting is only constructed by PreparedServer, which supplies
        // both startup-owned authorities. Reject missing configuration before
        // reserving any request record.
        let terminal = boundary
            .terminal
            .as_ref()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let cleanup = boundary
            .cleanup
            .as_ref()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let native_slots = boundary
            .native_slots
            .as_deref()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let request_controls = boundary
            .request_controls
            .as_deref()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let observer_batches = boundary
            .observer_batches
            .as_deref()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        // Clear old values before request metadata admission: a prior value can
        // itself retain request owners and must retire before those slots are tried.
        let response_headers = boundary
            .response_headers
            .as_deref()
            .map(crate::PreparedResponseHeadersPool::reserve)
            .transpose()?;
        let request_storage = match &boundary.request_storage {
            Some(pool) => Some((
                pool.reserve_request()?,
                pool.reserve_snapshot()?,
                pool.reserve_snapshot()?,
            )),
            None => None,
        };
        let endpoint_bytes = boundary
            .request_byte_pools
            .as_deref()
            .map(|pools| pools.reserve(None))
            .transpose()?;
        let native_slot = native_slots.reserve()?;
        let channels = request_controls.reserve()?;
        let observers = observer_batches.reserve()?;
        let body_pool = boundary.body_pool.as_deref();
        if channels.control.watches_configured() && body_pool.is_none() {
            return Err(effect::memory::MemoryError::UnsupportedRunContract);
        }
        // The initial failure renderer and the one possible failing response-hook
        // renderer can coexist, so both actual call sites reserve before work.
        let (body, error_bodies) = match body_pool {
            Some(pool) => (
                Some(pool.reserve()?),
                [
                    Some(pool.reserve_reply(cleanup)?),
                    Some(pool.reserve_reply(cleanup)?),
                ],
            ),
            None => (None, [None, None]),
        };
        if channels.control.has_first_inner_reservation() {
            let (Some(pool), Some(body)) = (body_pool, body.as_ref()) else {
                return Err(effect::memory::MemoryError::UnsupportedRunContract);
            };
            let outer_wait = BodySignalWait::Prepared(body.admit_wait()?);
            let vacancies = [
                Some(pool.reserve_reply(cleanup)?),
                Some(pool.reserve_reply(cleanup)?),
            ];
            channels
                .control
                .install_first_inner_resources(outer_wait, vacancies)?;
        }
        let retention = tracking.try_handle()?.reserve_request()?;
        let terminal = Some(terminal.reserve_request()?);
        let cleanup = [
            Some(cleanup.reserve_failures()?),
            Some(cleanup.reserve_failures()?),
        ];
        request_controls.admit_quota(&channels.control)?;
        Ok(Self {
            response_headers,
            native_slot,
            channels,
            observers,
            request_storage,
            endpoint_bytes,
            body,
            error_bodies,
            retention,
            terminal,
            cleanup,
            queue_permit: permit,
        })
    }
}
/// Mutable response handoff state shared by routing, delivery and terminal cleanup.
/// Optional resources are moved out once by their owning phase.
pub struct NativeOutputState<E: Send + 'static, R: Send + Sync + 'static> {
    /// Prepared observer batch transferred to terminal processing.
    observers: Option<crate::prepared_observers::ObserverBatch<E, R>>,
    /// Reserved outer-body resources awaiting response publication.
    outer_vacancy: Option<crate::prepared_body_completion::BodyVacancy>,
    /// Prepared completion capacity available for error bodies.
    error_bodies: [Option<crate::prepared_body_completion::ReplyBodyVacancy<E>>; 2],
    /// Retained waiter for outer body completion.
    outer_wait: Option<BodySignalWait>,
    /// Owned native slot vacancy transferable to routing work.
    native_slot: Option<crate::prepared_native_slot::NativeSlotVacancy<E, R>>,
    /// One-shot response publisher taken by delivery.
    pub(crate) sender: Option<NativeResponseSender<E, R>>,
    /// Connection-owned request record awaiting transfer or retirement.
    pub(crate) retention: Option<crate::prepared_connection_retention::RequestRetention<E, R>>,
    /// Prepared terminal work not yet installed.
    pub(crate) terminal: Option<crate::prepared_terminal::TerminalRequest<E, R>>,
    /// Prepared terminal work already bound to the request.
    installed_terminal: Option<crate::prepared_terminal::InstalledTerminalRequest<E, R>>,
    /// Origin owner retained through native response delivery.
    origin: Option<PreparedOrigin<E, R>>,
    /// Prepared endpoint admission awaiting execution.
    admission: Option<crate::prepared_endpoint::PreparedOwnedEndpointAdmission<E, R>>,
    /// Retained endpoint run transferred during terminal processing.
    execution: Option<PreparedOrigin<E, R>>,
    /// Capacity error recorded when route admission refuses the request.
    route_capacity: Option<effect::memory::MemoryError>,
    /// One-shot cleanup aggregators moved into their owning phases.
    cleanup: [Option<effect::CleanupFailures<E>>; 2],
}
impl<E: Send + 'static, R: Send + Sync + 'static> NativeOutputState<E, R> {
    /// Create response state with no published sender, reservations or terminal ownership.
    pub(crate) const fn empty() -> Self {
        Self {
            observers: None,
            outer_vacancy: None,
            error_bodies: [None, None],
            outer_wait: None,
            native_slot: None,
            sender: None,
            retention: None,
            terminal: None,
            installed_terminal: None,
            origin: None,
            admission: None,
            execution: None,
            route_capacity: None,
            cleanup: [None, None],
        }
    }
}
/// One-shot response publisher using either native or startup-prepared channel storage.
pub enum NativeResponseSender<E: Send + 'static, R: Send + Sync + 'static> {
    /// Ordinary native channel or shared response-state storage.
    Ordinary(
        /// Owned native sender for publishing the final response.
        oneshot::Sender<NativeResponse<E, R>>,
    ),
    /// Startup-prepared request channel or response-state storage.
    Prepared(
        /// Owned sender from the prepared response channel.
        effect::PreparedSender<NativeResponse<E, R>>,
    ),
}
impl<E: Send + 'static, R: Send + Sync + 'static> NativeResponseSender<E, R> {
    #[allow(clippy::result_large_err)] // Refusal returns the original response and its origin.
    fn send(self, value: NativeResponse<E, R>) -> Result<(), NativeResponse<E, R>> {
        match self {
            Self::Ordinary(sender) => sender.send(value),
            Self::Prepared(sender) => sender.send(value),
        }
    }
}
enum NativeResponseReceiver<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(oneshot::Receiver<NativeResponse<E, R>>),
    Prepared {
        receiver: effect::PreparedReceiver<NativeResponse<E, R>>,
        _owner: crate::prepared_request_control::RequestControlRef<E, R>,
    },
}
impl<E: Send + 'static, R: Send + Sync + 'static> std::future::Future
    for NativeResponseReceiver<E, R>
{
    type Output = Result<NativeResponse<E, R>, ()>;
    fn poll(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        match self.get_mut() {
            Self::Ordinary(receiver) => std::pin::Pin::new(receiver)
                .poll(cx)
                .map(|result| result.map_err(|_| ())),
            Self::Prepared { receiver, .. } => std::pin::Pin::new(receiver)
                .poll(cx)
                .map(|result| result.map_err(|_| ())),
        }
    }
}
enum BodySignalState<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(Arc<Mutex<Option<BodySignal>>>),
    PreparedOuter(crate::prepared_request_control::OuterBodyState<E, R>),
    PreparedInner(crate::prepared_request_control::InnerBodyState<E, R>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> BodySignalState<E, R> {
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(value) => Ok(Self::Ordinary(value.clone())),
            Self::PreparedOuter(value) => Ok(Self::PreparedOuter(value.try_clone()?)),
            Self::PreparedInner(value) => Ok(Self::PreparedInner(value.try_clone()?)),
        }
    }
    fn is_none(&self) -> bool {
        match self {
            Self::Ordinary(value) => value
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .is_none(),
            Self::PreparedOuter(value) => value.is_none(),
            Self::PreparedInner(value) => value.is_none(),
        }
    }
    fn outcome(&self) -> BodyOutcome {
        match self {
            Self::Ordinary(value) => value
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .as_ref()
                .map_or(BodyOutcome::Open, BodySignal::outcome),
            Self::PreparedOuter(value) => value.outcome(),
            Self::PreparedInner(value) => value.outcome(),
        }
    }
    fn replace(&self, signal: BodySignal) {
        match self {
            Self::Ordinary(value) => {
                let previous = value
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .replace(signal);
                drop(previous);
            }
            Self::PreparedOuter(value) => value.replace(signal),
            Self::PreparedInner(value) => value.replace(signal),
        }
    }
}
enum NativeRoutingOwner<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(Arc<Mutex<Option<crate::RoutingRequest>>>),
    Prepared(crate::prepared_request_control::RequestControlRef<E, R>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> NativeRoutingOwner<E, R> {
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(owner) => Ok(Self::Ordinary(owner.clone())),
            Self::Prepared(owner) => Ok(Self::Prepared(owner.try_clone()?)),
        }
    }
    fn take(&self) -> Option<crate::RoutingRequest> {
        match self {
            Self::Ordinary(owner) => owner
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take(),
            Self::Prepared(owner) => owner.take_routing(),
        }
    }
}
/// Shared response handoff owner selected for ordinary or prepared request execution.
pub enum NativeOutput<E: Send + 'static, R: Send + Sync + 'static> {
    /// Ordinary native channel or shared response-state storage.
    Ordinary(
        /// Shared ordinary response state protected by the native mutex.
        Arc<Mutex<NativeOutputState<E, R>>>,
    ),
    /// Startup-prepared request channel or response-state storage.
    Prepared(
        /// Counted owner of the prepared request control record.
        crate::prepared_request_control::RequestControlRef<E, R>,
    ),
}

enum NativeEndpointBody<E: Send + 'static, R: Send + Sync + 'static> {
    Registered(Arc<crate::endpoint::EndpointBody<E, R>>),
    Prepared(NativeOutput<E, R>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> NativeEndpointBody<E, R> {
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        match self {
            Self::Registered(body) => Ok(Self::Registered(body.clone())),
            Self::Prepared(output) => Ok(Self::Prepared(output.try_clone()?)),
        }
    }
    fn program(
        &self,
        scope: Scope<E>,
        storage: Option<&effect::EffectConstruction<R, E>>,
        on_memory: &Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    ) -> Effect<Reply<E, R>, E, R> {
        match self {
            Self::Registered(body) => body(scope),
            Self::Prepared(output) => {
                let output = match output.try_clone() {
                    Ok(output) => output,
                    Err(error) => {
                        return crate::endpoint::from_result_in(
                            storage,
                            Err(on_memory(ServerError::Memory(error))),
                        );
                    }
                };
                crate::endpoint::native_once_in(storage, move |environment, _| async move {
                    let parts = {
                        let mut state = output
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        (
                            state.admission.take(),
                            state.retention.take(),
                            state.terminal.take(),
                        )
                    };
                    let (Some(admission), Some(retention), Some(terminal)) = parts else {
                        return Exit::Die(Defect::new("prepared request admission is missing"));
                    };
                    let (result, [connection, body, terminal_origin]) =
                        admission.publish_shared(environment).await;
                    let terminal = terminal.install(terminal_origin);
                    // Install the execution, body and terminal owners before
                    // retiring the duplicate connection root.
                    let (exit, execution) = unsafe { result.into_parts_unchecked() };
                    {
                        let mut state = output
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        state.origin = Some(body);
                        state.execution = Some(execution);
                        state.installed_terminal = Some(terminal);
                    }
                    retention.handoff_duplicate(connection);
                    exit
                })
            }
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> NativeOutput<E, R> {
    fn lock(&self) -> std::sync::LockResult<std::sync::MutexGuard<'_, NativeOutputState<E, R>>> {
        match self {
            Self::Ordinary(output) => output.lock(),
            Self::Prepared(control) => control.lock(),
        }
    }
    pub(crate) fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(output) => Ok(Self::Ordinary(output.clone())),
            Self::Prepared(control) => {
                let control = control.try_clone()?;
                control.add_producer();
                Ok(Self::Prepared(control))
            }
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for NativeOutput<E, R> {
    fn drop(&mut self) {
        if let Self::Prepared(control) = self {
            control.retire_producer();
        }
    }
}
enum InnerResponseSender<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(oneshot::Sender<http::Response<Body>>),
    Prepared(
        effect::PreparedSender<http::Response<Body>>,
        crate::prepared_request_control::InnerProducer<E, R>,
    ),
}
impl<E: Send + 'static, R: Send + Sync + 'static> InnerResponseSender<E, R> {
    #[allow(clippy::result_large_err)] // The original response is returned on refusal.
    fn send(self, response: http::Response<Body>) -> Result<(), http::Response<Body>> {
        match self {
            Self::Ordinary(sender) => sender.send(response),
            Self::Prepared(sender, owner) => {
                let result = sender.send(response);
                drop(owner);
                result
            }
        }
    }
}
enum InnerOutput<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(Arc<Mutex<Option<oneshot::Sender<http::Response<Body>>>>>),
    Prepared(crate::prepared_request_control::InnerProducer<E, R>),
}
/// Retained request, scope and body observation used to deliver one inner reply.
/// The output channel coordinates native response publication with scoped cleanup.
pub struct ReplyDelivery<E: Send + 'static, R: Send + Sync + 'static> {
    /// Request metadata retained across inner reply delivery.
    request: Request,
    /// Request scope governing the scoped reply work.
    scope: Scope<E>,
    /// Selected application and response policy.
    policy: ServerPolicy<E, R>,
    /// Native handoff used to publish the inner response.
    output: InnerOutput<E, R>,
    /// Body completion state shared with terminal observation.
    state: BodySignalState<E, R>,
    /// Optional prepared effect construction storage for framing delivery steps.
    storage: Option<effect::EffectConstruction<R, E>>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> ReplyDelivery<E, R> {
    pub(crate) fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            request: self.request.try_clone()?,
            scope: self.scope.try_clone()?,
            policy: self.policy.clone(),
            output: self.output.try_clone()?,
            state: self.state.try_clone()?,
            storage: self
                .storage
                .as_ref()
                .map(effect::EffectConstruction::try_clone)
                .transpose()?,
        })
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> ReplyDelivery<E, R> {
    pub(crate) fn invoke(self, reply: Reply<E, R>) -> Effect<(), E, R> {
        deliver(
            reply,
            self.request,
            self.scope,
            self.policy,
            self.output,
            self.state,
            self.storage.as_ref(),
        )
    }
}
fn reply_continuation<E: Send + 'static, R: Send + Sync + 'static>(
    delivery: ReplyDelivery<E, R>,
) -> Result<crate::endpoint::ReplyContinuation<E, R>, effect::memory::MemoryError> {
    match &delivery.output {
        InnerOutput::Prepared(producer) => {
            let producer = producer.try_clone()?;
            producer
                .try_continuation(delivery)
                .map(crate::endpoint::ReplyContinuation::Prepared)
        }
        InnerOutput::Ordinary(_) => Ok(crate::endpoint::ReplyContinuation::Ordinary(Arc::new(
            move |reply| match delivery.try_clone() {
                Ok(delivery) => delivery.invoke(reply),
                Err(error) => {
                    effect_from_result! { once; result: Err((delivery.policy.native_error)(ServerError::Memory(error))), }
                }
            },
        ))),
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> InnerOutput<E, R> {
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(output) => Ok(Self::Ordinary(output.clone())),
            Self::Prepared(output) => Ok(Self::Prepared(output.try_clone()?)),
        }
    }
    fn install_body_vacancies(
        &self,
        vacancies: [Option<crate::prepared_body_completion::ReplyBodyVacancy<E>>; 2],
    ) {
        if let Self::Prepared(output) = self {
            output.install_body_vacancies(vacancies);
        }
    }
    fn take_body_vacancy(&self) -> Option<crate::prepared_body_completion::ReplyBodyVacancy<E>> {
        match self {
            Self::Ordinary(_) => None,
            Self::Prepared(output) => output.take_body_vacancy(),
        }
    }
    fn install_outer_wait(&self, wait: BodySignalWait) {
        if let Self::Prepared(output) = self {
            output.install_outer_wait(wait);
        }
    }
    fn take_outer_wait(&self) -> Option<BodySignalWait> {
        match self {
            Self::Ordinary(_) => None,
            Self::Prepared(output) => output.take_outer_wait(),
        }
    }
    fn take(&self) -> Result<Option<InnerResponseSender<E, R>>, MemoryError> {
        match self {
            Self::Ordinary(output) => Ok(output
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take()
                .map(InnerResponseSender::Ordinary)),
            Self::Prepared(output) => output.take().map(|taken| {
                taken.map(|(sender, owner)| InnerResponseSender::Prepared(sender, owner))
            }),
        }
    }
    fn is_none(&self) -> bool {
        match self {
            Self::Ordinary(output) => output
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .is_none(),
            Self::Prepared(output) => output.is_none(),
        }
    }
}
/// Prepared request owner and handoff resources for native routing.
struct NativeDispatchPreparation<E: Send + 'static, R: Send + Sync + 'static> {
    /// Queue claim held until ownership transfers or routing retires.
    _queue_permit: Option<PreparedSemaphorePermit>,
    /// Native request owner supplied to route matching.
    routing: crate::RoutingRequest,
    /// Retained request alias keeping the native handoff alive.
    _request: Request,
    /// Guard that signals cancellation if native observation is abandoned.
    disconnected: RequestDisconnect,
    /// Response state shared with the prepared request driver.
    output: NativeOutput<E, R>,
    /// Native response receiver retained by the dispatch caller.
    receive: NativeResponseReceiver<E, R>,
}

type DispatchOutput<E, R> = (InnerOutput<E, R>, InnerResponseReceiver<E, R>, bool);
type DispatchPublications<E, R> = (ClassificationPublication<E, R>, SelectionPublication<E, R>);

/// Admitted request, disconnect guard, and overload policy for one fast-dispatch call.
struct FastBuiltRequest {
    /// Request snapshot constructed for direct endpoint execution.
    request: Request,
    /// Armed cancellation guard disarmed once an immediate or deferred response commits.
    disconnected: RequestDisconnect,
    /// Static overload response configured for capacity refusals.
    on_capacity: Option<StaticOverloadReply>,
}

/// Precheck outcome before invoking the direct fast-dispatch endpoint `Effect`.
struct FastPrecheckOutcome<E, R> {
    /// Per-request bound environment when pre-environment hooks and binding succeeded.
    selected_env: Option<Arc<R>>,
    /// First hook, binding, or `accepts` failure to render instead of the endpoint body.
    failure: Option<Exit<(), E>>,
}

/// Request and error-recovery state carried into immediate fast-response finalization.
struct FastExecutionContext<E: Send + 'static, R: Send + Sync + 'static> {
    /// Request snapshot shared with response hooks and deferred fallback.
    request: Request,
    /// Armed cancellation guard disarmed when the final response commits.
    disconnected: RequestDisconnect,
    /// Static overload response configured for capacity refusals.
    on_capacity: Option<StaticOverloadReply>,
    /// Per-request bound environment if environment resolution succeeded.
    selected_env: Option<Arc<R>>,
    /// Optional endpoint-scoped error renderer overriding `ServerPolicy::on_error`.
    endpoint_on_error: Option<Arc<ErrorRenderer<E, R>>>,
}

/// Native endpoint handoff with optional prepared route and selection resources.
struct InnerDispatch<E: Send + 'static, R: Send + Sync + 'static> {
    /// Optional retained routing slot used by a matched endpoint.
    slot: Option<NativeSlotOwner<E, R>>,
    /// Inner response sender or prepared producer.
    output: InnerOutput<E, R>,
    /// Inner native response receiver.
    receive: InnerResponseReceiver<E, R>,
    /// Optional reserved classification and selection publications.
    publications: Option<DispatchPublications<E, R>>,
    /// Request snapshot transferred through endpoint routing.
    request: Request,
    /// Cancellation guard for abandoned native observation.
    disconnected: RequestDisconnect,
}

enum InnerResponseReceiver<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(oneshot::Receiver<http::Response<Body>>),
    Prepared(crate::prepared_request_control::InnerReceiver<E, R>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> std::future::Future
    for InnerResponseReceiver<E, R>
{
    type Output = Result<http::Response<Body>, ()>;
    fn poll(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        match self.get_mut() {
            Self::Ordinary(receiver) => std::pin::Pin::new(receiver)
                .poll(cx)
                .map(|result| result.map_err(|_| ())),
            Self::Prepared(receiver) => std::pin::Pin::new(receiver)
                .poll(cx)
                .map(|result| result.map_err(|_| ())),
        }
    }
}
enum NativeContextSender<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(oneshot::Sender<NativeContext>),
    Prepared(
        effect::PreparedSender<NativeContext>,
        crate::prepared_request_control::RequestControlRef<E, R>,
    ),
}
impl<E: Send + 'static, R: Send + Sync + 'static> NativeContextSender<E, R> {
    fn send(self, value: NativeContext) {
        match self {
            Self::Ordinary(sender) => drop(sender.send(value)),
            Self::Prepared(sender, owner) => {
                let sent = sender.send(value);
                drop(owner);
                drop(sent);
            }
        }
    }
}
enum NativeContextReceiver<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(oneshot::Receiver<NativeContext>),
    Prepared {
        receiver: effect::PreparedReceiver<NativeContext>,
        _owner: crate::prepared_request_control::RequestControlRef<E, R>,
    },
}
impl<E: Send + 'static, R: Send + Sync + 'static> std::future::Future
    for NativeContextReceiver<E, R>
{
    type Output = Result<NativeContext, ()>;
    fn poll(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        match self.get_mut() {
            Self::Ordinary(receiver) => std::pin::Pin::new(receiver)
                .poll(cx)
                .map(|result| result.map_err(|_| ())),
            Self::Prepared { receiver, .. } => std::pin::Pin::new(receiver)
                .poll(cx)
                .map(|result| result.map_err(|_| ())),
        }
    }
}
enum NativeContextGate<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(Arc<Mutex<Option<oneshot::Receiver<NativeContext>>>>),
    Prepared(
        crate::prepared_request_control::RequestControlRef<E, R>,
        bool,
    ),
}
impl<E: Send + 'static, R: Send + Sync + 'static> NativeContextGate<E, R> {
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(gate) => Ok(Self::Ordinary(gate.clone())),
            Self::Prepared(owner, selection) => Ok(Self::Prepared(owner.try_clone()?, *selection)),
        }
    }
    fn take(&self) -> Result<Option<NativeContextReceiver<E, R>>, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(gate) => Ok(gate
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take()
                .map(NativeContextReceiver::Ordinary)),
            Self::Prepared(owner, selection) => match owner.take_gate(*selection) {
                Some(receiver) => Ok(Some(NativeContextReceiver::Prepared {
                    receiver,
                    _owner: owner.try_clone()?,
                })),
                None => Ok(None),
            },
        }
    }
}
enum NativeRequestShadow<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(Arc<Mutex<Request>>),
    Prepared(crate::prepared_request_control::RequestShadow<E, R>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> NativeRequestShadow<E, R> {
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(value) => Ok(Self::Ordinary(value.clone())),
            Self::Prepared(value) => Ok(Self::Prepared(value.try_clone()?)),
        }
    }
    fn with<T>(&self, access: impl FnOnce(&Request) -> T) -> Option<T> {
        match self {
            Self::Ordinary(value) => Some(access(
                &value
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner),
            )),
            Self::Prepared(value) => value.with(access),
        }
    }
    fn replace(&self, request: Request) -> Result<(), Request> {
        match self {
            Self::Ordinary(value) => {
                let previous = std::mem::replace(
                    &mut *value
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner),
                    request,
                );
                drop(previous);
                Ok(())
            }
            Self::Prepared(value) => value.replace(request),
        }
    }
}
/// Request-local bridge between native routing and the one retained outer request scope.
pub struct NativeSlot<E: Send + 'static, R: Send + Sync + 'static> {
    /// Outer owner retains routing and endpoint fibers through body completion.
    scope: Scope<E>,
    /// Existing interpreter context admits native routing without creating a runtime.
    context: NativeContext,
    /// Route selection publishes R before any endpoint/body program executes.
    selection: SelectionSender<E, R>,
    /// Classification is published before authentication or request-environment resolution.
    classified: ClassificationSender<E, R>,
    /// Root-R outer decoration supplies context before the first authentication effect.
    selection_start: NativeContextGate<E, R>,
    /// Complete outer decoration supplies the endpoint's final trace/context.
    start: NativeContextGate<E, R>,
    /// Final request metadata shared with native response decoration.
    request: NativeRequestShadow<E, R>,
    /// One endpoint driver is joined explicitly before outer terminal observation.
    inner: NativeInnerDriver<E, R>,
    /// Outer response state kept live through routing and inner endpoint handoff.
    output: NativeOutput<E, R>,
}
enum NativeInnerDriver<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(Arc<Mutex<Option<effect::Fiber<(), E>>>>),
    Prepared(crate::prepared_request_control::RequestControlRef<E, R>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> NativeInnerDriver<E, R> {
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(cell) => Ok(Self::Ordinary(Arc::clone(cell))),
            Self::Prepared(control) => Ok(Self::Prepared(control.try_clone()?)),
        }
    }
    fn replace(&self, fiber: effect::Fiber<(), E>) {
        let old = match self {
            Self::Ordinary(cell) => cell
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .replace(fiber),
            Self::Prepared(control) => control.replace_inner_driver(fiber),
        };
        drop(old);
    }
    fn take(&self) -> Option<effect::Fiber<(), E>> {
        match self {
            Self::Ordinary(cell) => cell
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take(),
            Self::Prepared(control) => control.take_inner_driver(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> NativeSlot<E, R> {
    /// Clone only descriptions/shared ownership, never application failures or bodies.
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            scope: self.scope.try_clone()?,
            context: self.context.try_clone()?,
            selection: self.selection.try_clone()?,
            classified: self.classified.try_clone()?,
            selection_start: self.selection_start.try_clone()?,
            start: self.start.try_clone()?,
            request: self.request.try_clone()?,
            inner: self.inner.try_clone()?,
            output: self.output.try_clone()?,
        })
    }
}
#[expect(
    clippy::large_enum_variant,
    reason = "keep the ordinary slot inline without another per-request allocation"
)]
enum NativeSlotOwner<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(NativeSlot<E, R>),
    Prepared(crate::prepared_native_slot::NativeSlotRef<E, R>),
}
struct NativeSlotExtension<E: Send + 'static, R: Send + Sync + 'static>(
    Result<NativeSlotOwner<E, R>, effect::memory::MemoryError>,
);
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for NativeSlotExtension<E, R> {
    fn clone(&self) -> Self {
        Self(
            self.0
                .as_ref()
                .map_err(|error| *error)
                .and_then(NativeSlotOwner::try_clone),
        )
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> NativeSlotOwner<E, R> {
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(slot) => Ok(Self::Ordinary(slot.try_clone()?)),
            Self::Prepared(slot) => Ok(Self::Prepared(slot.try_clone()?)),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> std::ops::Deref for NativeSlotOwner<E, R> {
    type Target = NativeSlot<E, R>;
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(slot) => slot,
            Self::Prepared(slot) => slot,
        }
    }
}
/// Paired outer response output handle and receiver produced during native dispatch preparation.
type NativeDispatchPair<E, R> = (NativeOutput<E, R>, NativeResponseReceiver<E, R>);

/// Deferred-clone owner guard passed to `Scope::fork_unit_with_task_guard` for prepared controls.
struct ForkControlGuard<E: Send + 'static, R: Send + Sync + 'static>(
    Result<crate::prepared_request_control::RequestControlRef<E, R>, MemoryError>,
);
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for ForkControlGuard<E, R> {
    fn clone(&self) -> Self {
        Self(
            self.0
                .as_ref()
                .map_err(|error| *error)
                .and_then(crate::prepared_request_control::RequestControlRef::try_clone),
        )
    }
}

/// Deferred-clone queue guard passed to `Scope::fork_unit_with_task_guard` for prepared requests.
struct ForkQueueGuard<E: Send + 'static, R: Send + Sync + 'static>(
    Result<Option<NativeOutput<E, R>>, MemoryError>,
);
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for ForkQueueGuard<E, R> {
    fn clone(&self) -> Self {
        Self(match &self.0 {
            Ok(Some(output)) => output.try_clone().map(Some),
            Ok(None) => Ok(None),
            Err(error) => Err(*error),
        })
    }
}

fn native_dispatch_output<E: Send + 'static, R: Send + Sync + 'static>(
    channels: Option<(
        crate::prepared_request_control::RequestChannels<E, R>,
        Option<PreparedSemaphorePermit>,
    )>,
    mut state: NativeOutputState<E, R>,
) -> Result<NativeDispatchPair<E, R>, MemoryError> {
    if let Some((channels, queue_permit)) = channels {
        let control = channels.control;
        if let Some(permit) = queue_permit {
            control.install_queue_permit(permit);
        }
        let receive = NativeResponseReceiver::Prepared {
            receiver: channels.response_receiver,
            _owner: control.try_clone()?,
        };
        state.sender = Some(NativeResponseSender::Prepared(channels.response_sender));
        *control
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = state;
        control.add_producer();
        Ok((NativeOutput::Prepared(control), receive))
    } else {
        let (send, receive) = oneshot::channel();
        state.sender = Some(NativeResponseSender::Ordinary(send));
        Ok((
            NativeOutput::Ordinary(Arc::new(Mutex::new(state))),
            NativeResponseReceiver::Ordinary(receive),
        ))
    }
}

impl<E, R> Boundary<E, R>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    fn child_request_cancellation(&self) -> Result<Cancellation, effect::memory::MemoryError> {
        self.request_cancellations.as_ref().map_or_else(
            || {
                self.context
                    .cancellation()
                    .and_then(Cancellation::try_child)
            },
            effect::PreparedCancellationTree::child,
        )
    }

    const fn is_prepared(&self) -> bool {
        self.terminal.is_some() || self.request_controls.is_some()
    }

    fn native_routing_request(
        &self,
        native: http::Request<Body>,
        cancellation: Cancellation,
        request_storage: Option<(
            crate::prepared_request_storage::PreparedRequestStorageReservation,
            crate::prepared_request_storage::SnapshotVacancy,
            crate::prepared_request_storage::SnapshotVacancy,
        )>,
    ) -> ControlFlow<NativeResponse<E, R>, (crate::RoutingRequest, Request)> {
        Continue(match (request_storage, &self.request_storage) {
            (Some((reservation, snapshot, initial)), Some(_)) => {
                let Ok(routing) = crate::RoutingRequest::from_reserved_native(
                    native,
                    cancellation,
                    reservation,
                    initial,
                ) else {
                    return Break((terminal_response(StatusCode::SERVICE_UNAVAILABLE), None));
                };
                let Ok(request) = routing.request_with_vacancy(snapshot) else {
                    return Break((terminal_response(StatusCode::SERVICE_UNAVAILABLE), None));
                };
                (routing, request)
            }
            (None, None) if self.is_prepared() => {
                return Break((
                    admission_refusal(MemoryError::MissingRuntimeStorage, self.overload_reply),
                    None,
                ));
            }
            (None, None) => {
                let routing = match crate::RoutingRequest::from_native(native, cancellation) {
                    Ok(routing) => routing,
                    Err(error) => {
                        return Break((admission_refusal(error, self.overload_reply), None));
                    }
                };
                let request = match routing.request() {
                    Ok(request) => request,
                    Err(error) => {
                        return Break((admission_refusal(error, self.overload_reply), None));
                    }
                };
                (routing, request)
            }
            _ => return Break((terminal_response(StatusCode::SERVICE_UNAVAILABLE), None)),
        })
    }

    fn attach_native_request(
        &self,
        request: &Request,
        endpoint_bytes: Option<crate::prepared_endpoint::EndpointByteLeases>,
        response_headers: Option<ResponseHeaders>,
    ) -> ControlFlow<NativeResponse<E, R>, RequestDisconnect> {
        if let Some(leases) = endpoint_bytes
            && let Err(error) = request.install_shared_endpoint_bytes(leases)
        {
            return Break((admission_refusal(error, self.overload_reply), None));
        }
        let response_headers = match response_headers {
            Some(headers) => headers,
            None if self.is_prepared() => {
                return Break((
                    admission_refusal(MemoryError::MissingRuntimeStorage, self.overload_reply),
                    None,
                ));
            }
            None => ResponseHeaders::default(),
        };
        request.insert_extension(response_headers);
        Continue(RequestDisconnect {
            request: match request.try_clone() {
                Ok(request) => request,
                Err(error) => return Break((admission_refusal(error, self.overload_reply), None)),
            },
            armed: true,
        })
    }

    fn prepare_native_dispatch(
        &self,
        native: http::Request<Body>,
        admission: Option<PreparedRequestAdmission<E, R>>,
    ) -> ControlFlow<NativeResponse<E, R>, NativeDispatchPreparation<E, R>> {
        let (
            queue_permit,
            retention,
            terminal,
            cleanup,
            native_slot,
            channels,
            body,
            error_bodies,
            observers,
            request_storage,
            endpoint_bytes,
            response_headers,
        ) = match admission {
            Some(admission) => (
                admission.queue_permit,
                Some(admission.retention),
                admission.terminal,
                admission.cleanup,
                Some(admission.native_slot),
                Some(admission.channels),
                admission.body,
                admission.error_bodies,
                Some(admission.observers),
                admission.request_storage,
                admission.endpoint_bytes,
                admission.response_headers,
            ),
            None => (
                None,
                None,
                None,
                [None, None],
                None,
                None,
                None,
                [None, None],
                None,
                None,
                None,
                None,
            ),
        };
        let cancellation = match self.child_request_cancellation() {
            Ok(child) => child,
            Err(error) => return Break((admission_refusal(error, self.overload_reply), None)),
        };
        let (routing, request) =
            match self.native_routing_request(native, cancellation, request_storage) {
                Continue(prepared) => prepared,
                Break(response) => return Break(response),
            };
        let disconnected =
            match self.attach_native_request(&request, endpoint_bytes, response_headers) {
                Continue(disconnected) => disconnected,
                Break(response) => return Break(response),
            };
        let state = NativeOutputState {
            observers,
            outer_vacancy: body,
            error_bodies,
            outer_wait: None,
            native_slot,
            sender: None,
            retention,
            terminal,
            installed_terminal: None,
            origin: None,
            admission: None,
            execution: None,
            route_capacity: None,
            cleanup,
        };
        let ((output, receive), queue_permit) = match channels {
            Some(channels) => match native_dispatch_output(Some((channels, queue_permit)), state) {
                Ok(dispatched) => (dispatched, None),
                Err(error) => return Break((admission_refusal(error, self.overload_reply), None)),
            },
            // Keep an unused ordinary permit alive in the dispatch caller.
            None => match native_dispatch_output(None, state) {
                Ok(dispatched) => (dispatched, queue_permit),
                Err(error) => return Break((admission_refusal(error, self.overload_reply), None)),
            },
        };
        Continue(NativeDispatchPreparation {
            _queue_permit: queue_permit,
            routing,
            _request: request,
            disconnected,
            output,
            receive,
        })
    }

    async fn receive_native_response(
        &self,
        receive: NativeResponseReceiver<E, R>,
        disconnected: &mut RequestDisconnect,
    ) -> NativeResponse<E, R> {
        match receive.await {
            Ok(response) => {
                #[cfg(feature = "websocket")]
                let mut response = response;
                #[cfg(feature = "websocket")]
                if let Some(pending) = response
                    .0
                    .extensions_mut()
                    .remove::<PendingUpgradeExtension>()
                {
                    match pending
                        .0
                        .and_then(crate::websocket::PendingUpgrade::activate)
                    {
                        Ok(()) => {}
                        Err(error) => {
                            return (admission_refusal(error, self.overload_reply), None);
                        }
                    }
                }
                disconnected.armed = false;
                response
            }
            Err(()) => (terminal_response(StatusCode::INTERNAL_SERVER_ERROR), None),
        }
    }

    fn can_fast_dispatch(&self) -> bool {
        self.routing_hooks.is_empty()
            && self.selection_decorators.is_empty()
            && self.decorators.is_empty()
            && self.policy.observers.is_empty()
            && self.middleware.is_empty()
            && self.body_pool.is_none()
            && self.fast_direct_routes
            && (self.response_hooks.is_empty() || self.has_effect_fallback)
    }

    fn apply_fast_response_limits(
        &self,
        response: &mut http::Response<Body>,
        known_finite_len: Option<usize>,
    ) -> Result<(), crate::OutputLimit> {
        let Some(limits) = self.response_limits else {
            return Ok(());
        };
        crate::body::check_output_headers(
            response.headers(),
            limits.head_fields,
            limits.head_bytes,
            crate::OutputLimit::HeadFields,
            crate::OutputLimit::HeadBytes,
        )?;
        if let Some(len) = known_finite_len {
            if len > limits.data_frame_bytes {
                return Err(crate::OutputLimit::DataFrameBytes);
            }
            return Ok(());
        }
        if limits.data_frame_bytes < usize::MAX || !response.body().is_end_stream() {
            let body = std::mem::replace(response.body_mut(), Body::empty());
            *response.body_mut() = Body::new(crate::body::LimitedBody {
                body,
                limits,
                failed: false,
            });
        }
        Ok(())
    }

    /// Hookless fast-dispatch path: routes inline on the connection task with zero bridge fibers,
    /// zero watch channels, and zero oneshot gates while preserving cancellation, drain, hooks, and limits.
    async fn dispatch_native_fast(
        self: Arc<Self>,
        mut native: http::Request<Body>,
        router: axum::Router,
        admission: Option<FastRequestAdmission<E, R>>,
    ) -> NativeResponse<E, R> {
        let cancellation = match self.child_request_cancellation() {
            Ok(child) => child,
            Err(error) => return (admission_refusal(error, self.overload_reply), None),
        };
        let (request_storage, response_headers, endpoint_bytes, fast_dispatch, origin_parts) =
            match admission {
                Some(admission) => (
                    admission.request_storage,
                    admission.response_headers,
                    admission.endpoint_bytes,
                    admission.fast_dispatch,
                    Some((
                        admission.retention,
                        admission.quota,
                        admission.queue_permit,
                        admission.fast_origin,
                    )),
                ),
                None => (None, None, None, None, None),
            };
        let payload = FastDispatchPayload {
            cancellation,
            request_storage,
            response_headers,
            endpoint_bytes,
        };
        let slot = match fast_dispatch {
            Some(slot) => FastDispatchSlot::prepared(slot, payload),
            None if self.is_prepared() => {
                return (
                    admission_refusal(MemoryError::MissingRuntimeStorage, self.overload_reply),
                    None,
                );
            }
            None => FastDispatchSlot::ordinary(payload),
        };
        native.extensions_mut().insert(slot);
        let mut response = match tower::ServiceExt::oneshot(router, native).await {
            Ok(response) => response,
            Err(never) => match never {},
        };
        let handled = response
            .extensions_mut()
            .remove::<FastEndpointHandled>()
            .is_some();
        if !handled
            && self
                .apply_fast_response_limits(&mut response, None)
                .is_err()
        {
            response = terminal_response(StatusCode::INTERNAL_SERVER_ERROR);
        }
        let origin = match origin_parts {
            Some((retention, quota, queue_permit, fast_origin))
                if !response.body().is_end_stream() =>
            {
                let Some(fast_origin) = fast_origin else {
                    return (
                        admission_refusal(MemoryError::MissingRuntimeStorage, self.overload_reply),
                        None,
                    );
                };
                Some(crate::prepared_transport_body::TransportOrigin::Fast(
                    crate::prepared_transport_body::FastOriginOwner::publish(
                        fast_origin,
                        crate::prepared_transport_body::FastTransportOrigin {
                            _retention: retention,
                            _quota: quota,
                            _queue_permit: queue_permit,
                        },
                    ),
                ))
            }
            Some(_) | None => None,
        };
        (response, origin)
    }

    /// Retain one outer owner before native route selection and across every response body.
    #[allow(clippy::too_many_lines)]
    async fn dispatch_native(
        self: Arc<Self>,
        native: http::Request<Body>,
        router: axum::Router,
        admission: Option<PreparedRequestAdmission<E, R>>,
    ) -> NativeResponse<E, R> {
        if admission.is_none() && self.can_fast_dispatch() {
            return self.dispatch_native_fast(native, router, None).await;
        }
        let NativeDispatchPreparation {
            _queue_permit,
            routing,
            _request,
            mut disconnected,
            output,
            receive,
        } = match self.prepare_native_dispatch(native, admission) {
            Continue(prepared) => prepared,
            Break(response) => return response,
        };
        let owner = self.clone();
        let routing = match &output {
            NativeOutput::Ordinary(_) => {
                NativeRoutingOwner::Ordinary(Arc::new(Mutex::new(Some(routing))))
            }
            NativeOutput::Prepared(control) => {
                if let Err(routing) = control.install_routing(routing) {
                    drop(routing);
                    return (terminal_response(StatusCode::SERVICE_UNAVAILABLE), None);
                }
                match control.try_clone() {
                    Ok(control) => NativeRoutingOwner::Prepared(control),
                    Err(error) => return (admission_refusal(error, self.overload_reply), None),
                }
            }
        };
        let fork_owner = match &output {
            NativeOutput::Prepared(control) => {
                let control_owner = match control.try_clone() {
                    Ok(control) => control,
                    Err(error) => return (admission_refusal(error, self.overload_reply), None),
                };
                let queue_guard = if control.retains_queue_permit() {
                    match output.try_clone() {
                        Ok(guard) => Some(guard),
                        Err(error) => return (admission_refusal(error, self.overload_reply), None),
                    }
                } else {
                    None
                };
                Some((control_owner, queue_guard))
            }
            NativeOutput::Ordinary(_) => None,
        };
        let task = effect_scope! {
        storage: &self.scopes.value().storage, execution: &self.scopes.value().execution,
        body: move |scope| {
                    let owner = owner.clone();
                    let output = match output.try_clone() {
                        Ok(output) => output,
                        Err(error) => return effect_from_result! { once; storage: &owner.scopes.value().storage, result: Err((owner.policy.native_error)(ServerError::Memory(error))), },
                    };
                    let routing = match routing.try_clone() {
                        Ok(routing) => routing,
                        Err(error) => return effect_from_result! { once; storage: &owner.scopes.value().storage, result: Err((owner.policy.native_error)(ServerError::Memory(error))), },
                    };
                    let router = router.clone();
                    let storage = owner.scopes.value().storage.try_clone();
                    let storage = match storage {
                        Ok(storage) => storage,
                        Err(error) => return effect_from_result! { once; storage: &owner.scopes.value().storage, result: Err((owner.policy.native_error)(ServerError::Memory(error))), },
                    };
                    crate::endpoint::native_once_in_args(
                        Some(&storage),
                        (owner, routing, router, scope, output),
                        execute_native_witness::<E, R>,
                    )
                },
        };
        let fork = match fork_owner {
            Some((control, queue_guard)) => {
                effect::effect_scope! { fork_unit_with_task_guard; scope: self.scope, program: effect_uninterruptible! { storage: &self.scopes.value().storage, program: task, }, owner: ForkControlGuard(Ok(control)), guard: ForkQueueGuard(Ok(queue_guard)), }
            }
            // Successful unit work has no outcome value to retain until shutdown.
            // Keep failures registered for host closure, and cancel active work normally.
            None => {
                effect::effect_scope! { fork_unit_with_task_guard; scope: self.scope, program: effect_uninterruptible! { storage: &self.scopes.value().storage, program: task, }, owner: (), guard: (), }
            }
        };
        match effect::effect! {
            run_in_context;
            context: self.context,
            // Native body completion can precede request cleanup. Retain this admitted
            // owner through host-scope closure; explicit disconnect cancellation still
            // reaches its nested work through the existing request token.
            program: fork,
            environment: self.environment.clone(),
        }
        .await
        {
            Exit::Success(_) => {
                self.receive_native_response(receive, &mut disconnected)
                    .await
            }
            Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
                (terminal_response(StatusCode::SERVICE_UNAVAILABLE), None)
            }
        }
    }
    async fn transform_native_routing(
        &self,
        progress: &mut NativeRoutingProgress<'_, E>,
        execution: (&Scope<E>, &NativeContext, &Arc<R>),
    ) -> ControlFlow<Exit<(), E>> {
        let (scope, context, root) = execution;
        for stage in &self.routing_hooks {
            let Some(current) = progress.routing.take() else {
                return Break(Exit::Die(Defect::static_message(
                    "native routing owner missing",
                )));
            };
            let snapshot = if self.request_storage.is_some() {
                match current.reserve_snapshot() {
                    Ok(snapshot) => Some(snapshot),
                    Err(error) if is_admission_capacity(error) => {
                        *progress.ready = Some(admission_refusal(error, self.overload_reply));
                        *progress.capacity = Some(error);
                        break;
                    }
                    Err(error) => {
                        *progress.failure = Some(Exit::Fail((self.policy.native_error)(
                            ServerError::Memory(error),
                        )));
                        break;
                    }
                }
            } else {
                None
            };
            let outcome = match stage {
                RoutingStage::Ordinary(stage) => match effect::effect! {
                    run_in_context;
                    context: context,
                    program: stage(current, match scope.try_clone() { Ok(scope) => scope, Err(error) => return Break(Exit::Fail((self.policy.native_error)(ServerError::Memory(error)))) }),
                    environment: root.clone(),
                }.await
                {
                    Exit::Success(next) => Exit::Success(Ok(next)),
                    Exit::Fail(error) => Exit::Fail(error),
                    Exit::Die(defect) => Exit::Die(defect),
                    Exit::Interrupted => Exit::Interrupted,
                    Exit::FinalizationFailed(failed) => Exit::FinalizationFailed(failed),
                },
                RoutingStage::Checked { updated_head, stage } => {
                    let updated = if *updated_head {
                        let vacancy = if self.request_storage.is_some() {
                            match current.reserve_snapshot() {
                                Ok(vacancy) => Some(vacancy),
                                Err(error) if is_admission_capacity(error) => {
                                    *progress.ready = Some(admission_refusal(error, self.overload_reply));
                                    *progress.capacity = Some(error);
                                    break;
                                }
                                Err(error) => {
                                    *progress.failure = Some(Exit::Fail((self.policy.native_error)(ServerError::Memory(error))));
                                    break;
                                }
                            }
                        } else { None };
                        Some(crate::RoutingSnapshotReservation(vacancy))
                    } else { None };
                    effect::effect! {
                        run_in_context;
                        context: context,
                        program: stage(current, match progress.request.try_clone() { Ok(request) => request, Err(error) => return Break(Exit::Fail((self.policy.native_error)(ServerError::Memory(error)))) }, updated, match scope.try_clone() { Ok(scope) => scope, Err(error) => return Break(Exit::Fail((self.policy.native_error)(ServerError::Memory(error)))) }),
                        environment: root.clone(),
                    }.await
                }
            };
            if !self.apply_native_routing_outcome(progress, snapshot, outcome) {
                break;
            }
        }
        Continue(())
    }

    fn native_router_snapshot(
        &self,
        progress: &mut NativeRoutingProgress<'_, E>,
    ) -> Option<crate::prepared_request_storage::SnapshotVacancy> {
        if self.request_storage.is_some()
            && progress.failure.is_none()
            && progress.capacity.is_none()
        {
            match progress
                .routing
                .as_ref()
                .ok_or(effect::memory::MemoryError::ConstructionUnbound)
                .and_then(crate::RoutingRequest::reserve_snapshot)
            {
                Ok(snapshot) => Some(snapshot),
                Err(error) if is_admission_capacity(error) => {
                    *progress.ready = Some(admission_refusal(error, self.overload_reply));
                    *progress.capacity = Some(error);
                    None
                }
                Err(error) => {
                    *progress.failure = Some(Exit::Fail((self.policy.native_error)(
                        ServerError::Memory(error),
                    )));
                    None
                }
            }
        } else {
            None
        }
    }

    fn publish_native_outer_signal(
        &self,
        request: &Request,
        output: &NativeOutput<E, R>,
    ) -> Exit<(), E> {
        let outer_vacancy = output
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .outer_vacancy
            .take();
        let outer_signal = match (outer_vacancy, &self.body_pool) {
            (Some(vacancy), Some(pool)) => {
                let (signal, wait) = vacancy.publish(match request.cancellation().try_clone() {
                    Ok(token) => token,
                    Err(error) => {
                        return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                    }
                });
                output
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .outer_wait = Some(BodySignalWait::Prepared(wait));
                let Some(cleanup) = &self.cleanup else {
                    return Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into());
                };
                let cleanup = match cleanup.try_clone() {
                    Ok(cleanup) => cleanup,
                    Err(error) => {
                        return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                    }
                };
                request.insert_extension(crate::body::BodyPoolAccess::<E>(
                    Ok(match pool.try_clone() {
                        Ok(pool) => pool,
                        Err(error) => {
                            return Exit::Fail((self.policy.native_error)(ServerError::Memory(
                                error,
                            )));
                        }
                    }),
                    Ok(cleanup),
                ));
                BodySignal::Prepared(signal)
            }
            (None, None) => BodySignal::ordinary(match request.cancellation().try_clone() {
                Ok(token) => token,
                Err(error) => {
                    return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                }
            }),
            (Some(_), None) | (None, Some(_)) => {
                return Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into());
            }
        };
        request.insert_extension(OuterDelivery(Ok(outer_signal)));
        Exit::Success(())
    }

    fn apply_native_routing_outcome(
        &self,
        progress: &mut NativeRoutingProgress<'_, E>,
        snapshot: Option<crate::prepared_request_storage::SnapshotVacancy>,
        outcome: Exit<Result<crate::RoutingRequest, MemoryError>, E>,
    ) -> bool {
        match outcome {
            Exit::Success(Ok(next)) => {
                *progress.request = match snapshot {
                    Some(snapshot) => match next.request_with_vacancy(snapshot) {
                        Ok(value) => value,
                        Err(error) if is_admission_capacity(error) => {
                            *progress.ready = Some(admission_refusal(error, self.overload_reply));
                            *progress.capacity = Some(error);
                            return false;
                        }
                        Err(error) => {
                            *progress.failure = Some(Exit::Fail((self.policy.native_error)(
                                ServerError::Memory(error),
                            )));
                            return false;
                        }
                    },
                    None => match next.request() {
                        Ok(request) => request,
                        Err(error) => {
                            *progress.failure = Some(Exit::Fail((self.policy.native_error)(
                                ServerError::Memory(error),
                            )));
                            return false;
                        }
                    },
                };
                *progress.routing = Some(next);
            }
            Exit::Success(Err(error)) if is_admission_capacity(error) => {
                *progress.ready = Some(admission_refusal(error, self.overload_reply));
                *progress.capacity = Some(error);
                return false;
            }
            Exit::Success(Err(error)) => {
                *progress.failure = Some(Exit::Fail((self.policy.native_error)(
                    ServerError::Memory(error),
                )));
                return false;
            }
            Exit::Fail(error) => {
                *progress.failure = Some(Exit::Fail(error));
                return false;
            }
            Exit::Die(defect) => {
                *progress.failure = Some(Exit::Die(defect));
                return false;
            }
            Exit::Interrupted => {
                *progress.failure = Some(Exit::Interrupted);
                return false;
            }
            Exit::FinalizationFailed(failed) => {
                *progress.failure = Some(Exit::FinalizationFailed(failed));
                return false;
            }
        }
        true
    }

    fn native_route_watches(
        &self,
        output: &NativeOutput<E, R>,
    ) -> Exit<NativeRouteWatches<E, R>, E> {
        let (selection, selected, classified, classification) = match output {
            NativeOutput::Prepared(owner) if owner.watches_configured() => {
                let Some(watches) = owner.take_watches() else {
                    return Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into());
                };
                let (classification, selection) = match owner.watch_producers() {
                    Ok(producers) => producers,
                    Err(error) => {
                        return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                    }
                };
                let selection_owner = match owner.try_clone() {
                    Ok(owner) => owner,
                    Err(error) => {
                        return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                    }
                };
                let classification_owner = match owner.try_clone() {
                    Ok(owner) => owner,
                    Err(error) => {
                        return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                    }
                };
                (
                    SelectionSender::Prepared(selection),
                    SelectionReceiver::Prepared {
                        receiver: watches.selection,
                        _owner: selection_owner,
                    },
                    ClassificationSender::Prepared(classification),
                    ClassificationReceiver::Prepared {
                        receiver: watches.classification,
                        _owner: classification_owner,
                    },
                )
            }
            NativeOutput::Ordinary(_) | NativeOutput::Prepared(_) => {
                let (selection, selected) = watch::channel(None::<Arc<NativeSelection<R>>>);
                let (classified, classification) = watch::channel(None::<Request>);
                (
                    SelectionSender::Ordinary(selection),
                    SelectionReceiver::Ordinary(selected),
                    ClassificationSender::Ordinary(classified),
                    ClassificationReceiver::Ordinary(classification),
                )
            }
        };
        Exit::Success(NativeRouteWatches {
            selection,
            selected,
            classified,
            classification,
        })
    }

    fn native_route_gates(&self, output: &NativeOutput<E, R>) -> Exit<NativeRouteGates<E, R>, E> {
        let (start, gate, selection_start, selection_gate) = match output {
            NativeOutput::Ordinary(_) => {
                let (start, gate) = oneshot::channel();
                let (selection_start, selection_gate) = oneshot::channel();
                (
                    NativeContextSender::Ordinary(start),
                    NativeContextGate::Ordinary(Arc::new(Mutex::new(Some(gate)))),
                    NativeContextSender::Ordinary(selection_start),
                    NativeContextGate::Ordinary(Arc::new(Mutex::new(Some(selection_gate)))),
                )
            }
            NativeOutput::Prepared(owner) => {
                let Some(gates) = owner.take_gates() else {
                    return Exit::Die(Defect::new("prepared context gates missing"));
                };
                let start_owner = match owner.try_clone() {
                    Ok(owner) => owner,
                    Err(error) => {
                        return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                    }
                };
                let gate_owner = match owner.try_clone() {
                    Ok(owner) => owner,
                    Err(error) => {
                        return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                    }
                };
                let selection_start_owner = match owner.try_clone() {
                    Ok(owner) => owner,
                    Err(error) => {
                        return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                    }
                };
                let selection_gate_owner = match owner.try_clone() {
                    Ok(owner) => owner,
                    Err(error) => {
                        return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                    }
                };
                (
                    NativeContextSender::Prepared(gates.start, start_owner),
                    NativeContextGate::Prepared(gate_owner, false),
                    NativeContextSender::Prepared(gates.selection, selection_start_owner),
                    NativeContextGate::Prepared(selection_gate_owner, true),
                )
            }
        };
        Exit::Success(NativeRouteGates {
            start,
            gate,
            selection_start,
            selection_gate,
        })
    }

    fn native_request_shadow(
        &self,
        request: &Request,
        output: &NativeOutput<E, R>,
    ) -> Exit<NativeRequestShadow<E, R>, E> {
        Exit::Success(match output {
            NativeOutput::Ordinary(_) => {
                NativeRequestShadow::Ordinary(Arc::new(Mutex::new(match request.try_clone() {
                    Ok(request) => request,
                    Err(error) => {
                        return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                    }
                })))
            }
            NativeOutput::Prepared(control) => {
                match control.request_shadow(match request.try_clone() {
                    Ok(request) => request,
                    Err(error) => {
                        return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                    }
                }) {
                    Ok(shadow) => NativeRequestShadow::Prepared(shadow),
                    Err(request) => {
                        drop(request);
                        return Exit::Die(
                            effect::LibraryDefect::PreparedConstructionUnbound.into(),
                        );
                    }
                }
            }
        })
    }

    async fn observe_native_classification(
        &self,
        fiber: effect::Fiber<http::Response<Body>, E>,
        progress: &mut NativeRoutingProgress<'_, E>,
        classification: &mut ClassificationReceiver<E, R>,
        execution: (&NativeContext, &Arc<R>),
    ) -> (Option<effect::Fiber<http::Response<Body>, E>>, bool) {
        let (context, root) = execution;
        let mut routed = None;
        let mut matched = false;
        let observing = effect::effect! {
            run_in_context;
            context: context,
            program: effect::effect_scope! { join; fiber: fiber, },
            environment: root.clone(),
        };
        pin!(observing);
        loop {
            let classified = match classification.snapshot() {
                Ok(classified) => classified,
                Err(error) => {
                    *progress.failure = Some(Exit::Fail((self.policy.native_error)(
                        ServerError::Memory(error),
                    )));
                    break;
                }
            };
            if let Some(classified) = classified {
                *progress.request = classified;
                matched = true;
                break;
            }
            select! {
                response=&mut observing=>{match response {Exit::Success(response)=>*progress.ready=Some(response),Exit::Fail(error)=>*progress.failure=Some(Exit::Fail(error)),Exit::Die(defect)=>*progress.failure=Some(Exit::Die(defect)),Exit::Interrupted=>*progress.failure=Some(Exit::Interrupted),Exit::FinalizationFailed(failed)=>*progress.failure=Some(Exit::FinalizationFailed(failed))}break;},
                changed=classification.changed()=>{if changed.is_err(){*progress.failure=Some(Exit::Die(Defect::static_message("native route classification closed")));break;}}
            }
        }
        if progress.ready.is_none() && progress.failure.is_none() {
            routed = Some(fiber);
        }
        (routed, matched)
    }

    async fn classify_native_route(
        &self,
        progress: &mut NativeRoutingProgress<'_, E>,
        native_router: &mut Option<axum::Router>,
        native_snapshot: Option<crate::prepared_request_storage::SnapshotVacancy>,
        slot: &NativeSlotOwner<E, R>,
        classification: &mut ClassificationReceiver<E, R>,
        execution: (&Scope<E>, &NativeContext, &Arc<R>),
    ) -> ControlFlow<Exit<(), E>, (Option<effect::Fiber<http::Response<Body>, E>>, bool)> {
        let (scope, context, root) = execution;
        let mut routed = None;
        let mut matched = false;
        if progress.failure.is_none() && progress.capacity.is_none() {
            let Some(routing) = progress.routing.take() else {
                return Break(Exit::Die(Defect::static_message(
                    "native routing owner missing",
                )));
            };
            let native = match (&self.request_storage, native_snapshot) {
                (Some(_), Some(snapshot)) => match routing.into_native_with_vacancy(snapshot) {
                    Ok(value) => Some(value),
                    Err((error, routing)) if is_admission_capacity(error) => {
                        drop(routing);
                        *progress.ready = Some(admission_refusal(error, self.overload_reply));
                        *progress.capacity = Some(error);
                        None
                    }
                    Err((error, routing)) => {
                        drop(routing);
                        *progress.failure = Some(Exit::Fail((self.policy.native_error)(
                            ServerError::Memory(error),
                        )));
                        None
                    }
                },
                (None, None) => match routing.into_native() {
                    Ok(native) => Some(native),
                    Err(error) => {
                        return Break(Exit::Fail((self.policy.native_error)(ServerError::Memory(
                            error,
                        ))));
                    }
                },
                (Some(_), None) | (None, Some(_)) => {
                    return Break(Exit::Die(
                        effect::LibraryDefect::PreparedConstructionUnbound.into(),
                    ));
                }
            };
            if let Some(mut native) = native {
                let extension = match slot.try_clone() {
                    Ok(slot) => slot,
                    Err(error) => {
                        return Break(Exit::Fail((self.policy.native_error)(ServerError::Memory(
                            error,
                        ))));
                    }
                };
                native
                    .extensions_mut()
                    .insert(NativeSlotExtension(Ok(extension)));
                let Some(native_router) = native_router.take() else {
                    return Break(Exit::Die(Defect::static_message(
                        "native router owner missing",
                    )));
                };
                let program = crate::endpoint::native_once_in(
                    Some(&self.scopes.value().storage),
                    move |_, _| async move {
                        match tower::ServiceExt::oneshot(native_router, native).await {
                            Ok(response) => Exit::Success(response),
                            Err(error) => match error {},
                        }
                    },
                );
                match effect::effect! {
                    run_in_context;
                    context: context,
                    program: effect::effect_scope! { fork; scope: scope, program: program, },
                    environment: root.clone(),
                }
                .await
                {
                    Exit::Success(fiber) => {
                        (routed, matched) = self
                            .observe_native_classification(
                                fiber,
                                progress,
                                classification,
                                (context, root),
                            )
                            .await;
                    }
                    Exit::Fail(error) => *progress.failure = Some(Exit::Fail(error)),
                    Exit::Die(defect) => *progress.failure = Some(Exit::Die(defect)),
                    Exit::Interrupted => *progress.failure = Some(Exit::Interrupted),
                    Exit::FinalizationFailed(failed) => {
                        *progress.failure = Some(Exit::FinalizationFailed(failed));
                    }
                }
            }
        }
        Continue((routed, matched))
    }

    fn admit_native_route_slot(
        &self,
        request: &Request,
        output: &NativeOutput<E, R>,
        execution: (&Scope<E>, &NativeContext),
    ) -> Exit<NativeRouterBridge<E, R>, E> {
        let (scope, context) = execution;
        let NativeRouteWatches {
            selection,
            selected,
            classified,
            classification,
        } = match self.native_route_watches(output).into_failure() {
            Ok(watches) => watches,
            Err(failure) => return failure,
        };
        let NativeRouteGates {
            start,
            gate,
            selection_start,
            selection_gate,
        } = match self.native_route_gates(output).into_failure() {
            Ok(gates) => gates,
            Err(failure) => return failure,
        };
        let request_shadow = match self.native_request_shadow(request, output).into_failure() {
            Ok(shadow) => shadow,
            Err(failure) => return failure,
        };
        let slot = NativeSlot {
            scope: match scope.try_clone() {
                Ok(scope) => scope,
                Err(error) => {
                    return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                }
            },
            context: context.clone(),
            selection,
            classified,
            selection_start: selection_gate,
            start: gate,
            request: request_shadow,
            inner: match output {
                NativeOutput::Ordinary(_) => {
                    NativeInnerDriver::Ordinary(Arc::new(Mutex::new(None)))
                }
                NativeOutput::Prepared(control) => match control.try_clone() {
                    Ok(control) => NativeInnerDriver::Prepared(control),
                    Err(error) => {
                        return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                    }
                },
            },
            output: match output.try_clone() {
                Ok(output) => output,
                Err(error) => {
                    return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                }
            },
        };
        let vacancy = output
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .native_slot
            .take();
        let slot = match (output, vacancy) {
            (NativeOutput::Prepared(_), Some(vacancy)) => {
                NativeSlotOwner::Prepared(vacancy.publish(slot))
            }
            (NativeOutput::Ordinary(_), None) => NativeSlotOwner::Ordinary(slot),
            (NativeOutput::Prepared(_), None) | (NativeOutput::Ordinary(_), Some(_)) => {
                return Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into());
            }
        };
        Exit::Success(NativeRouterBridge {
            selected,
            classification,
            start,
            selection_start,
            slot,
        })
    }

    fn native_selection_program(
        &self,
        owner: Arc<Self>,
        work: NativeSelectionWork<E, R>,
        decorated_request: Option<&Request>,
    ) -> Exit<Effect<(), E, R>, E> {
        let NativeSelectionWork {
            request,
            ready,
            routed,
            failure,
            capacity,
            scope,
            output,
            slot,
            selected,
            start,
            selection_start,
            matched,
        } = work;
        let mut selection_program = crate::endpoint::native_once_in_args(
            Some(&self.scopes.value().storage),
            (
                owner,
                NativeResponseState {
                    request,
                    ready,
                    routed,
                    failure,
                    capacity,
                },
                scope,
                output,
                Some((
                    slot,
                    NativeSelectionGates {
                        selected,
                        start,
                        selection_start,
                    },
                )),
                matched,
            ),
            complete_selection_witness::<E, R>,
        );
        if capacity.is_none()
            && let Some(decorated_request) = decorated_request
        {
            for decorate in self.selection_decorators.iter().rev() {
                selection_program = decorate(
                    match decorated_request.try_clone() {
                        Ok(request) => request,
                        Err(error) => {
                            return Exit::Fail((self.policy.native_error)(ServerError::Memory(
                                error,
                            )));
                        }
                    },
                    selection_program,
                );
            }
        }
        Exit::Success(selection_program)
    }

    async fn prepare_native_routing(
        &self,
        progress: &mut NativeRoutingProgress<'_, E>,
        output: &NativeOutput<E, R>,
        execution: (&Scope<E>, &NativeContext, &Arc<R>),
    ) -> ControlFlow<Exit<(), E>, Option<crate::prepared_request_storage::SnapshotVacancy>> {
        if let Break(failure) = self.transform_native_routing(progress, execution).await {
            return Break(failure);
        }
        // Reserve the router snapshot before publishing body/slot/watch owners.
        let native_snapshot = self.native_router_snapshot(progress);
        if let Err(failure) = self
            .publish_native_outer_signal(progress.request, output)
            .into_failure()
        {
            return Break(failure);
        }
        Continue(native_snapshot)
    }

    fn reconcile_native_classification(
        progress: &mut NativeRoutingProgress<'_, E>,
        output: &NativeOutput<E, R>,
        matched: bool,
    ) {
        if !matched {
            progress.request.insert_extension(RouteKind::Native);
            if progress.ready.is_some() {
                let refused = output
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .route_capacity
                    .take();
                *progress.capacity = progress.capacity.or(refused);
            }
        }
    }

    fn initial_native_request(&self, routing: &mut crate::RoutingRequest) -> Exit<Request, E> {
        let request = if self.request_storage.is_some() {
            routing.take_initial_request()
        } else {
            routing.request()
        };
        match request {
            Ok(request) => Exit::Success(request),
            Err(error) => Exit::Fail((self.policy.native_error)(ServerError::Memory(error))),
        }
    }

    async fn complete_native_capacity(
        self: Arc<Self>,
        state: NativeResponseState<E>,
        execution: (Scope<E>, NativeContext, Arc<R>),
        output: NativeOutput<E, R>,
    ) -> Exit<(), E> {
        state.request.insert_extension(RouteKind::Native);
        self.complete_native_selection(state, execution, output, None, false)
            .await
    }

    /// Run native transforms once before matching; select R after native auth/culture,
    /// then let outer decorators own routing/body work and typed cleanup settlement.
    #[allow(clippy::too_many_lines)]
    async fn execute_native(
        self: Arc<Self>,
        mut routing: crate::RoutingRequest,
        native_router: axum::Router,
        scope: Scope<E>,
        output: NativeOutput<E, R>,
        context: NativeContext,
        root: Arc<R>,
    ) -> Exit<(), E> {
        let mut native_router = Some(native_router);
        let mut request = match self.initial_native_request(&mut routing).into_failure() {
            Ok(request) => request,
            Err(failure) => return failure,
        };
        let mut routing = Some(routing);
        let mut failure = None;
        let mut capacity = None;
        let mut ready = None;
        let mut progress = NativeRoutingProgress {
            request: &mut request,
            routing: &mut routing,
            failure: &mut failure,
            capacity: &mut capacity,
            ready: &mut ready,
        };
        let native_snapshot = match self
            .prepare_native_routing(&mut progress, &output, (&scope, &context, &root))
            .await
        {
            Continue(snapshot) => snapshot,
            Break(failure) => return failure,
        };
        if progress.capacity.is_some() {
            return self
                .complete_native_capacity(
                    NativeResponseState {
                        request,
                        ready,
                        routed: None,
                        failure,
                        capacity,
                    },
                    (scope, context, root),
                    output,
                )
                .await;
        }
        let NativeRouterBridge {
            selected,
            mut classification,
            start,
            selection_start,
            slot,
        } = match self
            .admit_native_route_slot(progress.request, &output, (&scope, &context))
            .into_failure()
        {
            Ok(bridge) => bridge,
            Err(failure) => return failure,
        };
        let (routed, matched) = match self
            .classify_native_route(
                &mut progress,
                &mut native_router,
                native_snapshot,
                &slot,
                &mut classification,
                (&scope, &context, &root),
            )
            .await
        {
            Continue(classified) => classified,
            Break(failure) => return failure,
        };
        Self::reconcile_native_classification(&mut progress, &output, matched);
        let owner = self.clone();
        let decorated_request = if self.selection_decorators.is_empty() {
            None
        } else {
            match request.try_clone() {
                Ok(request) => Some(request),
                Err(error) => {
                    return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                }
            }
        };
        let selection_program = match self
            .native_selection_program(
                owner,
                NativeSelectionWork {
                    request,
                    ready,
                    routed,
                    failure,
                    capacity,
                    scope,
                    output,
                    slot,
                    selected,
                    start,
                    selection_start,
                    matched,
                },
                decorated_request.as_ref(),
            )
            .into_failure()
        {
            Ok(program) => program,
            Err(failure) => return failure,
        };
        effect::effect! { run_in_context; context: context, program: selection_program, environment: root, }.await
    }

    async fn await_native_selection(
        &self,
        routed: &mut Option<effect::Fiber<http::Response<Body>, E>>,
        ready: &mut Option<http::Response<Body>>,
        failure: &mut Option<Exit<(), E>>,
        selected: &mut Option<SelectionReceiver<E, R>>,
        selection_start: Option<NativeContextSender<E, R>>,
        execution: (&NativeContext, &Arc<R>),
    ) -> Exit<Option<(Request, Arc<R>, bool)>, E> {
        let (context, root) = execution;
        let mut chosen = None;
        let Some(selection_start) = selection_start else {
            return Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into());
        };
        let Some(selected) = selected.as_mut() else {
            return Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into());
        };
        selection_start.send(context.clone());
        if let Some(fiber) = routed.take() {
            let observing = effect::effect! {
                run_in_context;
                context: context,
                program: effect::effect_scope! { join; fiber: fiber, },
                environment: root.clone(),
            };
            pin!(observing);
            loop {
                let selection = match selected.snapshot() {
                    Ok(selection) => selection,
                    Err(error) => {
                        *failure = Some(Exit::Fail((self.policy.native_error)(
                            ServerError::Memory(error),
                        )));
                        break;
                    }
                };
                if selection.is_some() {
                    chosen = selection;
                    break;
                }
                select! {
                    response=&mut observing=>{match response {Exit::Success(response)=>*ready=Some(response),Exit::Fail(error)=>*failure=Some(Exit::Fail(error)),Exit::Die(defect)=>*failure=Some(Exit::Die(defect)),Exit::Interrupted=>*failure=Some(Exit::Interrupted),Exit::FinalizationFailed(failed)=>*failure=Some(Exit::FinalizationFailed(failed))}break;},
                    changed=selected.changed()=>{if changed.is_err(){*failure=Some(Exit::Die(Defect::new("native environment selection closed")));break;}}
                }
            }
            if ready.is_none() && failure.is_none() {
                *routed = Some(fiber);
            }
        } else {
            *failure = Some(Exit::Die(Defect::new(
                "matched native request driver missing",
            )));
        }
        Exit::Success(chosen)
    }

    async fn native_selection_environment(
        &self,
        request: &mut Request,
        chosen: &mut Option<(Request, Arc<R>, bool)>,
        failure: &mut Option<Exit<(), E>>,
        capacity: Option<MemoryError>,
        execution: (&NativeContext, &Arc<R>),
    ) -> Exit<(Arc<R>, bool), E> {
        let (context, root) = execution;
        Exit::Success(if capacity.is_some() {
            (root.clone(), false)
        } else if let Some((chosen_request, environment, selected)) = chosen.take() {
            *request = chosen_request;
            (environment, selected)
        } else {
            if failure.is_none() {
                for hook in &self.hooks {
                    let exit = effect::effect! {
                        run_in_context;
                        context: context,
                        program: hook(match request.try_clone() { Ok(request) => request, Err(error) => return Exit::Fail((self.policy.native_error)(ServerError::Memory(error))) }),
                        environment: root.clone(),
                    }.await;
                    if !matches!(exit, Exit::Success(())) {
                        *failure = Some(exit);
                        break;
                    }
                }
            }
            if failure.is_none() {
                match effect::effect! {
                    run_in_context;
                    context: context,
                    program: (self.binding.resolve)(match request.try_clone() { Ok(request) => request, Err(error) => return Exit::Fail((self.policy.native_error)(ServerError::Memory(error))) }),
                    environment: root.clone(),
                }
                    .await
                {
                    Exit::Success(environment) => (environment, true),
                    Exit::Fail(error) => {
                        *failure = Some(Exit::Fail(error));
                        (root.clone(), false)
                    }
                    Exit::Die(defect) => {
                        *failure = Some(Exit::Die(defect));
                        (root.clone(), false)
                    }
                    Exit::Interrupted => {
                        *failure = Some(Exit::Interrupted);
                        (root.clone(), false)
                    }
                    Exit::FinalizationFailed(failed) => {
                        *failure = Some(Exit::FinalizationFailed(failed));
                        (root.clone(), false)
                    }
                }
            } else {
                (root.clone(), false)
            }
        })
    }

    fn native_completion_captures(
        &self,
        request: &Request,
        scope: &Scope<E>,
        output: &NativeOutput<E, R>,
        slot: Option<&NativeSlotOwner<E, R>>,
        capacity: Option<MemoryError>,
    ) -> Exit<NativeCompletionCaptures<E, R>, E> {
        let body_state = match output {
            NativeOutput::Ordinary(_) => BodySignalState::Ordinary(Arc::new(Mutex::new(None))),
            NativeOutput::Prepared(control) => match control.body_state() {
                Ok(state) => BodySignalState::PreparedOuter(state),
                Err(error) => {
                    return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                }
            },
        };
        let final_state = match body_state.try_clone() {
            Ok(state) => state,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let response_request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let response_input = match response_request.try_clone() {
            Ok(request) => request,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let policy = self.policy.clone();
        let hooks = if capacity.is_some() {
            None
        } else {
            Some(self.response_hooks.clone())
        };
        let observation_output = match output.try_clone() {
            Ok(output) => output,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let terminal_output = match output.try_clone() {
            Ok(output) => output,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let close_scope = match scope.try_clone() {
            Ok(scope) => scope,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let inner = match slot.map(|slot| slot.inner.try_clone()).transpose() {
            Ok(inner) => inner,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let response_limits = self.response_limits;
        Exit::Success(NativeCompletionCaptures {
            body_state,
            final_state,
            response_request,
            response_input,
            policy,
            hooks,
            observation_output,
            terminal_output,
            close_scope,
            inner,
            response_limits,
        })
    }

    fn native_completion_program(
        &self,
        captures: NativeCompletionCaptures<E, R>,
        outcomes: NativeSelectionOutcomes<E>,
        scope: Scope<E>,
        output: NativeOutput<E, R>,
        start: Option<NativeContextSender<E, R>>,
    ) -> NativeCompletionProgram<E, R> {
        let NativeCompletionCaptures {
            body_state,
            final_state,
            response_request,
            response_input,
            policy,
            hooks,
            observation_output,
            terminal_output,
            close_scope,
            inner,
            response_limits,
        } = captures;
        let NativeSelectionOutcomes {
            ready,
            routed,
            failure,
            capacity,
        } = outcomes;
        let complete = crate::endpoint::native_once_in_args(
            Some(&self.scopes.value().storage),
            (
                NativeResponseState {
                    request: response_input,
                    ready,
                    routed,
                    failure,
                    capacity,
                },
                scope,
                output,
                body_state,
                final_state,
                response_request,
                policy,
                hooks,
                observation_output,
                close_scope,
                inner,
                response_limits,
                start,
            ),
            finish_native_witness::<E, R>,
        );
        (complete, terminal_output)
    }

    async fn run_native_completion(
        &self,
        request: &Request,
        environment: Arc<R>,
        complete: Effect<(), E, R>,
        context: &NativeContext,
        selected_request: bool,
        terminal_output: &NativeOutput<E, R>,
    ) -> Exit<(), E> {
        let cancellation = match environment.cancellation().try_clone() {
            Ok(token) => token,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let request_cancel = match request.cancellation().try_clone() {
            Ok(token) => token,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let request_cancelled = match request_cancel.try_cancelled() {
            Ok(wait) => wait,
            Err(error) => {
                if selected_request {
                    let _ = cancellation.request();
                }
                let terminal = terminal_output
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .installed_terminal
                    .take();
                if let Some(terminal) = terminal {
                    terminal.retain_terminal();
                }
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let reactor = environment.tokio().clone();
        let running = native_io(reactor, async {
            if selected_request {
                effect::effect! {
                    run_cancellable_in_context;
                    context: context,
                    program: complete,
                    environment: environment,
                }
                .await
            } else {
                effect::effect! { run_in_context; context: context, program: complete, environment: environment, }.await
            }
        });
        pin!(running);
        let exit = select! {
            exit = &mut running => exit,
            () = request_cancelled => {
                if selected_request {
                    let _ = cancellation.request();
                }
                running.await
            }
        };
        let terminal = terminal_output
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .installed_terminal
            .take();
        if let Some(terminal) = terminal {
            if matches!(exit, Exit::Success(())) {
                // Request scope, producer and observers have settled. Response
                // data and tracked native owners independently retain the root.
                unsafe { terminal.release_handled() };
            } else {
                terminal.retain_terminal();
            }
        }
        exit
    }

    fn native_selection_channels(
        bundle: Option<(NativeSlotOwner<E, R>, NativeSelectionGates<E, R>)>,
        matched: bool,
        capacity: Option<MemoryError>,
    ) -> Exit<NativeSelectionChannels<E, R>, E> {
        Exit::Success(match bundle {
            Some((
                slot,
                NativeSelectionGates {
                    selected,
                    start,
                    selection_start,
                },
            )) => NativeSelectionChannels {
                slot: Some(slot),
                selected: Some(selected),
                start: Some(start),
                selection_start: Some(selection_start),
            },
            None if !matched && capacity.is_some() => NativeSelectionChannels {
                slot: None,
                selected: None,
                start: None,
                selection_start: None,
            },
            None => return Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into()),
        })
    }

    /// Start matched authentication under the outer context, then retain that context across
    /// selected-R execution and the uniquely owned terminal/cleanup outcome.
    async fn complete_native_selection(
        self: Arc<Self>,
        state: NativeResponseState<E>,
        execution: (Scope<E>, NativeContext, Arc<R>),
        output: NativeOutput<E, R>,
        bundle: Option<(NativeSlotOwner<E, R>, NativeSelectionGates<E, R>)>,
        matched: bool,
    ) -> Exit<(), E> {
        let NativeResponseState {
            mut request,
            mut ready,
            mut routed,
            mut failure,
            capacity,
        } = state;
        let (scope, context, root) = execution;
        let NativeSelectionChannels {
            slot,
            mut selected,
            start,
            selection_start,
        } = match Self::native_selection_channels(bundle, matched, capacity).into_failure() {
            Ok(channels) => channels,
            Err(failure) => return failure,
        };
        let mut chosen = if matched {
            match self
                .await_native_selection(
                    &mut routed,
                    &mut ready,
                    &mut failure,
                    &mut selected,
                    selection_start,
                    (&context, &root),
                )
                .await
                .into_failure()
            {
                Ok(chosen) => chosen,
                Err(failure) => return failure,
            }
        } else {
            None
        };
        let (environment, selected_request) = match self
            .native_selection_environment(
                &mut request,
                &mut chosen,
                &mut failure,
                capacity,
                (&context, &root),
            )
            .await
            .into_failure()
        {
            Ok(environment) => environment,
            Err(failure) => return failure,
        };
        let captures = match self
            .native_completion_captures(&request, &scope, &output, slot.as_ref(), capacity)
            .into_failure()
        {
            Ok(captures) => captures,
            Err(failure) => return failure,
        };
        let (mut complete, terminal_output) = self.native_completion_program(
            captures,
            NativeSelectionOutcomes {
                ready,
                routed,
                failure,
                capacity,
            },
            scope,
            output,
            start,
        );
        if capacity.is_none() {
            for decorate in self.decorators.iter().rev() {
                complete = decorate(
                    match request.try_clone() {
                        Ok(request) => request,
                        Err(error) => {
                            return Exit::Fail((self.policy.native_error)(ServerError::Memory(
                                error,
                            )));
                        }
                    },
                    complete,
                );
            }
        }
        self.run_native_completion(
            &request,
            environment,
            complete,
            &context,
            selected_request,
            &terminal_output,
        )
        .await
    }

    fn dispatch_output(
        slot: Option<&NativeSlotOwner<E, R>>,
        on_capacity: Option<StaticOverloadReply>,
    ) -> ControlFlow<http::Response<Body>, DispatchOutput<E, R>> {
        let refuse =
            |error| route_admission_refusal(slot.map(|slot| &slot.output), error, on_capacity);
        let prepared_inner = slot.and_then(|slot| match &slot.output {
            NativeOutput::Prepared(control) => control.reserve_inner(),
            NativeOutput::Ordinary(_) => None,
        });
        Continue(match prepared_inner {
            Some(Ok((producer, receiver, first_resources))) => (
                InnerOutput::Prepared(producer),
                InnerResponseReceiver::Prepared(receiver),
                first_resources,
            ),
            Some(Err(error)) => return Break(refuse(error)),
            None => {
                let (send, receive) = oneshot::channel();
                (
                    InnerOutput::Ordinary(Arc::new(Mutex::new(Some(send)))),
                    InnerResponseReceiver::Ordinary(receive),
                    false,
                )
            }
        })
    }

    fn prepare_dispatch_body(
        slot: Option<&NativeSlotOwner<E, R>>,
        output: &InnerOutput<E, R>,
        first_resources: bool,
        on_capacity: Option<StaticOverloadReply>,
    ) -> ControlFlow<http::Response<Body>> {
        let refuse =
            |error| route_admission_refusal(slot.map(|slot| &slot.output), error, on_capacity);
        if let (Some(slot), InnerOutput::Prepared(_)) = (slot, output) {
            let Some((outer, pool)) = slot.request.with(|request| {
                request.with_extensions(|extensions| {
                    (
                        extensions.get::<OuterDelivery>().cloned(),
                        extensions.get::<crate::body::BodyPoolAccess<E>>().cloned(),
                    )
                })
            }) else {
                return Break(terminal_response(StatusCode::SERVICE_UNAVAILABLE));
            };
            let Some(outer) = outer else {
                return Break(terminal_response(StatusCode::SERVICE_UNAVAILABLE));
            };
            let Some(pool) = pool else {
                return Break(terminal_response(StatusCode::SERVICE_UNAVAILABLE));
            };
            let body_pool = match &pool.0 {
                Ok(pool) => pool,
                Err(error) => return Break(refuse(*error)),
            };
            let cleanup = match &pool.1 {
                Ok(cleanup) => cleanup,
                Err(error) => return Break(refuse(*error)),
            };
            if !first_resources {
                let outer_signal = match &outer.0 {
                    Ok(signal) => signal,
                    Err(error) => return Break(refuse(*error)),
                };
                let wait = match outer_signal.admit_wait() {
                    Ok(wait) => wait,
                    Err(error) => return Break(refuse(error)),
                };
                let first = match body_pool.reserve_reply(cleanup) {
                    Ok(vacancy) => vacancy,
                    Err(error) => return Break(refuse(error)),
                };
                let second = match body_pool.reserve_reply(cleanup) {
                    Ok(vacancy) => vacancy,
                    Err(error) => return Break(refuse(error)),
                };
                output.install_outer_wait(wait);
                output.install_body_vacancies([Some(first), Some(second)]);
            }
        }
        Continue(())
    }

    fn dispatch_publications(
        slot: Option<&NativeSlotOwner<E, R>>,
        on_capacity: Option<StaticOverloadReply>,
    ) -> ControlFlow<http::Response<Body>, Option<DispatchPublications<E, R>>> {
        let refuse =
            |error| route_admission_refusal(slot.map(|slot| &slot.output), error, on_capacity);
        Continue(if let Some(slot) = slot {
            let classification = match slot.classified.reserve() {
                Ok(publication) => publication,
                Err(error) => return Break(refuse(error)),
            };
            let selection = match slot.selection.reserve() {
                Ok(publication) => publication,
                Err(error) => return Break(refuse(error)),
            };
            Some((classification, selection))
        } else {
            None
        })
    }

    fn dispatch_cancellation(
        &self,
        slot: Option<&NativeSlotOwner<E, R>>,
        on_capacity: Option<StaticOverloadReply>,
    ) -> ControlFlow<http::Response<Body>, Cancellation> {
        let refuse =
            |error| route_admission_refusal(slot.map(|slot| &slot.output), error, on_capacity);
        Continue(match slot {
            Some(slot) => match slot
                .request
                .with(|request| request.cancellation().try_clone())
            {
                Some(Ok(cancellation)) => cancellation,
                Some(Err(error)) => return Break(refuse(error)),
                None => return Break(terminal_response(StatusCode::SERVICE_UNAVAILABLE)),
            },
            None => match self
                .context
                .cancellation()
                .and_then(Cancellation::try_child)
            {
                Ok(child) => child,
                Err(error) => return Break(refuse(error)),
            },
        })
    }

    fn prepare_dispatch(
        &self,
        mut native: http::Request<Body>,
        resources: &mut EndpointDispatchResources,
    ) -> ControlFlow<http::Response<Body>, InnerDispatch<E, R>> {
        let slot = match native
            .extensions_mut()
            .remove::<NativeSlotExtension<E, R>>()
        {
            Some(NativeSlotExtension(Ok(slot))) => Some(slot),
            Some(NativeSlotExtension(Err(error))) => {
                return Break(route_admission_refusal::<E, R>(
                    None,
                    error,
                    resources.on_capacity,
                ));
            }
            None => None,
        };
        let refuse = |error| {
            route_admission_refusal(
                slot.as_ref().map(|slot| &slot.output),
                error,
                resources.on_capacity,
            )
        };
        let (output, receive, first_resources) =
            match Self::dispatch_output(slot.as_ref(), resources.on_capacity) {
                Continue(output) => output,
                Break(response) => return Break(response),
            };
        if let Break(response) = Self::prepare_dispatch_body(
            slot.as_ref(),
            &output,
            first_resources,
            resources.on_capacity,
        ) {
            return Break(response);
        }
        let publications = match Self::dispatch_publications(slot.as_ref(), resources.on_capacity) {
            Continue(publications) => publications,
            Break(response) => return Break(response),
        };
        let cancellation = match self.dispatch_cancellation(slot.as_ref(), resources.on_capacity) {
            Continue(cancellation) => cancellation,
            Break(response) => return Break(response),
        };
        let request = match &self.request_storage {
            Some(pool) => match Request::try_from_native_in(native, cancellation, pool) {
                Ok(request) => request,
                Err(error) => return Break(refuse(error)),
            },
            None => match Request::from_native(native, cancellation) {
                Ok(request) => request,
                Err(error) => return Break(refuse(error)),
            },
        };
        if let Some(leases) = resources.bytes.take() {
            request.install_endpoint_bytes(leases);
        }
        if let Some(slot) = &slot
            && let Err(request) = slot.request.replace(match request.try_clone() {
                Ok(request) => request,
                Err(error) => return Break(refuse(error)),
            })
        {
            drop(request);
            return Break(terminal_response(StatusCode::SERVICE_UNAVAILABLE));
        }
        let disconnected = RequestDisconnect {
            request: match request.try_clone() {
                Ok(request) => request,
                Err(error) => return Break(refuse(error)),
            },
            armed: true,
        };
        Continue(InnerDispatch {
            slot,
            output,
            receive,
            publications,
            request,
            disconnected,
        })
    }

    fn build_fast_request(
        &self,
        mut native: http::Request<Body>,
        fast: FastDispatchPayload,
        metadata: crate::Registration,
        resources: EndpointDispatchResources,
    ) -> ControlFlow<http::Response<Body>, FastBuiltRequest> {
        let on_capacity = resources.on_capacity;
        let refuse = |error| admission_refusal(error, on_capacity);
        let response_headers = match fast.response_headers {
            Some(headers) => headers,
            None if self.is_prepared() => return Break(refuse(MemoryError::MissingRuntimeStorage)),
            None => ResponseHeaders::default(),
        };
        {
            let extensions = native.extensions_mut();
            extensions.insert(response_headers);
            extensions.insert(RouteKind::Endpoint);
            extensions.insert(metadata);
        }
        let request = match (&self.request_storage, fast.request_storage) {
            (Some(_), Some(reservation)) => {
                Request::from_reserved_native(native, fast.cancellation, reservation)
            }
            (Some(pool), None) => Request::try_from_native_in(native, fast.cancellation, pool),
            (None, _) if self.is_prepared() => Err(MemoryError::MissingRuntimeStorage),
            (None, _) => Request::from_native(native, fast.cancellation),
        };
        let request = match request {
            Ok(request) => request,
            Err(error) => return Break(refuse(error)),
        };
        if let Some(leases) = fast.endpoint_bytes
            && let Err(error) = request.install_shared_endpoint_bytes(leases)
        {
            return Break(refuse(error));
        }
        if let Some(leases) = resources.bytes {
            request.install_endpoint_bytes(leases);
        }
        let disconnected = RequestDisconnect {
            request: match request.try_clone() {
                Ok(request) => request,
                Err(error) => return Break(refuse(error)),
            },
            armed: true,
        };
        Continue(FastBuiltRequest {
            request,
            disconnected,
            on_capacity,
        })
    }

    fn validate_fast_accepts(request: &Request) -> Result<(), ServerError> {
        request.with_extensions(|extensions| {
            let Some(meta) = extensions.get::<crate::Registration>() else {
                return Ok(());
            };
            if meta.accepts.is_empty() {
                return Ok(());
            }
            match request.validated_content_type() {
                Ok(Some(actual))
                    if meta
                        .accepts
                        .iter()
                        .any(|expected| media_matches(expected, actual)) =>
                {
                    Ok(())
                }
                Ok(_) => Err(ServerError::Invalid(
                    "request content type not registered in accepts".into(),
                )),
                Err(error) => Err(error),
            }
        })
    }

    async fn run_fast_prechecks(
        &self,
        request: &Request,
        on_capacity: Option<StaticOverloadReply>,
        pre_error: Option<E>,
    ) -> ControlFlow<http::Response<Body>, FastPrecheckOutcome<E, R>> {
        if let Some(error) = pre_error {
            return Continue(FastPrecheckOutcome {
                selected_env: None,
                failure: Some(Exit::Fail(error)),
            });
        }
        for hook in &self.hooks {
            let hook_request = match request.try_clone() {
                Ok(request) => request,
                Err(error) => return Break(admission_refusal(error, on_capacity)),
            };
            let exit = effect::effect! {
                run_in_context;
                context: self.context,
                program: hook(hook_request),
                environment: self.environment.clone(),
            }
            .await;
            if !matches!(exit, Exit::Success(())) {
                return Continue(FastPrecheckOutcome {
                    selected_env: None,
                    failure: Some(exit),
                });
            }
        }
        let bind_request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return Break(admission_refusal(error, on_capacity)),
        };
        let selected_env = match effect::effect! {
            run_in_context;
            context: self.context,
            program: (self.binding.resolve)(bind_request),
            environment: self.environment.clone(),
        }
        .await
        {
            Exit::Success(environment) => environment,
            Exit::Fail(error) => {
                return Continue(FastPrecheckOutcome {
                    selected_env: None,
                    failure: Some(Exit::Fail(error)),
                });
            }
            Exit::Die(defect) => {
                return Continue(FastPrecheckOutcome {
                    selected_env: None,
                    failure: Some(Exit::Die(defect)),
                });
            }
            Exit::Interrupted => {
                return Continue(FastPrecheckOutcome {
                    selected_env: None,
                    failure: Some(Exit::Interrupted),
                });
            }
            Exit::FinalizationFailed(failed) => {
                return Continue(FastPrecheckOutcome {
                    selected_env: None,
                    failure: Some(Exit::FinalizationFailed(failed)),
                });
            }
        };
        let failure = Self::validate_fast_accepts(request)
            .err()
            .map(|error| Exit::Fail((self.policy.native_error)(error)));
        Continue(FastPrecheckOutcome {
            selected_env: Some(selected_env),
            failure,
        })
    }

    async fn execute_fast_endpoint(
        &self,
        request: &Request,
        selected_env: Option<&Arc<R>>,
        direct_effect: Option<Effect<Reply<E, R>, E, R>>,
        failure: Option<Exit<(), E>>,
    ) -> ControlFlow<http::Response<Body>, Exit<Reply<E, R>, E>> {
        Continue(match failure {
            Some(Exit::Fail(error)) => Exit::Fail(error),
            Some(Exit::Die(defect)) => Exit::Die(defect),
            Some(Exit::Interrupted) => Exit::Interrupted,
            Some(Exit::FinalizationFailed(failed)) => Exit::FinalizationFailed(failed),
            Some(Exit::Success(())) | None => {
                let Some(direct_effect) = direct_effect else {
                    return Break(terminal_response(StatusCode::INTERNAL_SERVER_ERROR));
                };
                self.run_fast_effect(
                    direct_effect,
                    request,
                    selected_env.unwrap_or(&self.environment),
                    selected_env.is_some(),
                )
                .await
            }
        })
    }

    async fn render_fast_error(
        &self,
        error: E,
        endpoint_on_error: Option<&Arc<ErrorRenderer<E, R>>>,
        request: &Request,
        selected_env: Option<&Arc<R>>,
    ) -> Exit<Reply<E, R>, E> {
        let render = endpoint_on_error.unwrap_or(&self.policy.on_error);
        let effect = render(error);
        self.run_fast_effect(
            effect,
            request,
            selected_env.unwrap_or(&self.environment),
            selected_env.is_some(),
        )
        .await
    }

    fn validate_fast_produces(
        request: &Request,
        response: &mut http::Response<Body>,
    ) -> Result<(), ServerError> {
        request.with_extensions(|extensions| {
            apply_response_headers_from_extensions(extensions, response.headers_mut())
                .map_err(ServerError::OutputLimit)?;
            if let Some(actual) = response.headers().get(http::header::CONTENT_TYPE)
                && let Some(meta) = extensions.get::<crate::Registration>()
                && !meta.produces.is_empty()
                && !meta
                    .produces
                    .iter()
                    .any(|expected| media_matches(expected, actual))
            {
                return Err(ServerError::Invalid(
                    "response content type not registered in produces".into(),
                ));
            }
            Ok(())
        })
    }

    async fn finish_recovered_fast_reply(
        self: Arc<Self>,
        recovered: Exit<Reply<E, R>, E>,
        mut ctx: FastExecutionContext<E, R>,
    ) -> http::Response<Body> {
        let Exit::Success(reply) = recovered else {
            return terminal_response(StatusCode::INTERNAL_SERVER_ERROR);
        };
        match reply.try_into_immediate_native() {
            Ok((mut recovered_resp, recovered_len)) => {
                if self
                    .apply_fast_response_limits(&mut recovered_resp, recovered_len)
                    .is_err()
                {
                    return terminal_response(StatusCode::INTERNAL_SERVER_ERROR);
                }
                ctx.disconnected.armed = false;
                recovered_resp.extensions_mut().insert(FastEndpointHandled);
                recovered_resp
            }
            Err(reply) => {
                let on_error = ctx
                    .endpoint_on_error
                    .unwrap_or_else(|| Arc::clone(&self.policy.on_error));
                let selected_env = ctx
                    .selected_env
                    .unwrap_or_else(|| Arc::clone(&self.environment));
                self.dispatch_fast_deferred_reply(
                    reply,
                    ctx.request,
                    selected_env,
                    on_error,
                    &mut ctx.disconnected,
                )
                .await
            }
        }
    }

    async fn finish_immediate_fast_response(
        self: Arc<Self>,
        mut response: http::Response<Body>,
        mut known_finite_len: Option<usize>,
        mut ctx: FastExecutionContext<E, R>,
    ) -> http::Response<Body> {
        if let Err(server_err) = Self::validate_fast_produces(&ctx.request, &mut response) {
            let err = (self.policy.native_error)(server_err);
            let recovered = self
                .render_fast_error(
                    err,
                    ctx.endpoint_on_error.as_ref(),
                    &ctx.request,
                    ctx.selected_env.as_ref(),
                )
                .await;
            return self.finish_recovered_fast_reply(recovered, ctx).await;
        }
        for hook in self.response_hooks.iter() {
            let hook_request = match ctx.request.try_clone() {
                Ok(request) => request,
                Err(error) => return admission_refusal(error, ctx.on_capacity),
            };
            let hook_env = Arc::clone(ctx.selected_env.as_ref().unwrap_or(&self.environment));
            match effect::effect! {
                run_in_context;
                context: self.context,
                program: hook(hook_request, response),
                environment: hook_env,
            }
            .await
            {
                Exit::Success(next) => {
                    response = next;
                    known_finite_len = None;
                }
                Exit::Fail(error) => {
                    let recovered = self
                        .render_fast_error(
                            error,
                            ctx.endpoint_on_error.as_ref(),
                            &ctx.request,
                            ctx.selected_env.as_ref(),
                        )
                        .await;
                    return self.finish_recovered_fast_reply(recovered, ctx).await;
                }
                Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
                    return terminal_response(StatusCode::INTERNAL_SERVER_ERROR);
                }
            }
        }
        if self
            .apply_fast_response_limits(&mut response, known_finite_len)
            .is_err()
        {
            return terminal_response(StatusCode::INTERNAL_SERVER_ERROR);
        }
        ctx.disconnected.armed = false;
        response.extensions_mut().insert(FastEndpointHandled);
        response
    }

    /// Inline execution for direct unscoped endpoints on hookless servers.
    async fn dispatch_fast(
        self: Arc<Self>,
        native: http::Request<Body>,
        fast: FastDispatchPayload,
        select: impl FnOnce(crate::Captures) -> (crate::Captures, Result<Endpoint<E, R>, ServerError>),
        metadata: crate::Registration,
        captures: crate::Captures,
        resources: EndpointDispatchResources,
    ) -> http::Response<Body> {
        let FastBuiltRequest {
            request,
            mut disconnected,
            on_capacity,
        } = match self.build_fast_request(native, fast, metadata, resources) {
            Continue(built) => built,
            Break(response) => return response,
        };
        let (captures, selected) = select(captures);
        request.insert_extension(crate::route::NativeCaptures(captures));
        let (direct_effect, endpoint_on_error, pre_error) = match selected {
            Ok(endpoint) => (endpoint.direct_effect, endpoint.on_error, None),
            Err(error) => (None, None, Some((self.policy.native_error)(error))),
        };
        let FastPrecheckOutcome {
            selected_env,
            failure,
        } = match self
            .run_fast_prechecks(&request, on_capacity, pre_error)
            .await
        {
            Continue(prechecked) => prechecked,
            Break(response) => return response,
        };
        let outcome = match self
            .execute_fast_endpoint(&request, selected_env.as_ref(), direct_effect, failure)
            .await
        {
            Continue(Exit::Fail(error)) => {
                self.render_fast_error(
                    error,
                    endpoint_on_error.as_ref(),
                    &request,
                    selected_env.as_ref(),
                )
                .await
            }
            Continue(
                outcome @ (Exit::Success(_)
                | Exit::Die(_)
                | Exit::Interrupted
                | Exit::FinalizationFailed(_)),
            ) => outcome,
            Break(response) => return response,
        };
        let Exit::Success(reply) = outcome else {
            return terminal_response(StatusCode::INTERNAL_SERVER_ERROR);
        };
        match reply.try_into_immediate_native() {
            Ok((response, known_finite_len)) => {
                let ctx = FastExecutionContext {
                    request,
                    disconnected,
                    on_capacity,
                    selected_env,
                    endpoint_on_error,
                };
                self.finish_immediate_fast_response(response, known_finite_len, ctx)
                    .await
            }
            Err(reply) => {
                let on_error =
                    endpoint_on_error.unwrap_or_else(|| Arc::clone(&self.policy.on_error));
                let selected_env = selected_env.unwrap_or_else(|| Arc::clone(&self.environment));
                self.dispatch_fast_deferred_reply(
                    reply,
                    request,
                    selected_env,
                    on_error,
                    &mut disconnected,
                )
                .await
            }
        }
    }

    async fn run_fast_effect<A: Send + 'static>(
        &self,
        program: Effect<A, E, R>,
        request: &Request,
        environment: &Arc<R>,
        selected_request: bool,
    ) -> Exit<A, E> {
        let request_cancel = request.cancellation();
        if selected_request && request_cancel.is_requested() {
            let _ = environment.cancellation().request();
        }
        let request_cancelled = match request_cancel.try_cancelled() {
            Ok(wait) => wait,
            Err(error) => {
                if selected_request {
                    let _ = environment.cancellation().request();
                }
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let reactor = environment.tokio().clone();
        let run_env = Arc::clone(environment);
        let run = native_io(reactor, async {
            if selected_request {
                effect::effect! {
                    run_cancellable_in_context;
                    context: self.context,
                    program: program,
                    environment: run_env,
                }
                .await
            } else {
                effect::effect! {
                    run_in_context;
                    context: self.context,
                    program: program,
                    environment: run_env,
                }
                .await
            }
        });
        pin!(run);
        select! {
            biased;
            exit = &mut run => exit,
            () = request_cancelled => {
                if selected_request {
                    let _ = environment.cancellation().request();
                }
                run.await
            }
        }
    }

    /// Hand a non-immediate reply (streaming body, `Reply::native_owned`, WebSocket upgrade,
    /// trailers, or file) to one forked host-scope task so producers survive response commitment.
    #[allow(clippy::too_many_lines)]
    async fn dispatch_fast_deferred_reply(
        self: Arc<Self>,
        reply: Reply<E, R>,
        request: Request,
        selected_env: Arc<R>,
        on_error: Arc<ErrorRenderer<E, R>>,
        disconnected: &mut RequestDisconnect,
    ) -> http::Response<Body> {
        enum FastDeferredReceive {
            Ordinary(oneshot::Receiver<http::Response<Body>>),
            Prepared(effect::PreparedReceiver<http::Response<Body>>),
        }
        impl FastDeferredReceive {
            async fn recv(self) -> Result<http::Response<Body>, ()> {
                match self {
                    Self::Ordinary(rx) => rx.await.map_err(|_| ()),
                    Self::Prepared(rx) => rx.await.map_err(|_| ()),
                }
            }
        }
        let (handoff, receive) = if self.is_prepared() {
            let Some(controls) = self.request_controls.as_deref() else {
                return admission_refusal(MemoryError::MissingRuntimeStorage, self.overload_reply);
            };
            match controls.reserve_fast_deferred(reply) {
                Ok((owner, rx)) => (
                    FastDeferredHandoff::Prepared(owner),
                    FastDeferredReceive::Prepared(rx),
                ),
                Err((error, _)) => return admission_refusal(error, self.overload_reply),
            }
        } else {
            let (send, receive) = oneshot::channel::<http::Response<Body>>();
            (
                FastDeferredHandoff::Ordinary {
                    reply: Arc::new(Mutex::new(Some(reply))),
                    sender: Arc::new(Mutex::new(Some(send))),
                },
                FastDeferredReceive::Ordinary(receive),
            )
        };
        let owner = self.clone();
        let response_hooks = self.response_hooks.clone();
        let policy = self.policy.clone();
        let task = effect_scope! {
            storage: &self.scopes.value().storage,
            execution: &self.scopes.value().execution,
            body: move |scope| {
                let handoff = match handoff.try_clone() {
                    Ok(handoff) => handoff,
                    Err(error) => {
                        return effect_from_result! {
                            once; storage: &owner.scopes.value().storage,
                            result: Err((policy.native_error)(ServerError::Memory(error))),
                        };
                    }
                };
                let request = request.try_clone();
                let policy = policy.clone();
                let response_hooks = response_hooks.clone();
                let on_error = on_error.clone();
                let owner = owner.clone();
                let storage = match owner.scopes.value().storage.try_clone() {
                    Ok(storage) => storage,
                    Err(error) => {
                        return effect_from_result! {
                            once; storage: &owner.scopes.value().storage,
                            result: Err((policy.native_error)(ServerError::Memory(error))),
                        };
                    }
                };
                crate::endpoint::native_once_in_args(
                    Some(&storage),
                    (
                        owner,
                        handoff,
                        request,
                        scope,
                        policy,
                        response_hooks,
                        on_error,
                    ),
                    fast_deferred_reply_witness::<E, R>,
                )
            },
        };
        let fork = effect::effect_scope! {
            fork_unit_with_task_guard;
            scope: self.scope,
            program: effect_uninterruptible! { storage: &self.scopes.value().storage, program: task, },
            owner: (),
            guard: (),
        };
        let admitted = effect::effect! {
            run_in_context;
            context: self.context,
            program: fork,
            environment: selected_env,
        }
        .await;
        if !matches!(admitted, Exit::Success(_)) {
            return terminal_response(StatusCode::SERVICE_UNAVAILABLE);
        }
        match receive.recv().await {
            Ok(mut response) => {
                #[cfg(feature = "websocket")]
                if let Some(pending) = response
                    .extensions_mut()
                    .remove::<PendingUpgradeExtension>()
                {
                    match pending
                        .0
                        .and_then(crate::websocket::PendingUpgrade::activate)
                    {
                        Ok(()) => {}
                        Err(error) => return admission_refusal(error, self.overload_reply),
                    }
                }
                disconnected.armed = false;
                response.extensions_mut().insert(FastEndpointHandled);
                response
            }
            Err(()) => terminal_response(StatusCode::INTERNAL_SERVER_ERROR),
        }
    }

    /// Admit managed request work before returning its native response observer.
    #[allow(clippy::too_many_lines)]
    async fn dispatch(
        self: Arc<Self>,
        mut native: http::Request<Body>,
        select: impl FnOnce(crate::Captures) -> (crate::Captures, Result<Endpoint<E, R>, ServerError>),
        metadata: crate::Registration,
        captures: crate::Captures,
        mut resources: EndpointDispatchResources,
    ) -> http::Response<Body> {
        if let Some(slot) = native.extensions_mut().remove::<FastDispatchSlot>() {
            match slot.take() {
                Ok(Some(fast)) => {
                    return self
                        .dispatch_fast(native, fast, select, metadata, captures, resources)
                        .await;
                }
                Ok(None) => {}
                Err(error) => return admission_refusal(error, resources.on_capacity),
            }
        }
        let InnerDispatch {
            slot,
            output,
            receive,
            publications,
            request,
            mut disconnected,
        } = match self.prepare_dispatch(native, &mut resources) {
            Continue(prepared) => prepared,
            Break(response) => return response,
        };
        let refuse = |error| {
            route_admission_refusal(
                slot.as_ref().map(|slot| &slot.output),
                error,
                resources.on_capacity,
            )
        };
        let (captures, selected) = select(captures);
        let endpoint = match selected {
            Ok(endpoint) => endpoint,
            Err(error) => {
                let map = self.policy.native_error.clone();
                endpoint! {
                    effect: effect_from_result! { once; result: Err(map(error)), },
                }
            }
        };
        if let Err(error) =
            classify_endpoint_request(&request, metadata, captures, self.is_prepared())
        {
            return refuse(error);
        }
        let owner = self.clone();
        let request_for_work = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return refuse(error),
        };
        let work_slot = match slot.as_ref().map(NativeSlotOwner::try_clone).transpose() {
            Ok(slot) => slot,
            Err(error) => return refuse(error),
        };
        let program = crate::endpoint::native_once_in_args(
            Some(&self.scopes.value().storage),
            (
                owner,
                request_for_work,
                endpoint,
                output,
                work_slot,
                publications,
            ),
            execute_endpoint_witness::<E, R>,
        );
        let context = slot
            .as_ref()
            .map_or_else(|| self.context.clone(), |slot| slot.context.clone());
        let scope = slot
            .as_ref()
            .map_or_else(|| self.scope.try_clone(), |slot| slot.scope.try_clone());
        let scope = match scope {
            Ok(scope) => scope,
            Err(error) => return refuse(error),
        };
        let admitted = effect::effect! {
            run_in_context;
            context: context,
            program: effect::effect_scope! { fork; scope: scope, program: program, },
            environment: self.environment.clone(),
        }
        .await;
        match admitted {
            Exit::Success(fiber) => {
                if let Some(slot) = &slot {
                    slot.inner.replace(fiber);
                }
            }
            Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
                return terminal_response(StatusCode::SERVICE_UNAVAILABLE);
            }
        }
        match receive.await {
            Ok(response) => {
                disconnected.armed = false;
                response
            }
            Err(()) => terminal_response(StatusCode::INTERNAL_SERVER_ERROR),
        }
    }
    /// Resolve selected R, await one request-owned scope, then invoke terminal observers once.
    fn selection_failure_endpoint(
        failure: Exit<(), E>,
        storage: &effect::EffectConstruction<R, E>,
    ) -> Endpoint<E, R> {
        endpoint! {
            effect: crate::endpoint::native_once_in(Some(storage), move |_, _| async move {
            match failure {
                Exit::Success(()) => Exit::Die(Defect::new("invalid selection failure")),
                Exit::Fail(error) => Exit::Fail(error),
                Exit::Die(defect) => Exit::Die(defect),
                Exit::Interrupted => Exit::Interrupted,
                Exit::FinalizationFailed(failure) => Exit::FinalizationFailed(failure),
            }
        }), }
    }

    async fn ordinary_classification_context(
        &self,
        request: &Request,
        slot: &NativeSlotOwner<E, R>,
        classification_publication: Option<ClassificationPublication<E, R>>,
    ) -> Exit<NativeContext, E> {
        let Some(classification) = classification_publication else {
            return Exit::Die(Defect::static_message(
                "native classification publication missing",
            ));
        };
        classification.publish(match request.try_clone() {
            Ok(request) => request,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        });
        let gate = match slot.selection_start.take() {
            Ok(gate) => gate,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        Exit::Success(match gate {
            Some(gate) => match gate.await {
                Ok(context) => context,
                Err(()) => return Exit::Interrupted,
            },
            None => {
                return Exit::Die(Defect::static_message(
                    "native request selection already started",
                ));
            }
        })
    }

    async fn ordinary_selected_context(
        &self,
        request: &Request,
        slot: &NativeSlotOwner<E, R>,
        selection_publication: &mut Option<SelectionPublication<E, R>>,
        selected: &Arc<R>,
        selected_request: bool,
    ) -> Exit<NativeContext, E> {
        let Some(publication) = selection_publication.take() else {
            return Exit::Die(Defect::static_message(
                "native selection publication missing",
            ));
        };
        publication.publish(NativeSelection {
            request: match request.try_clone() {
                Ok(request) => request,
                Err(error) => {
                    return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                }
            },
            environment: selected.clone(),
            selected: selected_request,
        });
        let start = match slot.start.take() {
            Ok(start) => start,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        Exit::Success(match start {
            Some(start) => match start.await {
                Ok(context) => context,
                Err(()) => return Exit::Interrupted,
            },
            None => {
                return Exit::Die(Defect::static_message(
                    "native request continuation already started",
                ));
            }
        })
    }

    fn ordinary_endpoint_reply(
        child_scopes: &effect::memory::SharedFrameValue<HostScopes<E, R>>,
        captures: OrdinaryEndpointReply<E, R>,
    ) -> Effect<(), E, R> {
        let OrdinaryEndpointReply {
            endpoint_request,
            policy,
            output,
            state,
            input_error,
            endpoint_body,
        } = captures;
        let reply_scopes = match child_scopes.try_clone() {
            Ok(scopes) => scopes,
            Err(error) => {
                return effect_from_result! { once; storage: &child_scopes.value().storage, result: Err((policy.native_error)(ServerError::Memory(error))), };
            }
        };
        effect_scope! {
        storage: &child_scopes.value().storage, execution: &child_scopes.value().execution,
        body: move |endpoint_scope| {
                        let storage = &reply_scopes.value().storage;
                        let delivery_scope = match endpoint_scope.try_clone() { Ok(scope) => scope, Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                        let delivery_output = match output.try_clone() { Ok(output) => output, Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                        let delivery_state = match state.try_clone() { Ok(state) => state, Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                        let delivery_storage = match storage.try_clone() { Ok(storage) => Some(storage), Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                        let continuation = match reply_continuation(ReplyDelivery {
                            request: match endpoint_request.try_clone() { Ok(request) => request, Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } }, scope: delivery_scope,
                            policy: policy.clone(), output: delivery_output, state: delivery_state, storage: delivery_storage,
                        }) {
                            Ok(continuation) => continuation,
                            Err(error) => {
                                let error = (policy.native_error)(ServerError::Memory(error));
                                return effect_from_result! { once; storage: storage, result: Err(error), };
                            }
                        };
                        let accepts = endpoint_request.with_extensions(|extensions| {
                            extensions
                                .get::<crate::Registration>()
                                .map_or_default(|metadata| metadata.accepts.clone())
                        });
                        if !accepts.is_empty() {
                            let actual = endpoint_request.validated_content_type();
                            let checked = match actual {
                                Ok(Some(actual)) => accepts
                                    .iter()
                                    .any(|expected| media_matches(expected, actual)),
                                Ok(None) => false,
                                Err(error) => return effect_from_result! { once; storage: storage, result: Err(input_error(error)), },
                            };
                            if !checked {
                                return effect_from_result! {
                                    once; storage: storage, result: Err(input_error(ServerError::Invalid(
                                        "request content type not registered in accepts".into(),
                                    ))),
                                };
                            }
                        }
                        effect! {
                            bind; storage: storage,
                            program: endpoint_body.program(endpoint_scope, Some(storage), &policy.native_error),
                            body: move |reply| continuation.invoke(reply),
                        }
                    },
        }
    }

    fn ordinary_request_work(&self, captures: OrdinaryRequestWork<E, R>) -> Effect<(), E, R> {
        let OrdinaryRequestWork {
            boundary_request,
            native_output,
            policy,
            body_state,
            endpoint_body,
            child_scopes,
            on_error,
            middleware,
            endpoint_middleware,
        } = captures;
        effect_scope! {
        storage: &self.scopes.value().storage, execution: &self.scopes.value().execution,
        body: move |scope| {
                    let storage = &child_scopes.value().storage;
                    let request = match boundary_request.try_clone() { Ok(request) => request, Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                    let output = match native_output.try_clone() { Ok(output) => output, Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                    let policy = policy.clone();
                    let state = match body_state.try_clone() { Ok(state) => state, Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                    let response_scope = scope;
                    let response_request = match request.try_clone() { Ok(request) => request, Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                    let response_output = match output.try_clone() { Ok(output) => output, Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                    let response_policy = policy.clone();
                    let response_state = match state.try_clone() { Ok(state) => state, Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                    let response_storage = match storage.try_clone() { Ok(storage) => Some(storage), Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                    let continuation = match reply_continuation(ReplyDelivery {
                        request: response_request, scope: response_scope, policy: response_policy,
                        output: response_output, state: response_state, storage: response_storage,
                    }) {
                        Ok(continuation) => continuation,
                        Err(error) => {
                            let error = (policy.native_error)(ServerError::Memory(error));
                            return effect_from_result! { once; storage: storage, result: Err(error), };
                        }
                    };
                    request.insert_extension(continuation.downgrade());
                    // A downstream endpoint scope closes before outer after/on-exit stages.
                    // Its reply still awaits native delivery within this same scope.
                    let endpoint_request = match request.try_clone() { Ok(request) => request, Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                    let recovery_output = match output.try_clone() { Ok(output) => output, Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                    let endpoint_body = match endpoint_body.try_clone() { Ok(body) => body, Err(error) => return effect_from_result! { once; storage: storage, result: Err((policy.native_error)(ServerError::Memory(error))), } };
                    let input_error = policy.native_error.clone();
                    let pipeline_error = policy.native_error.clone();
                    let pipeline_run = match &output {
                        InnerOutput::Ordinary(_) => None,
                        InnerOutput::Prepared(producer) => producer.take_pipeline(),
                    };
                    let reply = Self::ordinary_endpoint_reply(&child_scopes, OrdinaryEndpointReply { endpoint_request, policy, output, state, input_error, endpoint_body });
                    let on_error = on_error.clone();
                    let program = match middleware.apply(&endpoint_middleware, request, reply, pipeline_run) {
                        Ok(program) => program,
                        Err(error) => {
                            let error = pipeline_error(ServerError::Memory(error));
                            effect_from_result! { once; storage: storage, result: Err(error), }
                        }
                    };
                    effect_recover! {
                        program: program, recover: move |error| {
                        if recovery_output.is_none()
                        {
                            return effect_from_result! { once; result: Err(error), };
                        }
                        let continuation = continuation.clone();
                        effect! {
                            bind;
                            program: on_error(error),
                            body: move |reply| continuation.invoke(reply),
                        }
                    }, }
                },
        }
    }

    fn ordinary_completion_program(
        &self,
        captures: OrdinaryCompletionWork<E, R>,
    ) -> Effect<(), E, R> {
        let OrdinaryCompletionWork {
            work,
            policy,
            final_state,
            observation_request,
            completion_output,
            outer_owned,
        } = captures;

        crate::endpoint::native_once_in_args(
            Some(&self.scopes.value().storage),
            (
                work,
                policy,
                final_state,
                observation_request,
                completion_output,
                outer_owned,
            ),
            ordinary_completion_witness::<E, R>,
        )
    }

    fn build_ordinary_completion(
        &self,
        request: &Request,
        output: &InnerOutput<E, R>,
        endpoint: &mut Endpoint<E, R>,
        endpoint_body: NativeEndpointBody<E, R>,
        outer_owned: bool,
    ) -> Exit<Effect<(), E, R>, E> {
        let on_error = endpoint
            .on_error
            .clone()
            .unwrap_or_else(|| self.policy.on_error.clone());
        let policy = self.policy.clone();
        let body_state = match output {
            InnerOutput::Ordinary(_) => BodySignalState::Ordinary(Arc::new(Mutex::new(None))),
            InnerOutput::Prepared(producer) => match producer.body_state() {
                Ok(state) => BodySignalState::PreparedInner(state),
                Err(error) => {
                    return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                }
            },
        };
        let final_state = match body_state.try_clone() {
            Ok(state) => state,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let boundary_request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let middleware = self.middleware.clone();
        let endpoint_middleware = std::mem::replace(&mut endpoint.pipeline, pipeline! {});
        let native_output = match output.try_clone() {
            Ok(output) => output,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let child_scopes = match self.scopes.try_clone() {
            Ok(scopes) => scopes,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let work = self.ordinary_request_work(OrdinaryRequestWork {
            boundary_request,
            native_output,
            policy,
            body_state,
            endpoint_body,
            child_scopes,
            on_error,
            middleware,
            endpoint_middleware,
        });
        let policy = self.policy.clone();
        let observation_request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let completion_output = match output.try_clone() {
            Ok(output) => output,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let complete = self.ordinary_completion_program(OrdinaryCompletionWork {
            work,
            policy,
            final_state,
            observation_request,
            completion_output,
            outer_owned,
        });
        Exit::Success(complete)
    }

    fn ordinary_endpoint_body(
        endpoint: &Endpoint<E, R>,
        slot: Option<&NativeSlotOwner<E, R>>,
        selected_request: bool,
    ) -> Result<NativeEndpointBody<E, R>, MemoryError> {
        if selected_request
            && let Some(slot) = slot
            && slot
                .output
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .admission
                .is_some()
        {
            Ok(NativeEndpointBody::Prepared(slot.output.try_clone()?))
        } else {
            Ok(NativeEndpointBody::Registered(endpoint.body.clone()))
        }
    }

    fn decorate_ordinary_completion(
        &self,
        request: &Request,
        mut complete: Effect<(), E, R>,
        outer_owned: bool,
    ) -> Exit<Effect<(), E, R>, E> {
        if !outer_owned {
            for decorate in self.decorators.iter().rev() {
                complete = decorate(
                    match request.try_clone() {
                        Ok(request) => request,
                        Err(error) => {
                            return Exit::Fail((self.policy.native_error)(ServerError::Memory(
                                error,
                            )));
                        }
                    },
                    complete,
                );
            }
        }
        Exit::Success(complete)
    }

    async fn run_ordinary_completion(
        &self,
        selected: Arc<R>,
        context: &NativeContext,
        complete: Effect<(), E, R>,
        cancellation: &Cancellation,
        request_cancellation: &Cancellation,
        selected_request: bool,
    ) -> Exit<(), E> {
        let request_cancelled = match request_cancellation.try_cancelled() {
            Ok(wait) => wait,
            Err(error) => {
                if selected_request {
                    let _ = cancellation.request();
                }
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let reactor = selected.tokio().clone();
        let run = native_io(reactor, async {
            if selected_request {
                effect::effect! {
                    run_cancellable_in_context;
                    context: context,
                    program: complete,
                    environment: selected,
                }
                .await
            } else {
                effect::effect! { run_in_context; context: context, program: complete, environment: selected, }.await
            }
        });
        pin!(run);
        select! {
            exit = &mut run => exit,
            () = request_cancelled => {
                if selected_request {
                    let _ = cancellation.request();
                }
                run.await
            }
        }
    }

    fn retain_execution_cancellation(
        &self,
        cancellation: &Cancellation,
    ) -> Result<Cancellation, E> {
        cancellation
            .try_clone()
            .map_err(|error| (self.policy.native_error)(ServerError::Memory(error)))
    }

    async fn execute(
        &self,
        mut request: Request,
        endpoint: Endpoint<E, R>,
        output: InnerOutput<E, R>,
        context: NativeContext,
        slot: Option<NativeSlotOwner<E, R>>,
        publications: Option<DispatchPublications<E, R>>,
    ) -> Exit<(), E> {
        // Classification is known before starting the root-R outer decorator. The endpoint
        // waits for its context so authentication SQL and resolution inherit request tracing.
        let (classification_publication, mut selection_publication) = match publications {
            Some((classification, selection)) => (Some(classification), Some(selection)),
            None => (None, None),
        };
        let context = if let Some(slot) = &slot {
            match self
                .ordinary_classification_context(&request, slot, classification_publication)
                .await
                .into_failure()
            {
                Ok(context) => context,
                Err(failure) => return failure,
            }
        } else {
            context
        };
        // Pre-selection failures enter the same request policy/observer path using the
        // original services; they never recursively invoke a failing error renderer.
        let mut selection_failure = None;
        let (selected, selected_request) = match self
            .native_selection_environment(
                &mut request,
                &mut None,
                &mut selection_failure,
                None,
                (&context, &self.environment),
            )
            .await
            .into_failure()
        {
            Ok(selected) => selected,
            Err(failure) => return failure,
        };
        let mut endpoint = 'selected_endpoint: {
            let Some(failure) = selection_failure else {
                break 'selected_endpoint endpoint;
            };
            Self::selection_failure_endpoint(failure, &self.scopes.value().storage)
        };
        let endpoint_body =
            match Self::ordinary_endpoint_body(&endpoint, slot.as_ref(), selected_request) {
                Ok(body) => body,
                Err(error) => {
                    return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
                }
            };
        let context = if let Some(slot) = &slot {
            match self
                .ordinary_selected_context(
                    &request,
                    slot,
                    &mut selection_publication,
                    &selected,
                    selected_request,
                )
                .await
                .into_failure()
            {
                Ok(context) => context,
                Err(failure) => return failure,
            }
        } else {
            context
        };
        let cancellation = match self.retain_execution_cancellation(selected.cancellation()) {
            Ok(token) => token,
            Err(error) => return Exit::Fail(error),
        };
        let request_cancellation = match self.retain_execution_cancellation(request.cancellation())
        {
            Ok(token) => token,
            Err(error) => return Exit::Fail(error),
        };
        let outer_owned = slot.is_some();
        let complete = match self
            .build_ordinary_completion(&request, &output, &mut endpoint, endpoint_body, outer_owned)
            .into_failure()
        {
            Ok(complete) => complete,
            Err(failure) => return failure,
        };
        let complete = match self
            .decorate_ordinary_completion(&request, complete, outer_owned)
            .into_failure()
        {
            Ok(complete) => complete,
            Err(failure) => return failure,
        };
        self.run_ordinary_completion(
            selected,
            &context,
            complete,
            &cancellation,
            &request_cancellation,
            selected_request,
        )
        .await
    }
}
/// Prepare one typed early/native error without recursively rendering a handler failure.
async fn native_error_reply<E: Send + 'static, R: Send + Sync + 'static>(
    error: E,
    request: Request,
    scope: Scope<E>,
    policy: &ServerPolicy<E, R>,
    context: &NativeContext,
    env: Arc<R>,
    body: (
        Option<crate::prepared_body_completion::ReplyBodyVacancy<E>>,
        bool,
    ),
) -> Exit<crate::reply::PreparedReply<E, R>, E> {
    let (body, body_required) = body;
    let body_admission = match body {
        Some(body) => Some(body.publish(match request.cancellation().try_clone() {
            Ok(token) => token,
            Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))),
        })),
        None if body_required => return Exit::Fail(error),
        None => None,
    };
    match effect::effect! {
        run_in_context;
        context: context,
        program: effect_uninterruptible! { program: (policy.on_error)(error), },
        environment: env.clone(),
    }
        .await
    {
        Exit::Success(reply) => {
            effect::effect! {
                run_in_context;
                context: context,
                program: effect_uninterruptible! {
                    program: reply
                    .prepare(request, scope, policy.body, policy.native_error.clone(), body_admission, None), },
                environment: env,
            }
                .await
        }
        Exit::Fail(error) => Exit::Fail(error),
        Exit::Die(defect) => Exit::Die(defect),
        Exit::Interrupted => Exit::Interrupted,
        Exit::FinalizationFailed(failed) => Exit::FinalizationFailed(failed),
    }
}
fn apply_response_headers_from_extensions(
    extensions: &http::Extensions,
    target: &mut http::HeaderMap,
) -> Result<(), crate::OutputLimit> {
    if let Some(headers) = extensions.get::<ResponseHeaders>() {
        for (name, value) in headers
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .iter()
        {
            target
                .try_insert(name.clone(), value.clone())
                .map_err(|_| crate::OutputLimit::HeadFields)?;
        }
    }
    Ok(())
}

fn apply_request_response_headers(
    request: &Request,
    target: &mut http::HeaderMap,
) -> Result<(), crate::OutputLimit> {
    request.with_extensions(|extensions| apply_response_headers_from_extensions(extensions, target))
}

fn record_native_delivery<E: Send + 'static, R: Send + Sync + 'static>(
    exit: &mut Exit<(), E>,
    response_request: &Request,
    final_state: &BodySignalState<E, R>,
    policy: &ServerPolicy<E, R>,
) {
    if final_state.is_none() && !matches!(exit, Exit::Success(())) {
        let delivery_error = response_request.with_extensions(|extensions| {
            match extensions
                .get::<OuterDelivery>()
                .map(|delivery| &delivery.0)
            {
                Some(Ok(delivery)) => {
                    delivery.fail();
                    None
                }
                Some(Err(error)) => Some(*error),
                None => None,
            }
        });
        if let Some(error) = delivery_error {
            *exit = combine_completion(
                std::mem::replace(exit, Exit::Success(())),
                Exit::Fail((policy.native_error)(ServerError::Memory(error))),
            );
        }
    }
    let abandoned = response_request.with_extensions(|extensions| {
        extensions
            .get::<EndpointDelivery>()
            .map(|delivery| {
                delivery
                    .0
                    .as_ref()
                    .map(|signal| {
                        matches!(
                            signal.outcome(),
                            BodyOutcome::Disconnected | BodyOutcome::Failed
                        )
                    })
                    .map_err(|error| *error)
            })
            .transpose()
    });
    match abandoned {
        Ok(Some(true)) => {
            let _ = response_request.cancellation().request();
        }
        Err(error) => {
            *exit = combine_completion(
                std::mem::replace(exit, Exit::Success(())),
                Exit::Fail((policy.native_error)(ServerError::Memory(error))),
            );
        }
        Ok(Some(false) | None) => {}
    }
}

/// Deliverable ordinary endpoint reply work, including body state and native sender.
struct OrdinaryEndpointReply<E: Send + 'static, R: Send + Sync + 'static> {
    /// Request metadata given to the endpoint and its reply consumer.
    endpoint_request: Request,
    /// Selected response and cleanup policy.
    policy: ServerPolicy<E, R>,
    /// Native output owner receiving the completed response.
    output: InnerOutput<E, R>,
    /// Shared body signal observed by response completion logic.
    state: BodySignalState<E, R>,
    /// Application mapping for native request and response errors.
    input_error: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    /// Selected endpoint program factory or retained prepared body.
    endpoint_body: NativeEndpointBody<E, R>,
}

/// Inputs retained while building ordinary request and endpoint execution.
struct OrdinaryRequestWork<E: Send + 'static, R: Send + Sync + 'static> {
    /// Request snapshot at the outer server boundary.
    boundary_request: Request,
    /// Inner response handoff owned by native dispatch.
    native_output: InnerOutput<E, R>,
    /// Scope and response policy used by request work.
    policy: ServerPolicy<E, R>,
    /// Body completion ownership shared with response observation.
    body_state: BodySignalState<E, R>,
    /// Selected endpoint program factory or prepared body owner.
    endpoint_body: NativeEndpointBody<E, R>,
    /// Retained authority for admitting child request scopes.
    child_scopes: effect::memory::SharedFrameValue<HostScopes<E, R>>,
    /// Mapper from a typed application error to a reply.
    on_error: Arc<ErrorRenderer<E, R>>,
    /// Ordered request pipeline used by outer processing.
    middleware: Pipeline<E, R>,
    /// Ordered pipeline applied to matched endpoint work.
    endpoint_middleware: Pipeline<E, R>,
}

/// Scope driver and state needed to observe ordinary request completion.
struct OrdinaryCompletionWork<E: Send + 'static, R: Send + Sync + 'static> {
    /// Program to run before terminal body observation.
    work: Effect<(), E, R>,
    /// Terminal policy selected by the request boundary.
    policy: ServerPolicy<E, R>,
    /// Shared body completion state read at settlement.
    final_state: BodySignalState<E, R>,
    /// Request metadata supplied to terminal observers.
    observation_request: Request,
    /// Inner output owner retained until observation finishes.
    completion_output: InnerOutput<E, R>,
    /// Whether outer execution already owns terminal observation.
    outer_owned: bool,
}

/// Publication channels and scope slot held while native routing decides a request.
struct NativeRouterBridge<E: Send + 'static, R: Send + Sync + 'static> {
    /// Receiver for the chosen request and environment.
    selected: SelectionReceiver<E, R>,
    /// Receiver for the request after native classification.
    classification: ClassificationReceiver<E, R>,
    /// Publisher of the context that releases final execution.
    start: NativeContextSender<E, R>,
    /// Publisher of the context that releases environment selection.
    selection_start: NativeContextSender<E, R>,
    /// Retained scope bridge installed during native routing.
    slot: NativeSlotOwner<E, R>,
}

/// Request owner, selection channels, and routing outcome entering native completion.
struct NativeSelectionWork<E: Send + 'static, R: Send + Sync + 'static> {
    /// Request metadata used before final environment selection.
    request: Request,
    /// Response already produced by the outer routing stage.
    ready: Option<http::Response<Body>>,
    /// Driver retained when a routed response still needs to be observed.
    routed: Option<effect::Fiber<http::Response<Body>, E>>,
    /// Primary exit preserved for terminal response and cleanup processing.
    failure: Option<Exit<(), E>>,
    /// Capacity refusal recorded before response commitment.
    capacity: Option<MemoryError>,
    /// Outer request scope retaining the routed driver.
    scope: Scope<E>,
    /// Shared native response handoff state.
    output: NativeOutput<E, R>,
    /// Retained native slot for route and endpoint coordination.
    slot: NativeSlotOwner<E, R>,
    /// Receiver publishing the selected request and environment.
    selected: SelectionReceiver<E, R>,
    /// Sender releasing final execution in its selected context.
    start: NativeContextSender<E, R>,
    /// Sender releasing the earlier environment-selection stage.
    selection_start: NativeContextSender<E, R>,
    /// Whether native routing matched the request to an endpoint.
    matched: bool,
}

/// Publishers and observers used to order native classification and environment selection.
struct NativeRouteWatches<E: Send + 'static, R: Send + Sync + 'static> {
    /// Publisher of the selected request and environment.
    selection: SelectionSender<E, R>,
    /// Observer waiting for the selected request and environment.
    selected: SelectionReceiver<E, R>,
    /// Publisher of the matched request before environment resolution.
    classified: ClassificationSender<E, R>,
    /// Observer waiting for the matched request snapshot.
    classification: ClassificationReceiver<E, R>,
}

/// One-shot native context gates for the selection and final execution stages.
struct NativeRouteGates<E: Send + 'static, R: Send + Sync + 'static> {
    /// Sender of the final execution context.
    start: NativeContextSender<E, R>,
    /// Gate consumed by the native endpoint driver.
    gate: NativeContextGate<E, R>,
    /// Sender of the earlier selection context.
    selection_start: NativeContextSender<E, R>,
    /// Gate consumed before authentication and environment selection.
    selection_gate: NativeContextGate<E, R>,
}

/// Mutable request and outcome slots updated by the outer routing phase.
struct NativeRoutingProgress<'a, E: Send + 'static> {
    /// Current request snapshot supplied to outer hooks.
    request: &'a mut Request,
    /// Native request owner moved into route matching when present.
    routing: &'a mut Option<crate::RoutingRequest>,
    /// Primary routing exit retained for terminal rendering.
    failure: &'a mut Option<Exit<(), E>>,
    /// Capacity refusal retained separately from typed application failure.
    capacity: &'a mut Option<MemoryError>,
    /// Response returned immediately by the routing stage when available.
    ready: &'a mut Option<http::Response<Body>>,
}

/// Native routing and context handoff owners that may already have been consumed.
struct NativeSelectionChannels<E: Send + 'static, R: Send + Sync + 'static> {
    /// Optional retained routing slot still available for transfer.
    slot: Option<NativeSlotOwner<E, R>>,
    /// Optional observer for the final selected environment.
    selected: Option<SelectionReceiver<E, R>>,
    /// Optional context sender for endpoint execution.
    start: Option<NativeContextSender<E, R>>,
    /// Optional context sender for environment selection.
    selection_start: Option<NativeContextSender<E, R>>,
}

/// Retained request state and policies transferred to the native completion program.
struct NativeCompletionCaptures<E: Send + 'static, R: Send + Sync + 'static> {
    /// Body signal shared with the response publication path.
    body_state: BodySignalState<E, R>,
    /// Body signal used for terminal outcome observation.
    final_state: BodySignalState<E, R>,
    /// Request metadata given to response decoration.
    response_request: Request,
    /// Request snapshot retained during response rendering.
    response_input: Request,
    /// Typed rendering and terminal observation policy.
    policy: ServerPolicy<E, R>,
    /// Optional response hooks retained until decoration.
    hooks: Option<Arc<[ResponseHook<E, R>]>>,
    /// Native output state borrowed by the observer path.
    observation_output: NativeOutput<E, R>,
    /// Native output state retained for terminal cleanup.
    terminal_output: NativeOutput<E, R>,
    /// Scope closed after body and endpoint activity settle.
    close_scope: Scope<E>,
    /// Optional inner endpoint driver joined before terminal observation.
    inner: Option<NativeInnerDriver<E, R>>,
    /// Native response observation bounds, when installed.
    response_limits: Option<crate::PreparedResponseLimits>,
}

/// Exclusive native routing result slots carried into completion selection.
struct NativeSelectionOutcomes<E: Send + 'static> {
    /// Response ready to publish without driving a routed task.
    ready: Option<http::Response<Body>>,
    /// Driver that may deliver a response when joined.
    routed: Option<effect::Fiber<http::Response<Body>, E>>,
    /// Primary exit retained even if terminal rendering must follow.
    failure: Option<Exit<(), E>>,
    /// Capacity refusal retained for overload rendering.
    capacity: Option<MemoryError>,
}

type NativeCompletionProgram<E, R> = (Effect<(), E, R>, NativeOutput<E, R>);

/// Prepared cleanup aggregation and observer availability for selected request work.
struct NativeSelectionCleanup<E: Send + 'static> {
    /// Prepared accumulator receiving completion and cleanup exits.
    prepared_completion: Option<effect::PreparedCleanupAccumulator<(), E>>,
    /// Whether this request selected prepared cleanup backing.
    has_prepared_cleanup: bool,
    /// Whether terminal observation has preadmitted backing.
    has_prepared_observers: bool,
}

async fn join_native_endpoint<E: Send + 'static, R: Send + Sync + 'static>(
    exit: &mut Exit<(), E>,
    inner: Option<&NativeInnerDriver<E, R>>,
    observation_output: &NativeOutput<E, R>,
    capacity: Option<MemoryError>,
    policy: &ServerPolicy<E, R>,
    execution: (&NativeContext, &Arc<R>),
) -> Exit<NativeSelectionCleanup<E>, E> {
    let (decorated, environment) = execution;
    let endpoint = inner.and_then(NativeInnerDriver::take);
    let cleanup = observation_output
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .cleanup[0]
        .take();
    let has_prepared_cleanup = cleanup.is_some();
    let has_prepared_observers = matches!(observation_output, NativeOutput::Prepared(_));
    let mut prepared_completion = None;
    if let Some(error) = capacity {
        let Some(rest) = cleanup else {
            return Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into());
        };
        let mut completion = effect::PreparedCleanupAccumulator::from_reserved(
            Exit::Fail((policy.native_error)(ServerError::Memory(error))),
            rest,
        );
        if let Some(endpoint) = endpoint {
            let endpoint = effect::effect! {
                            run_in_context;
                            context: decorated,
                            program: effect_uninterruptible! { program: effect::effect_scope! { join; fiber: endpoint, }, },
                            environment: environment.clone(),
                        }.await;
            completion.append_cleanup(endpoint);
        }
        completion.append_cleanup(std::mem::replace(exit, Exit::Success(())));
        prepared_completion = Some(completion);
        *exit = Exit::Success(());
    } else if let Some(endpoint) = endpoint {
        let endpoint = effect::effect! {
                        run_in_context;
                        context: decorated,
                        program: effect_uninterruptible! { program: effect::effect_scope! { join; fiber: endpoint, }, },
                        environment: environment.clone(),
                    }
                        .await;
        if let Some(rest) = cleanup {
            let mut completion = effect::PreparedCleanupAccumulator::from_reserved(endpoint, rest);
            completion.append_cleanup(std::mem::replace(exit, Exit::Success(())));
            prepared_completion = Some(completion);
            *exit = Exit::Success(());
        } else {
            *exit = combine_completion(endpoint, std::mem::replace(exit, Exit::Success(())));
        }
    } else if let Some(rest) = cleanup {
        prepared_completion = Some(effect::PreparedCleanupAccumulator::from_reserved(
            std::mem::replace(exit, Exit::Success(())),
            rest,
        ));
        *exit = Exit::Success(());
    }
    Exit::Success(NativeSelectionCleanup {
        prepared_completion,
        has_prepared_cleanup,
        has_prepared_observers,
    })
}

fn native_observer_effects<E: Send + 'static, R: Send + Sync + 'static>(
    completion: &RequestCompletion<E>,
    has_prepared_observers: bool,
    observation_output: &NativeOutput<E, R>,
    policy: &ServerPolicy<E, R>,
    response_request: &Request,
    environment: &Arc<R>,
) -> Result<ObserverEffects<E, R>, Option<crate::prepared_observers::ObserverBatch<E, R>>> {
    Ok(if has_prepared_observers {
        let batch = observation_output
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .observers
            .take();
        let Some(mut batch) = batch else {
            return Err(None);
        };
        if batch.capacity() != policy.observers.len() {
            return Err(Some(batch));
        }
        for observe in policy.observers.iter() {
            let observation = observe(environment, response_request, completion);
            if let Err(observation) = batch.push(observation) {
                drop(observation);
                return Err(Some(batch));
            }
        }
        ObserverEffects::Prepared(batch)
    } else {
        ObserverEffects::Ordinary(
            policy
                .observers
                .iter()
                .map(|observe| observe(environment, response_request, completion))
                .collect::<Vec<_>>()
                .into_iter(),
        )
    })
}

async fn settle_native_observers<E: Send + 'static, R: Send + Sync + 'static>(
    exit: Exit<(), E>,
    spare: Option<effect::CleanupFailures<E>>,
    has_prepared_cleanup: bool,
    observations: ObserverEffects<E, R>,
    execution: (&NativeContext, &Arc<R>),
) -> Exit<(), E> {
    let (decorated, environment) = execution;
    let mut exit = exit;
    let mut prepared_completion = if has_prepared_cleanup {
        match effect::PreparedCleanupAccumulator::rejoin(exit, spare) {
            Ok(completion) => {
                exit = Exit::Success(());
                Some(completion)
            }
            Err((original, _)) => return original,
        }
    } else {
        None
    };
    for observation in observations {
        let observed = effect::effect! {
            run_in_context;
            context: decorated,
            program: effect_uninterruptible! { program: observation, },
            environment: environment.clone(),
        }
        .await;
        if let Some(completion) = &mut prepared_completion {
            completion.append_cleanup(observed);
        } else {
            exit = combine_completion(exit, observed);
        }
    }
    let Some(completion) = prepared_completion else {
        return exit;
    };
    completion.finish()
}

async fn observe_native_completion<E: Send + 'static, R: Send + Sync + 'static>(
    mut exit: Exit<(), E>,
    cleanup: NativeSelectionCleanup<E>,
    final_state: &BodySignalState<E, R>,
    observation: (&NativeOutput<E, R>, &ServerPolicy<E, R>, &Request),
    execution: (&NativeContext, &Arc<R>),
) -> Exit<(), E> {
    let NativeSelectionCleanup {
        prepared_completion,
        has_prepared_cleanup,
        has_prepared_observers,
    } = cleanup;
    let (observation_output, policy, response_request) = observation;
    let (decorated, environment) = execution;
    let body = final_state.outcome();
    let (exit, spare) = prepared_completion.map_or_else(
        || (std::mem::replace(&mut exit, Exit::Success(())), None),
        effect::PreparedCleanupAccumulator::into_parts,
    );
    let completion = RequestCompletion {
        exit,
        body,
        committed: observation_output
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .sender
            .is_none(),
    };
    let observations = match native_observer_effects(
        &completion,
        has_prepared_observers,
        observation_output,
        policy,
        response_request,
        environment,
    ) {
        Ok(observations) => observations,
        Err(_batch) => return observer_invariant(completion.exit, spare),
    };
    settle_native_observers(
        completion.exit,
        spare,
        has_prepared_cleanup,
        observations,
        (decorated, environment),
    )
    .await
}

async fn select_native_response<E: Send + 'static, R: Send + Sync + 'static>(
    failure: Option<Exit<(), E>>,
    ready: &mut Option<http::Response<Body>>,
    routed: &mut Option<effect::Fiber<http::Response<Body>, E>>,
    execution: (&NativeContext, &Arc<R>),
) -> Exit<http::Response<Body>, E> {
    let (context, env) = execution;
    match failure {
        Some(Exit::Fail(error)) => Exit::Fail(error),
        Some(Exit::Die(defect)) => Exit::Die(defect),
        Some(Exit::Interrupted) => Exit::Interrupted,
        Some(Exit::FinalizationFailed(failed)) => Exit::FinalizationFailed(failed),
        Some(Exit::Success(())) => Exit::Die(Defect::new("invalid native failure")),
        None => match ready.take() {
            Some(response) => Exit::Success(response),
            None => match routed.take() {
                Some(routed) => {
                    effect::effect! {
                        run_in_context;
                        context: context,
                        program: effect::effect_scope! { join; fiber: routed, },
                        environment: env.clone(),
                    }
                    .await
                }
                None => Exit::Die(Defect::new("native response owner missing")),
            },
        },
    }
}

type NativeResponseParts<E, R> = (http::Response<Body>, Option<Effect<(), E, R>>);

async fn recover_native_response<E: Send + 'static, R: Send + Sync + 'static>(
    response: Exit<http::Response<Body>, E>,
    request: &Request,
    execution: (&Scope<E>, &NativeContext, &Arc<R>),
    output: &NativeOutput<E, R>,
    policy: &ServerPolicy<E, R>,
) -> Exit<NativeResponseParts<E, R>, E> {
    let (scope, context, env) = execution;
    match response {
        Exit::Success(response) => Exit::Success((response, None)),
        Exit::Fail(error) => {
            let body = output
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .error_bodies
                .first_mut()
                .and_then(Option::take);
            match native_error_reply(
            error,
            match request.try_clone() { Ok(request) => request, Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))) },
            match scope.try_clone() { Ok(scope) => scope, Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))) },
            policy,
            context,
            env.clone(),
            (body, matches!(output, NativeOutput::Prepared(control) if control.watches_configured())),
        )
        .await
        {
            Exit::Success(prepared) => Exit::Success((prepared.response, Some(prepared.finish))),
            Exit::Fail(error) => Exit::Fail(error),
            Exit::Die(defect) => Exit::Die(defect),
            Exit::Interrupted => Exit::Interrupted,
            Exit::FinalizationFailed(failed) => Exit::FinalizationFailed(failed),
            }
        }
        Exit::Die(defect) => Exit::Die(defect),
        Exit::Interrupted => Exit::Interrupted,
        Exit::FinalizationFailed(failed) => Exit::FinalizationFailed(failed),
    }
}

/// Body signal handles split among publication, waiting, and terminal observation.
struct NativeBodyObservation {
    /// Completion signal used by the delivered body.
    completion: BodySignal,
    /// Receiver awaiting recorded body completion.
    wait: BodySignalWait,
    /// Signal handle retained by the body observation path.
    observed_completion: BodySignal,
    /// Signal handle installed in the shared body state.
    state_completion: BodySignal,
}

fn prepare_native_body_observation<E: Send + 'static, R: Send + Sync + 'static>(
    request: &Request,
    output: &NativeOutput<E, R>,
    policy: &ServerPolicy<E, R>,
) -> Exit<NativeBodyObservation, E> {
    let completion = request.with_extensions(|extensions| {
        extensions.get::<OuterDelivery>().map(|delivery| {
            delivery
                .0
                .as_ref()
                .map_err(|error| *error)
                .and_then(BodySignal::try_clone)
        })
    });
    let completion = match completion.transpose() {
        Ok(completion) => completion,
        Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))),
    };
    let reserved_wait = output
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .outer_wait
        .take();
    let (completion, wait) = match (completion, reserved_wait) {
        (Some(completion), Some(wait)) => (completion, wait),
        (None, Some(wait)) => (
            match wait.signal() {
                Ok(signal) => signal,
                Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))),
            },
            wait,
        ),
        (Some(completion @ BodySignal::Ordinary(_)), None) => {
            let wait = match completion.admit_wait() {
                Ok(wait) => wait,
                Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))),
            };
            (completion, wait)
        }
        (None, None)
            if request.with_extensions(|extensions| {
                extensions.get::<crate::body::BodyPoolAccess<E>>().is_none()
            }) =>
        {
            let completion = BodySignal::ordinary(match request.cancellation().try_clone() {
                Ok(token) => token,
                Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))),
            });
            let wait = match completion.admit_wait() {
                Ok(wait) => wait,
                Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))),
            };
            (completion, wait)
        }
        (Some(BodySignal::Prepared(_)) | None, None) => {
            return Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into());
        }
    };
    let observed_completion = match completion.try_clone() {
        Ok(signal) => signal,
        Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))),
    };
    let state_completion = match completion.try_clone() {
        Ok(signal) => signal,
        Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))),
    };
    Exit::Success(NativeBodyObservation {
        completion,
        wait,
        observed_completion,
        state_completion,
    })
}

async fn settle_native_delivery<E: Send + 'static, R: Send + Sync + 'static>(
    producer: Option<Effect<(), E, R>>,
    wait: BodySignalWait,
    completion: &BodySignal,
    output: &NativeOutput<E, R>,
    policy: &ServerPolicy<E, R>,
    execution: (&NativeContext, &Arc<R>),
) -> Exit<(), E> {
    let (context, env) = execution;
    let producer_exit = match producer {
        Some(producer) => {
            effect::effect! {
                run_in_context;
                context: context,
                program: producer,
                environment: env.clone(),
            }
            .await
        }
        None => Exit::Success(()),
    };
    let delivered = match wait.wait().await {
        BodyOutcome::Completed => Exit::Success(()),
        BodyOutcome::Disconnected => Exit::Interrupted,
        BodyOutcome::Failed => Exit::Fail((policy.native_error)(
            completion.output_limit().map_or_else(
                || ServerError::Transport(Defect::new("native response body failed")),
                ServerError::OutputLimit,
            ),
        )),
        BodyOutcome::Open => Exit::Die(Defect::new("native body completion did not settle")),
    };
    let cleanup = output
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .cleanup[1]
        .take();
    match cleanup {
        Some(rest) => {
            let mut completion =
                effect::PreparedCleanupAccumulator::from_reserved(producer_exit, rest);
            completion.append_cleanup(delivered);
            completion.finish()
        }
        None => combine_completion(producer_exit, delivered),
    }
}

async fn settle_native_header_failure<E: Send + 'static, R: Send + Sync + 'static>(
    primary: Exit<(), E>,
    producer: Option<Effect<(), E, R>>,
    output: &NativeOutput<E, R>,
    execution: (&NativeContext, &Arc<R>),
) -> Exit<(), E> {
    let (context, env) = execution;
    let producer_exit = match producer {
        Some(producer) => {
            effect::effect! {
                run_in_context;
                context: context,
                program: producer,
                environment: env.clone(),
            }
            .await
        }
        None => Exit::Success(()),
    };
    let cleanup = output
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .cleanup[1]
        .take();
    match cleanup {
        Some(rest) => {
            let mut result = effect::PreparedCleanupAccumulator::from_reserved(primary, rest);
            result.append_cleanup(producer_exit);
            result.finish()
        }
        None => combine_completion(primary, producer_exit),
    }
}

async fn native_hook_failure<E: Send + 'static, R: Send + Sync + 'static>(
    error: E,
    request: &Request,
    execution: (&Scope<E>, &NativeContext, &Arc<R>),
    output: &NativeOutput<E, R>,
    policy: &ServerPolicy<E, R>,
) -> Exit<crate::reply::PreparedReply<E, R>, E> {
    let (scope, context, env) = execution;
    let body = output
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .error_bodies
        .get_mut(1)
        .and_then(Option::take);
    native_error_reply(
        error,
        match request.try_clone() {
            Ok(request) => request,
            Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))),
        },
        match scope.try_clone() {
            Ok(scope) => scope,
            Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))),
        },
        policy,
        context,
        env.clone(),
        (
            body,
            matches!(output, NativeOutput::Prepared(control) if control.watches_configured()),
        ),
    )
    .await
}

type NativeResponseDelivery<E, R> = (
    Option<NativeResponseSender<E, R>>,
    Option<crate::prepared_transport_body::TransportOrigin<E, R>>,
);

fn native_response_delivery<E: Send + 'static, R: Send + Sync + 'static>(
    output: &NativeOutput<E, R>,
) -> Result<NativeResponseDelivery<E, R>, MemoryError> {
    let (sender, origin) = {
        let mut output = output
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        (output.sender.take(), output.origin.take())
    };
    let transport_origin = match (origin, output) {
        (Some(origin), output) => {
            let queue = match output {
                NativeOutput::Prepared(control) if control.retains_queue_permit() => {
                    Some(output.try_clone()?)
                }
                NativeOutput::Prepared(_) | NativeOutput::Ordinary(_) => None,
            };
            Some(crate::prepared_transport_body::TransportOrigin::Graph { origin, queue })
        }
        (None, NativeOutput::Prepared(_)) => Some(
            crate::prepared_transport_body::TransportOrigin::Native(output.try_clone()?),
        ),
        (None, NativeOutput::Ordinary(_)) => None,
    };
    Ok((sender, transport_origin))
}

/// Borrowed request, selected execution context, and policy for native decoration.
struct NativeResponseRun<'a, E: Send + 'static, R: Send + Sync + 'static> {
    /// Request snapshot used for header and response hook selection.
    request: &'a Request,
    /// Scope, context, and environment used to drive response hooks.
    execution: (&'a Scope<E>, &'a NativeContext, &'a Arc<R>),
    /// Shared handoff state retaining admitted response resources.
    output: &'a NativeOutput<E, R>,
    /// Selected response error and rendering policy.
    policy: &'a ServerPolicy<E, R>,
}

async fn decorate_native_response<E: Send + 'static, R: Send + Sync + 'static>(
    response: &mut Option<http::Response<Body>>,
    producer: &mut Option<Effect<(), E, R>>,
    run: &NativeResponseRun<'_, E, R>,
    hooks: &[ResponseHook<E, R>],
    capacity: Option<MemoryError>,
) -> Exit<bool, E> {
    let NativeResponseRun {
        request,
        execution: (scope, context, env),
        output,
        policy,
    } = *run;
    let mut replaced_producer = false;
    if capacity.is_none()
        && let Err(limit) = apply_request_response_headers(
            request,
            match response.as_mut() {
                Some(response) => response.headers_mut(),
                None => return Exit::Die(Defect::new("native response owner missing")),
            },
        )
    {
        return Exit::Fail((policy.native_error)(ServerError::OutputLimit(limit)));
    }
    for hook in hooks {
        if capacity.is_some() {
            break;
        }
        let request_for_hook = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))),
        };
        let Some(current) = response.take() else {
            return Exit::Die(Defect::new("native response owner missing"));
        };
        match effect::effect! {
            run_in_context;
            context: context,
            program: hook(request_for_hook, current),
            environment: env.clone(),
        }
        .await
        {
            Exit::Success(next) => *response = Some(next),
            Exit::Fail(error) => {
                match native_hook_failure(error, request, (scope, context, env), output, policy)
                    .await
                {
                    Exit::Success(prepared) => {
                        *response = Some(prepared.response);
                        *producer = Some(prepared.finish);
                        replaced_producer = true;
                    }
                    Exit::Fail(error) => return Exit::Fail(error),
                    Exit::Die(defect) => return Exit::Die(defect),
                    Exit::Interrupted => return Exit::Interrupted,
                    Exit::FinalizationFailed(failed) => return Exit::FinalizationFailed(failed),
                }
                break;
            }
            Exit::Die(defect) => return Exit::Die(defect),
            Exit::Interrupted => return Exit::Interrupted,
            Exit::FinalizationFailed(failed) => return Exit::FinalizationFailed(failed),
        }
    }
    Exit::Success(replaced_producer)
}

async fn deliver_native_response<E: Send + 'static, R: Send + Sync + 'static>(
    response: &mut Option<http::Response<Body>>,
    producer: &mut Option<Effect<(), E, R>>,
    run: &NativeResponseRun<'_, E, R>,
    body_state: &BodySignalState<E, R>,
    response_limits: Option<crate::PreparedResponseLimits>,
    failed_send: impl FnOnce(&mut Option<Effect<(), E, R>>) + Send,
) -> Exit<(), E> {
    let NativeResponseRun {
        request,
        execution: (_, context, env),
        output,
        policy,
    } = *run;
    let NativeBodyObservation {
        completion,
        wait,
        observed_completion,
        state_completion,
    } = match prepare_native_body_observation(request, output, policy) {
        Exit::Success(observation) => observation,
        Exit::Fail(error) => return Exit::Fail(error),
        Exit::Die(defect) => return Exit::Die(defect),
        Exit::Interrupted => return Exit::Interrupted,
        Exit::FinalizationFailed(failed) => return Exit::FinalizationFailed(failed),
    };
    let Some(current) = response.as_mut() else {
        return Exit::Die(Defect::new("native response owner missing"));
    };
    let body = std::mem::replace(current.body_mut(), Body::empty());
    *current.body_mut() = Body::new(crate::body::ObservedBody {
        body,
        completion: observed_completion,
        limits: response_limits,
        failed: false,
    });
    body_state.replace(state_completion);
    completion.arm();
    let (sender, transport_origin) = match native_response_delivery(output) {
        Ok(delivery) => delivery,
        Err(error) => {
            return Exit::Fail((policy.native_error)(ServerError::Memory(error)));
        }
    };
    match sender {
        Some(sender) => {
            let Some(response) = response.take() else {
                return Exit::Die(Defect::new("native response owner missing"));
            };
            if sender.send((response, transport_origin)).is_err() {
                failed_send(producer);
                let _ = request.cancellation().request();
            }
        }
        None => return Exit::Die(Defect::new("native response already committed")),
    }
    settle_native_delivery(
        producer.take(),
        wait,
        &completion,
        output,
        policy,
        (context, env),
    )
    .await
}

fn retire_unused_error_bodies<E: Send + 'static, R: Send + Sync + 'static>(
    output: &NativeOutput<E, R>,
) {
    let vacancies = {
        let mut state = output
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        std::mem::take(&mut state.error_bodies)
    };
    let [first, second] = vacancies;
    let mut failures = effect::__private::CleanupUnwinds::new();
    failures.capture(|| drop(first));
    failures.capture(|| drop(second));
    failures.finish();
}

#[cfg(feature = "websocket")]
fn retain_pending_upgrade(
    response: &http::Response<Body>,
) -> Result<Option<crate::websocket::PendingUpgrade>, MemoryError> {
    Ok(
        match response.extensions().get::<PendingUpgradeExtension>() {
            Some(PendingUpgradeExtension(Ok(pending))) => match pending.try_clone() {
                Ok(pending) => Some(pending),
                Err(error) => {
                    pending.cancel_unstarted();
                    return Err(error);
                }
            },
            Some(PendingUpgradeExtension(Err(error))) => {
                return Err(*error);
            }
            None => None,
        },
    )
}

#[cfg(feature = "websocket")]
fn cancel_unstarted_upgrade(pending: Option<crate::websocket::PendingUpgrade>) {
    if let Some(pending) = pending {
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(|| pending.cancel_unstarted());
        failures.capture(|| drop(pending));
        failures.finish();
    }
}

#[cfg(feature = "websocket")]
fn reconcile_pending_upgrade<E: Send + 'static, R: Send + Sync + 'static>(
    pending: Option<&crate::websocket::PendingUpgrade>,
    response: &http::Response<Body>,
    replaced_producer: bool,
    producer: &mut Option<Effect<(), E, R>>,
) -> bool {
    pending.is_some_and(|pending| {
        let retained = response
            .extensions()
            .get::<PendingUpgradeExtension>()
            .is_some_and(|current| {
                current
                    .0
                    .as_ref()
                    .is_ok_and(|current| pending.same(current))
            });
        if !retained {
            pending.cancel_unstarted();
            if !replaced_producer {
                *producer = None;
            }
        }
        retained
    })
}

/// Decorate/commit one native response, then await its actual body and any owned producer.
async fn finish_native_response<E: Send + 'static, R: Send + Sync + 'static>(
    state: NativeResponseState<E>,
    execution: (Scope<E>, &NativeContext, Arc<R>),
    output: NativeOutput<E, R>,
    body_state: BodySignalState<E, R>,
    policy: ServerPolicy<E, R>,
    hooks: Option<Arc<[ResponseHook<E, R>]>>,
    response_limits: Option<crate::PreparedResponseLimits>,
) -> Exit<(), E> {
    let unused_error_bodies = std::mem::DropGuard::new(&output, retire_unused_error_bodies);
    let NativeResponseState {
        request,
        mut ready,
        mut routed,
        failure,
        capacity,
    } = state;
    let (scope, context, env) = execution;
    let response = select_native_response(failure, &mut ready, &mut routed, (context, &env)).await;
    let (response, mut producer) = match recover_native_response(
        response,
        &request,
        (&scope, context, &env),
        &output,
        &policy,
    )
    .await
    .into_failure()
    {
        Ok(prepared) => prepared,
        Err(failure) => return failure,
    };
    #[cfg(feature = "websocket")]
    let pending_upgrade = match retain_pending_upgrade(&response) {
        Ok(pending) => pending,
        Err(error) => return Exit::Fail((policy.native_error)(ServerError::Memory(error))),
    };
    let mut response = Some(response);
    #[cfg(feature = "websocket")]
    let pending_upgrade = std::mem::DropGuard::new(pending_upgrade, cancel_unstarted_upgrade);
    let run = NativeResponseRun {
        request: &request,
        execution: (&scope, context, &env),
        output: &output,
        policy: &policy,
    };
    let replaced_producer = match decorate_native_response(
        &mut response,
        &mut producer,
        &run,
        hooks.as_deref().unwrap_or(&[]),
        capacity,
    )
    .await
    .into_failure()
    {
        Ok(replaced) => replaced,
        Err(failure) => return failure,
    };
    #[cfg(not(feature = "websocket"))]
    let _ = replaced_producer;
    let Some(current_response) = response.as_ref() else {
        return Exit::Die(Defect::new("native response owner missing"));
    };
    #[cfg(feature = "websocket")]
    let publishes_upgrade = reconcile_pending_upgrade(
        pending_upgrade.as_ref(),
        current_response,
        replaced_producer,
        &mut producer,
    );
    drop(unused_error_bodies);
    if let Some(limits) = response_limits
        && let Err(limit) = crate::body::check_output_headers(
            current_response.headers(),
            limits.head_fields,
            limits.head_bytes,
            crate::OutputLimit::HeadFields,
            crate::OutputLimit::HeadBytes,
        )
    {
        #[cfg(feature = "websocket")]
        if publishes_upgrade && let Some(pending) = &*pending_upgrade {
            pending.cancel_unstarted();
            producer = None;
        }
        drop(response);
        let primary = Exit::Fail((policy.native_error)(ServerError::OutputLimit(limit)));
        return settle_native_header_failure(primary, producer, &output, (context, &env)).await;
    }
    deliver_native_response(
        &mut response,
        &mut producer,
        &run,
        &body_state,
        response_limits,
        |producer| {
            #[cfg(feature = "websocket")]
            if publishes_upgrade && let Some(pending) = &*pending_upgrade {
                pending.cancel_unstarted();
                *producer = None;
            }
            #[cfg(not(feature = "websocket"))]
            let _ = producer;
        },
    )
    .await
}

/// Deliver one consumed reply, then await producer/native completion before request scope closure.
#[allow(clippy::too_many_lines)]
fn deliver<E: Send + 'static, R: Send + Sync + 'static>(
    mut reply: Reply<E, R>,
    request: Request,
    scope: Scope<E>,
    policy: ServerPolicy<E, R>,
    output: InnerOutput<E, R>,
    state: BodySignalState<E, R>,
    storage: Option<&effect::EffectConstruction<R, E>>,
) -> Effect<(), E, R> {
    let pool = request
        .with_extensions(|extensions| extensions.get::<crate::body::BodyPoolAccess<E>>().cloned());
    let pool = match pool {
        Some(pool) => match (pool.0, pool.1) {
            (Ok(owner), Ok(cleanup)) => Some((owner, cleanup)),
            (Err(error), _) | (_, Err(error)) => {
                return crate::endpoint::from_result_in(
                    storage,
                    Err((policy.native_error)(ServerError::Memory(error))),
                );
            }
        },
        None => None,
    };
    let body_admission = match (output.take_body_vacancy(), pool) {
        (Some(vacancy), Some(_)) => {
            Some(vacancy.publish(match request.cancellation().try_clone() {
                Ok(token) => token,
                Err(error) => {
                    return crate::endpoint::from_result_in(
                        storage,
                        Err((policy.native_error)(ServerError::Memory(error))),
                    );
                }
            }))
        }
        (None, Some(pool)) => match pool.0.reserve_reply(&pool.1) {
            Ok(vacancy) => Some(vacancy.publish(match request.cancellation().try_clone() {
                Ok(token) => token,
                Err(error) => {
                    return crate::endpoint::from_result_in(
                        storage,
                        Err((policy.native_error)(ServerError::Memory(error))),
                    );
                }
            })),
            Err(error) => {
                return crate::endpoint::from_result_in(
                    storage,
                    Err((policy.native_error)(ServerError::Memory(error))),
                );
            }
        },
        (None, None) if matches!(&output, InnerOutput::Ordinary(_)) => None,
        (Some(_) | None, None) => {
            return effect_die! { defect: effect::LibraryDefect::PreparedConstructionUnbound.into(), };
        }
    };
    if let Err(limit) = apply_request_response_headers(&request, &mut reply.headers) {
        return crate::endpoint::from_result_in(
            storage,
            Err((policy.native_error)(ServerError::OutputLimit(limit))),
        );
    }
    let prepare_request = match request.try_clone() {
        Ok(request) => request,
        Err(error) => {
            return crate::endpoint::from_result_in(
                storage,
                Err((policy.native_error)(ServerError::Memory(error))),
            );
        }
    };
    let body_storage = match storage
        .map(effect::EffectConstruction::try_clone)
        .transpose()
    {
        Ok(owned) => owned,
        Err(error) => {
            return crate::endpoint::from_result_in(
                storage,
                Err((policy.native_error)(ServerError::Memory(error))),
            );
        }
    };
    let prepared_program = reply.prepare(
        prepare_request,
        scope,
        policy.body,
        policy.native_error.clone(),
        body_admission,
        storage,
    );
    let deliver_prepared = move |prepared: crate::reply::PreparedReply<E, R>| {
        let produces = request.with_extensions(|extensions| {
            extensions
                .get::<crate::Registration>()
                .map_or_default(|metadata| metadata.produces.clone())
        });
        if let Some(actual) = prepared.response.headers().get(http::header::CONTENT_TYPE)
            && !produces.is_empty()
            && !produces
                .iter()
                .any(|expected| media_matches(expected, actual))
        {
            return crate::endpoint::from_result_in(
                body_storage.as_ref(),
                Err((policy.native_error)(ServerError::Invalid(
                    "response content type not registered in produces".into(),
                ))),
            );
        }
        let [state_completion, endpoint_completion] = prepared.delivery;
        state.replace(state_completion);
        request.insert_extension(EndpointDelivery(Ok(endpoint_completion)));
        if !request.with_extensions(|extensions| extensions.get::<OuterDelivery>().is_some()) {
            prepared.completion.arm();
        }
        let sender = match output.take() {
            Ok(sender) => sender,
            Err(error) => {
                return crate::endpoint::from_result_in(
                    body_storage.as_ref(),
                    Err((policy.native_error)(ServerError::Memory(error))),
                );
            }
        };
        if let Some(sender) = sender {
            if sender.send(prepared.response).is_err() {
                let _ = request.cancellation().request();
            }
            {
                let outer = request
                    .with_extensions(|extensions| extensions.get::<OuterDelivery>().cloned());
                match outer {
                    Some(outer) => {
                        let outer = match outer.0 {
                            Ok(outer) => outer,
                            Err(error) => {
                                return crate::endpoint::from_result_in(
                                    body_storage.as_ref(),
                                    Err((policy.native_error)(ServerError::Memory(error))),
                                );
                            }
                        };
                        let wait = match (&outer, output.take_outer_wait()) {
                            (BodySignal::Ordinary(gate), None) => {
                                let gate = gate.clone();
                                effect_future! { body: move |_| { let gate = gate.clone(); async move { let _ = gate.wait().await; } }, }
                            }
                            (BodySignal::Prepared(_), Some(wait)) => {
                                if let Some(storage) = body_storage.as_ref() {
                                    effect_future! { once; storage: storage, body: move |_| async move { let _ = wait.wait().await; }, }
                                } else {
                                    effect_future! { once; body: move |_| async move { let _ = wait.wait().await; }, }
                                }
                            }
                            (BodySignal::Ordinary(_), Some(_))
                            | (BodySignal::Prepared(_), None) => {
                                effect_die! { defect: effect::LibraryDefect::PreparedConstructionUnbound.into(), }
                            }
                        };
                        effect_resource! { ensuring; program: prepared.finish, release: move |_| wait.clone(), }
                    }
                    None => match &output {
                        InnerOutput::Ordinary(_) => prepared.finish,
                        InnerOutput::Prepared(_) => {
                            effect_die! { defect: effect::LibraryDefect::PreparedConstructionUnbound.into(), }
                        }
                    },
                }
            }
        } else {
            effect_die! { defect: effect::Defect::new("response already committed"), }
        }
    };
    if let Some(storage) = storage {
        effect! { bind; storage: storage, program: prepared_program, body: deliver_prepared, }
    } else {
        effect! { bind; program: prepared_program, body: deliver_prepared, }
    }
}
/// Preserve original primary plus observer failures using the existing ordered cleanup carrier.
fn observer_invariant<E: Send + 'static>(
    exit: Exit<(), E>,
    spare: Option<effect::CleanupFailures<E>>,
) -> Exit<(), E> {
    match effect::PreparedCleanupAccumulator::rejoin(exit, spare) {
        Ok(mut completion) => {
            completion.append_cleanup(Exit::Die(
                effect::LibraryDefect::PreparedConstructionUnbound.into(),
            ));
            completion.finish()
        }
        Err((original, _)) => original,
    }
}
fn combine_completion<E>(primary: Exit<(), E>, observed: Exit<(), E>) -> Exit<(), E> {
    let failure = match observed {
        Exit::Success(()) => return primary,
        Exit::Fail(error) => effect::CleanupFailure::ReleaseFailure(error),
        Exit::Die(defect) => effect::CleanupFailure::ReleaseDefect(defect),
        Exit::Interrupted => effect::CleanupFailure::ReleaseInterrupted,
        Exit::FinalizationFailed(finalization) => {
            let mut original = combine_completion(
                primary,
                match finalization.primary {
                    effect::PrimaryOutcome::Succeeded => Exit::Success(()),
                    effect::PrimaryOutcome::Failed(error) => Exit::Fail(error),
                    effect::PrimaryOutcome::Defected(defect) => Exit::Die(defect),
                    effect::PrimaryOutcome::WasInterrupted => Exit::Interrupted,
                },
            );
            original = append_cleanup(original, finalization.first);
            for failure in finalization.rest {
                original = append_cleanup(original, failure);
            }
            return original;
        }
    };
    append_cleanup(primary, failure)
}
/// Append one terminal policy failure without erasing earlier body/cleanup outcomes.
fn append_cleanup<E>(primary: Exit<(), E>, failure: effect::CleanupFailure<E>) -> Exit<(), E> {
    match primary {
        Exit::FinalizationFailed(mut finalization) => {
            finalization.rest.push(failure);
            Exit::FinalizationFailed(finalization)
        }
        primary @ (Exit::Success(()) | Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted) => {
            let primary = match primary {
                Exit::Success(()) => effect::PrimaryOutcome::Succeeded,
                Exit::Fail(error) => effect::PrimaryOutcome::Failed(error),
                Exit::Die(defect) => effect::PrimaryOutcome::Defected(defect),
                Exit::Interrupted => effect::PrimaryOutcome::WasInterrupted,
                Exit::FinalizationFailed(_) => {
                    return Exit::Die(effect::Defect::new("invalid nested completion state"));
                }
            };
            Exit::FinalizationFailed(effect::Finalization {
                primary,
                first: failure,
                rest: effect::CleanupFailures::default(),
            })
        }
    }
}
/// Produce a named protocol error only when no typed reply was committed.
fn terminal_response(status: StatusCode) -> http::Response<Body> {
    let mut response = http::Response::new(Body::empty());
    *response.status_mut() = status;
    response
}

const fn is_admission_capacity(error: effect::memory::MemoryError) -> bool {
    use effect::memory::MemoryError;
    matches!(
        error,
        MemoryError::Busy
            | MemoryError::NoSlot
            | MemoryError::Exhausted { .. }
            | MemoryError::CapacityExceeded { .. }
    )
}

fn admission_refusal(
    error: effect::memory::MemoryError,
    selected: Option<StaticOverloadReply>,
) -> http::Response<Body> {
    if is_admission_capacity(error)
        && let Some(reply) = selected
    {
        return reply.response();
    }
    terminal_response(StatusCode::SERVICE_UNAVAILABLE)
}

fn route_admission_refusal<E: Send + 'static, R: Send + Sync + 'static>(
    output: Option<&NativeOutput<E, R>>,
    error: effect::memory::MemoryError,
    selected: Option<StaticOverloadReply>,
) -> http::Response<Body> {
    if is_admission_capacity(error)
        && let Some(NativeOutput::Prepared(control)) = output
    {
        control
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .route_capacity = Some(error);
    }
    admission_refusal(error, selected)
}

impl<E, R> Server<E, R>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    /// Acquire/configure/start/use/drain/stop under one Effect scope. Partial startup is owned
    /// before later configuration can fail. Native serving uses the caller's Tokio reactor.
    pub fn with_host<A: Send + 'static>(
        self,
        storage: &effect::EffectConstruction<R, E>,
        execution: &effect::PreparedScopedExecution<E>,
        use_host: impl Fn(ServerHost) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<A, E, R> {
        self.with_host_terminal(
            storage,
            execution,
            use_host,
            HostInvocation {
                startup: HostStartup {
                    terminal: None,
                    serving_cleanup: None,
                    host_cleanup: None,
                    cleanup_waiter: None,
                },
                cleanup: None,
                native_tasks: None,
                connection_tasks: None,
            },
        )
    }
    pub(crate) fn with_host_terminal<A: Send + 'static>(
        self,
        storage: &effect::EffectConstruction<R, E>,
        execution: &effect::PreparedScopedExecution<E>,
        use_host: impl Fn(ServerHost) -> Effect<A, E, R> + Send + Sync + 'static,
        invocation: HostInvocation<E, R>,
    ) -> Effect<A, E, R> {
        let HostInvocation {
            startup,
            cleanup,
            native_tasks,
            connection_tasks,
        } = invocation;
        let terminal_selected = startup.terminal.is_some();
        let scopes = (|| {
            storage.capture(HostScopes {
                storage: storage.try_clone()?,
                execution: execution.try_clone()?,
                startup: MetadataLock::new(startup),
            })
        })();
        let scopes = match scopes {
            Ok(scopes) => scopes,
            Err(error) => {
                return effect_from_result! { once; storage: storage, result: Err((self.policy.native_error)(ServerError::Memory(error))), };
            }
        };
        let description = Arc::new(self);
        let use_host: Arc<HostUseFn<A, E, R>> = Arc::new(use_host);
        effect_scope! {
        storage: storage, execution: execution,
        body: move |scope| {
                    let scopes = match scopes.try_clone() {
                        Ok(scopes) => scopes,
                        Err(error) => return effect_from_result! { once; storage: &scopes.value().storage, result: Err((description.policy.native_error)(ServerError::Memory(error))), },
                    };
                    let server = match description.as_ref().try_clone() {
                        Ok(server) => server,
                        Err(error) => return effect_from_result! { once; storage: &scopes.value().storage, result: Err((description.policy.native_error)(ServerError::Memory(error))), },
                    };
                    let use_host = use_host.clone();
                    let cleanup = match cleanup
                        .as_ref()
                        .map(effect::PreparedCleanupConfig::try_clone)
                        .transpose()
                    {
                        Ok(cleanup) => cleanup,
                        Err(error) => return effect_from_result! { once; storage: &scopes.value().storage, result: Err((description.policy.native_error)(ServerError::Memory(error))), },
                    };
                    let native_tasks = native_tasks.clone();
                    let connection_tasks = match connection_tasks
                        .as_ref()
                        .map(effect::memory::RegionalOwner::try_clone)
                        .transpose()
                    {
                        Ok(tasks) => tasks,
                        Err(error) => return effect_from_result! { once; storage: &scopes.value().storage, result: Err((description.policy.native_error)(ServerError::Memory(error))), },
                    };
                    let invocation_storage = match scopes.value().storage.try_clone() {
                        Ok(storage) => storage,
                        Err(error) => return effect_from_result! { once; storage: &scopes.value().storage, result: Err((description.policy.native_error)(ServerError::Memory(error))), },
                    };
                    crate::endpoint::native_once_in_args(
                        Some(&invocation_storage),
                        (
                            server,
                            scope,
                            scopes,
                            use_host,
                            HostInvocationAuthorities {
                                terminal_selected,
                                cleanup,
                                native_tasks,
                                connection_tasks,
                            },
                        ),
                        run_host_invocation_witness::<A, E, R>,
                    )
                },
        }
    }
    fn validate_host_runtime(&self, selected: &tokio::runtime::Handle) -> Exit<(), E> {
        let valid = match self.protocols {
            HttpProtocols::Http1 => cfg!(feature = "http1"),
            HttpProtocols::Http2 => cfg!(feature = "http2"),
            HttpProtocols::Http1And2 => cfg!(feature = "http1") && cfg!(feature = "http2"),
        };
        if !valid {
            return Exit::Fail((self.policy.native_error)(ServerError::Configuration(
                "requested HTTP protocol feature disabled".into(),
            )));
        }
        if let Some(timeout) = self.http1_header_timeout {
            if !cfg!(feature = "http1") || matches!(self.protocols, HttpProtocols::Http2) {
                return Exit::Fail((self.policy.native_error)(ServerError::Configuration(
                    "HTTP/1 header timeout requires HTTP/1".into(),
                )));
            }
            let valid_deadline = {
                let _entered = selected.enter();
                tokio::time::Instant::now().checked_add(timeout).is_some()
            };
            if !valid_deadline {
                return Exit::Fail((self.policy.native_error)(ServerError::Configuration(
                    "HTTP/1 header timeout exceeds clock range".into(),
                )));
            }
        }
        {
            let _entered = selected.enter();
            if tokio::time::Instant::now()
                .checked_add(self.policy.host.drain)
                .is_none()
            {
                return Exit::Fail((self.policy.native_error)(ServerError::Configuration(
                    "HTTP drain timeout exceeds clock range".into(),
                )));
            }
        }
        if let Some(timeouts) = self.prepared_http_timeouts {
            let _entered = selected.enter();
            let now = tokio::time::Instant::now();
            if timeouts
                .first_head
                .is_some_and(|duration| now.checked_add(duration).is_none())
                || timeouts
                    .idle
                    .is_some_and(|duration| now.checked_add(duration).is_none())
            {
                return Exit::Fail((self.policy.native_error)(ServerError::Configuration(
                    "HTTP connection timeout exceeds clock range".into(),
                )));
            }
        }
        if let Some(queue) = &self.request_queue {
            let _entered = selected.enter();
            if queue.wait.is_zero()
                || tokio::time::Instant::now()
                    .checked_add(queue.wait)
                    .is_none()
            {
                return Exit::Fail((self.policy.native_error)(ServerError::Configuration(
                    "HTTP request queue requires a positive wait within clock range".into(),
                )));
            }
        }
        Exit::Success(())
    }

    async fn use_and_drain_host<A: Send + 'static>(
        host: ServerHost,
        final_stop: Cancellation,
        running: effect::Fiber<(), E>,
        use_host: &(impl Fn(ServerHost) -> Effect<A, E, R> + Send + Sync + ?Sized),
        drain: Duration,
        lifecycle: HostLifecycle<'_, E, R>,
    ) -> Exit<A, E> {
        let HostLifecycle {
            stop,
            host_cleanup,
            scope,
            context,
            env,
        } = lifecycle;
        let Some(environment) = env.as_ref() else {
            return Exit::Die(Defect::static_message("host environment owner missing"));
        };
        let final_host = ServerHost {
            address: host.address,
            stop: final_stop,
            stopped: host.stopped.clone(),
        };
        let using = match effect::effect! {
            run_in_context;
            context: context,
            program: effect::effect_scope! { fork; scope: scope, program: use_host(host), },
            environment: environment.clone(),
        }
        .await
        {
            Exit::Success(using) => using,
            Exit::Fail(error) => return Exit::Fail(error),
            Exit::Die(defect) => return Exit::Die(defect),
            Exit::Interrupted => return Exit::Interrupted,
            Exit::FinalizationFailed(failure) => return Exit::FinalizationFailed(failure),
        };
        let used = effect::effect! {
            run_in_context;
            context: context,
            program: effect::effect_scope! { join; fiber: using, },
            environment: environment.clone(),
        };
        pin!(used);
        let result = select! {
            result=&mut used=>result,
            status=running.settled()=>{
                let status = match status {
                    Ok(status) => status,
                    Err(error) => {
                        final_host.stop();
                        return Exit::Fail(error);
                    }
                };
                if status==effect::OutcomeStatus::Succeeded {used.await}
                else {
                    final_host.stop();
                    let stopped=effect::effect! {
                        run_in_context;
                        context: context,
                        program: effect_uninterruptible! { program: effect::effect_scope! { join; fiber: running, }, },
                        environment: environment.clone(),
                    }.await;
                    let interrupted=effect::effect! {
                        run_in_context;
                        context: context,
                        program: effect_uninterruptible! { program: effect::effect_scope! { interrupt; fiber: using, }, },
                        environment: environment.clone(),
                    }.await;
                    let primary=match stopped {Exit::Success(())=>Exit::Die(Defect::static_message("host failure status without failure")),Exit::Fail(error)=>Exit::Fail(error),Exit::Die(defect)=>Exit::Die(defect),Exit::Interrupted=>Exit::Interrupted,Exit::FinalizationFailed(failure)=>Exit::FinalizationFailed(failure)};
                    return match interrupted {Exit::Success(outcome)=>append_host_cleanup_selected(primary,outcome,host_cleanup.take(),false),Exit::Fail(error)=>append_host_cleanup_selected(primary,Exit::<(),E>::Fail(error),host_cleanup.take(),false),Exit::Die(defect)=>append_host_cleanup_selected(primary,Exit::<(),E>::Die(defect),host_cleanup.take(),false),Exit::Interrupted=>primary,Exit::FinalizationFailed(failure)=>append_host_cleanup_selected(primary,Exit::<(),E>::FinalizationFailed(failure),host_cleanup.take(),false)};
                }
            }
        };
        final_host.stop();
        let drain_result = native_io(environment.tokio().clone(), async {
            tokio::time::timeout(drain, final_host.drained()).await
        })
        .await;
        if drain_result.is_err() {
            let _ = stop.request();
        }
        let stopped = effect::effect! {
                                    run_in_context;
                                    context: context,
                                    program: effect_uninterruptible! { program: effect::effect_scope! { join; fiber: running, }, },
                                    environment: match env.take() { Some(env) => env, None => return Exit::Die(Defect::static_message("host environment owner missing")) },
                                }.await;
        Self::finish_host_use(result, stopped, host_cleanup)
    }

    fn finish_host_use<A>(
        result: Exit<A, E>,
        stopped: Exit<(), E>,
        host_cleanup: &mut Option<effect::CleanupFailures<E>>,
    ) -> Exit<A, E> {
        match result {
            Exit::Success(value) => match stopped {
                Exit::Success(()) => Exit::Success(value),
                Exit::Fail(error) => Exit::Fail(error),
                Exit::Die(defect) => Exit::Die(defect),
                Exit::Interrupted => Exit::Interrupted,
                Exit::FinalizationFailed(failure) => Exit::FinalizationFailed(failure),
            },
            failure @ (Exit::Fail(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_)) => match stopped {
                Exit::Success(()) => failure,
                Exit::Fail(error) => append_host_cleanup_selected(
                    failure,
                    Exit::<(), E>::Fail(error),
                    host_cleanup.take(),
                    true,
                ),
                Exit::Die(defect) => append_host_cleanup_selected(
                    failure,
                    Exit::<(), E>::Die(defect),
                    host_cleanup.take(),
                    true,
                ),
                Exit::Interrupted => append_host_cleanup_selected(
                    failure,
                    Exit::<(), E>::Interrupted,
                    host_cleanup.take(),
                    true,
                ),
                Exit::FinalizationFailed(cleanup) => append_host_cleanup_selected(
                    failure,
                    Exit::<(), E>::FinalizationFailed(cleanup),
                    host_cleanup.take(),
                    true,
                ),
            },
        }
    }

    #[allow(clippy::too_many_lines)]
    async fn start_host_serving(
        config: HostServingConfig<'_, E, R>,
        stop: &Cancellation,
        scope: &Scope<E>,
        execution: (&NativeContext, &Arc<R>),
        selected: tokio::runtime::Handle,
        router: axum::Router,
        boundary: Arc<Boundary<E, R>>,
    ) -> Exit<RunningHost<E>, E> {
        let HostServingConfig {
            policy,
            listen,
            protocols,
            http1_header_timeout,
            prepared_http_limits,
            prepared_http2_reset_limits,
            prepared_http_timeouts,
            endpoint_hosting,
        } = config;
        let (context, environment) = execution;
        let drain = policy.host.drain;
        let (native_stop, host_stop, guard_stop, final_stop, connection_scope) = match (|| {
            Ok::<_, effect::memory::MemoryError>((
                stop.try_clone()?,
                stop.try_clone()?,
                stop.try_clone()?,
                stop.try_clone()?,
                scope.try_clone()?,
            ))
        })() {
            Ok(owners) => owners,
            Err(error) => {
                return Exit::Fail((policy.native_error)(ServerError::Memory(error)));
            }
        };
        let listener =
            match native_io(selected.clone(), tokio::net::TcpListener::bind(listen)).await {
                Ok(listener) => listener,
                Err(error) => {
                    return Exit::Fail((policy.native_error)(ServerError::Io(error)));
                }
            };
        let address = match listener.local_addr() {
            Ok(address) => address,
            Err(error) => {
                return Exit::Fail((policy.native_error)(ServerError::Io(error)));
            }
        };
        let (stopped, observer) = watch::channel(false);
        let host = ServerHost {
            address,
            stop: host_stop,
            stopped: observer,
        };
        let stop_guard = HostStopGuard(guard_stop);
        let map = policy.native_error.clone();
        let endpoint_hosting = endpoint_hosting.take();
        let serving_storage = match boundary.scopes.value().storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => {
                return Exit::Fail((policy.native_error)(ServerError::Memory(error)));
            }
        };
        let serving = effect_uninterruptible! {
            storage: &serving_storage,
            program: crate::endpoint::native_once_in_args(
                Some(&serving_storage),
                (
                    listener,
                    router,
                    (
                        protocols,
                        native_stop,
                        drain,
                        http1_header_timeout,
                        prepared_http_limits,
                        prepared_http2_reset_limits,
                        prepared_http_timeouts,
                    ),
                    connection_scope,
                    map,
                    boundary,
                    endpoint_hosting,
                    selected,
                    stopped,
                ),
                serve_connections_witness::<E, R>,
            ),
        };
        let running = match effect::effect! {
            run_in_context;
            context: context,
            program: effect::effect_scope! { fork; scope: scope, program: serving, },
            environment: environment.clone(),
        }
        .await
        {
            Exit::Success(running) => running,
            Exit::Fail(error) => return Exit::Fail(error),
            Exit::Die(defect) => return Exit::Die(defect),
            Exit::Interrupted => return Exit::Interrupted,
            Exit::FinalizationFailed(failure) => return Exit::FinalizationFailed(failure),
        };
        Exit::Success(RunningHost {
            host,
            running,
            final_stop,
            stop_guard,
        })
    }

    fn host_startup_readiness(
        &self,
        scopes: &effect::memory::SharedFrameValue<HostScopes<E, R>>,
        context: &NativeContext,
        environment: &R,
        authorities: &HostInvocationAuthorities<E, R>,
    ) -> Exit<HostStartupReadiness<E, R>, E> {
        let stop = match Cancellation::try_new() {
            Ok(stop) => stop,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let host_cleanup = scopes
            .value()
            .startup
            .with(|startup| startup.host_cleanup.take());
        let selected = environment.tokio().clone();
        if let Err(failure) = self.validate_host_runtime(&selected).into_failure() {
            return failure;
        }
        let terminal = scopes
            .value()
            .startup
            .with(|startup| startup.terminal.take());
        if authorities.terminal_selected && terminal.is_none() {
            return Exit::Die(Defect::static_message("prepared host already consumed"));
        }
        let request_cancellations = match context.cancellation_children() {
            Ok(children) => children,
            Err(error) => {
                return Exit::Fail((self.policy.native_error)(ServerError::Memory(error)));
            }
        };
        let (serving_cleanup, cleanup_waiter) = scopes.value().startup.with(|startup| {
            (
                startup.serving_cleanup.take(),
                startup.cleanup_waiter.take(),
            )
        });
        Exit::Success(HostStartupReadiness {
            cleanup_waiter,
            serving_cleanup,
            request_cancellations,
            terminal,
            selected,
            host_cleanup,
            stop,
        })
    }

    fn configured_host_router(
        registrations: Router<E, R>,
        configurators: &mut Vec<Arc<RouterConfigurator>>,
        boundary: &Arc<Boundary<E, R>>,
        policy: &ServerPolicy<E, R>,
    ) -> Exit<axum::Router, E> {
        let mut native = match mount(registrations, boundary.clone()) {
            Ok(native) => native,
            Err(error) => return Exit::Fail((policy.native_error)(error)),
        };
        for apply_configuration in std::mem::take(configurators) {
            native = match apply_configuration(native) {
                Ok(native) => native,
                Err(error) => return Exit::Fail((policy.native_error)(error)),
            };
        }
        Exit::Success(native)
    }

    #[allow(clippy::too_many_lines)]
    async fn run_host_invocation<A: Send + 'static>(
        self,
        scope: Scope<E>,
        scopes: effect::memory::SharedFrameValue<HostScopes<E, R>>,
        use_host: Arc<impl Fn(ServerHost) -> Effect<A, E, R> + Send + Sync + 'static + ?Sized>,
        authorities: HostInvocationAuthorities<E, R>,
        execution: (Arc<R>, NativeContext),
    ) -> Exit<A, E> {
        let mut server = self;
        let (environment, context) = execution;
        let mut env = None;
        let environment = env.insert(environment);
        let mut readiness = match server
            .host_startup_readiness(&scopes, &context, environment, &authorities)
            .into_failure()
        {
            Ok(readiness) => readiness,
            Err(failure) => return failure,
        };
        let fast_direct_routes = server.routes.has_only_direct_endpoints();
        let has_effect_fallback = server.routes.fallback.is_some();
        let boundary = Arc::new(Boundary {
            scopes,
            request_cancellations: readiness.request_cancellations,
            response_limits: server.response_limits,
            overload_reply: server.overload_reply,
            request_queue: server.request_queue.clone(),
            native_slots: server.native_slots,
            request_controls: server.request_controls,
            body_pool: server.body_pool,
            observer_batches: server.observer_batches,
            request_storage: server.request_storage,
            request_byte_pools: server.request_byte_pools.clone(),
            response_headers: server.response_headers.clone(),
            terminal: readiness.terminal,
            cleanup: authorities.cleanup,
            native_tasks: authorities.native_tasks,
            connection_tasks: authorities.connection_tasks,
            serving_cleanup: Mutex::new(readiness.serving_cleanup),
            cleanup_waiter: Mutex::new(readiness.cleanup_waiter),
            scope: match scope.try_clone() {
                Ok(scope) => scope,
                Err(error) => {
                    return Exit::Fail((server.policy.native_error)(ServerError::Memory(error)));
                }
            },
            context: context.clone(),
            environment: environment.clone(),
            policy: server.policy.clone(),
            binding: server.environment,
            hooks: server.request_hooks,
            routing_hooks: server.routing_hooks,
            response_hooks: server.response_hooks.into(),
            middleware: server.middleware,
            decorators: server.decorators,
            selection_decorators: server.selection_decorators.into(),
            fast_direct_routes,
            has_effect_fallback,
        });
        let router = match Self::configured_host_router(
            server.routes,
            &mut server.configure,
            &boundary,
            &server.policy,
        )
        .into_failure()
        {
            Ok(router) => router,
            Err(failure) => return failure,
        };
        let running = match Self::start_host_serving(
            HostServingConfig {
                policy: &server.policy,
                listen: server.listen,
                protocols: server.protocols,
                http1_header_timeout: server.http1_header_timeout,
                prepared_http_limits: server.prepared_http_limits,
                prepared_http2_reset_limits: server.prepared_http2_reset_limits,
                prepared_http_timeouts: server.prepared_http_timeouts,
                endpoint_hosting: &mut server.endpoint_hosting,
            },
            &readiness.stop,
            &scope,
            (&context, environment),
            readiness.selected,
            router,
            boundary,
        )
        .await
        .into_failure()
        {
            Ok(running) => running,
            Err(failure) => return failure,
        };
        let _stop_guard = running.stop_guard;
        Self::use_and_drain_host(
            running.host,
            running.final_stop,
            running.running,
            use_host.as_ref(),
            server.policy.host.drain,
            HostLifecycle {
                stop: &readiness.stop,
                host_cleanup: &mut readiness.host_cleanup,
                scope: &scope,
                context: &context,
                env: &mut env,
            },
        )
        .await
    }

    /// Serve until the selected environment requests cancellation, then drain and join cleanup.
    pub fn run(
        self,
        storage: &effect::EffectConstruction<R, E>,
        execution: &effect::PreparedScopedExecution<E>,
    ) -> Effect<(), E, R> {
        let map = self.policy.native_error.clone();
        let wait_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        crate::server! {
            with_host;
            source: self,
            storage: storage, execution: execution,
            body: move |_| {
                let map = map.clone();
                crate::effect_try_future! {
                    with_env; storage: &wait_storage,
                    body: |env: Arc<R>, _| async move {
                        env.cancellation()
                            .cancelled()
                            .await
                            .map_err(ServerError::Memory)
                    },
                    on_error: move |error| map(error),
                }
            },
        }
    }
}
/// Per-invocation startup resources and selected prepared task dispatchers.
pub struct HostInvocation<E: Send + 'static, R: Send + Sync + 'static> {
    /// Startup owners consumed when serving is established.
    pub(crate) startup: HostStartup<E, R>,
    /// Optional prepared cleanup configuration retained through host shutdown.
    pub(crate) cleanup: Option<effect::PreparedCleanupConfig<E>>,
    /// Optional prepared dispatcher shared by native request work.
    pub(crate) native_tasks: Option<Arc<dyn crate::prepared_native_task::NativeTaskDispatch<E, R>>>,
    /// Optional prepared selector for connection tasks.
    pub(crate) connection_tasks: Option<PreparedConnectionSelectionOwner<E, R>>,
}

// Field order matches retirement of the original separately declared readiness owners.
/// Startup resources retained until serving announces readiness or refuses startup.
struct HostStartupReadiness<E: Send + 'static, R: Send + Sync + 'static> {
    /// Optional prepared waiter transferred to serving cleanup.
    cleanup_waiter: Option<effect::CleanupReturnWaiter<E>>,
    /// Reserved cleanup capacity for the connection-serving loop.
    serving_cleanup: Option<[effect::CleanupFailures<E>; 2]>,
    /// Prepared tree from which request cancellation owners are admitted.
    request_cancellations: Option<effect::PreparedCancellationTree>,
    /// Prepared terminal handler retained through serving.
    terminal: Option<crate::prepared_terminal::TerminalHandle<E, R>>,
    /// Caller-selected Tokio handle used for native I/O.
    selected: tokio::runtime::Handle,
    /// Prepared cleanup accumulator reserved for host termination.
    host_cleanup: Option<effect::CleanupFailures<E>>,
    /// Cancellation token that stops native admission and begins drain.
    stop: Cancellation,
}

/// Running host and the owners needed to stop and join it.
struct RunningHost<E: Send + 'static> {
    /// Published host handle exposing the bound listener.
    host: ServerHost,
    /// Serving fiber joined on host termination.
    running: effect::Fiber<(), E>,
    /// Retained stop signal used during final cleanup.
    final_stop: Cancellation,
    /// Destructor guard requesting shutdown if the running owner is abandoned.
    stop_guard: HostStopGuard,
}

/// Native listener configuration selected before host acquisition.
struct HostServingConfig<'a, E: Send + 'static, R: Send + Sync + 'static> {
    /// Typed server policy used during startup and serving.
    policy: &'a ServerPolicy<E, R>,
    /// Address supplied to the native listener bind.
    listen: SocketAddr,
    /// HTTP versions selected for native serving.
    protocols: HttpProtocols,
    /// Optional native header-read deadline for HTTP/1.
    http1_header_timeout: Option<Duration>,
    /// Optional native parser and buffer limits.
    prepared_http_limits: Option<PreparedHttpLimits>,
    /// Optional HTTP/2 reset-retention limits.
    prepared_http2_reset_limits: Option<PreparedHttp2ResetLimits>,
    /// Optional connection first-head and idle deadlines.
    prepared_http_timeouts: Option<PreparedHttpTimeouts>,
    /// Prepared connection pool transferred into the running host, when configured.
    endpoint_hosting:
        &'a mut Option<crate::prepared_connection_retention::ConnectionRetentionPoolOwner<E, R>>,
}

/// Borrowed shutdown and scope authorities used while constructing the running host.
struct HostLifecycle<'a, E: Send + 'static, R: Send + Sync + 'static> {
    /// Cancellation signal shared with the serving loop.
    stop: &'a Cancellation,
    /// Prepared host cleanup lease awaiting transfer.
    host_cleanup: &'a mut Option<effect::CleanupFailures<E>>,
    /// Outer host scope retaining serving work.
    scope: &'a Scope<E>,
    /// Native context inherited by the serving loop.
    context: &'a NativeContext,
    /// Selected application environment awaiting transfer to the host.
    env: &'a mut Option<Arc<R>>,
}

/// Runtime resources selected for this invocation of the host.
struct HostInvocationAuthorities<E: Send + 'static, R: Send + Sync + 'static> {
    /// Whether the invocation retained a prepared terminal handler.
    terminal_selected: bool,
    /// Optional prepared cleanup configuration.
    cleanup: Option<effect::PreparedCleanupConfig<E>>,
    /// Optional prepared authority to dispatch native child work.
    native_tasks: Option<Arc<dyn crate::prepared_native_task::NativeTaskDispatch<E, R>>>,
    /// Optional prepared connection-task selector.
    connection_tasks: Option<PreparedConnectionSelectionOwner<E, R>>,
}

/// Synchronous signal guard makes unwinding/abandonment request native shutdown;
/// the registered host/request scope still performs the asynchronous joins.
struct HostStopGuard(Cancellation);
impl Drop for HostStopGuard {
    /// Signal once without performing asynchronous cleanup in a destructor.
    fn drop(&mut self) {
        let _ = self.0.request();
    }
}
/// Preserve a serving failure while joining the canceled use program's cleanup.
fn append_host_cleanup_selected<A, B, E: Send + 'static>(
    primary: Exit<A, E>,
    cleanup: Exit<B, E>,
    rest: Option<effect::CleanupFailures<E>>,
    include_interrupted: bool,
) -> Exit<A, E> {
    let Some(rest) = rest else {
        return match cleanup {
            Exit::Interrupted if include_interrupted => {
                append_cleanup_value(primary, effect::CleanupFailure::ReleaseInterrupted)
            }
            other @ (Exit::Success(_)
            | Exit::Fail(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_)) => append_host_cleanup(primary, other),
        };
    };
    let mut completion = effect::PreparedCleanupAccumulator::from_reserved(primary, rest);
    let cleanup = match cleanup {
        Exit::Success(value) => {
            drop(value);
            Exit::Success(())
        }
        Exit::Interrupted if !include_interrupted => Exit::Success(()),
        Exit::Interrupted => Exit::Interrupted,
        Exit::Fail(error) => Exit::Fail(error),
        Exit::Die(defect) => Exit::Die(defect),
        Exit::FinalizationFailed(mut failure) => {
            if matches!(failure.primary, effect::PrimaryOutcome::WasInterrupted) {
                failure.primary = effect::PrimaryOutcome::Succeeded;
            }
            Exit::FinalizationFailed(failure)
        }
    };
    completion.append_cleanup(cleanup);
    completion.finish()
}

fn append_host_cleanup<A, B, E>(primary: Exit<A, E>, cleanup: Exit<B, E>) -> Exit<A, E> {
    match cleanup {
        Exit::Success(_) | Exit::Interrupted => primary,
        Exit::Fail(error) => {
            append_cleanup_value(primary, effect::CleanupFailure::ReleaseFailure(error))
        }
        Exit::Die(defect) => {
            append_cleanup_value(primary, effect::CleanupFailure::ReleaseDefect(defect))
        }
        Exit::FinalizationFailed(failure) => {
            let mut result = match failure.primary {
                effect::PrimaryOutcome::Succeeded | effect::PrimaryOutcome::WasInterrupted => {
                    primary
                }
                effect::PrimaryOutcome::Failed(error) => {
                    append_cleanup_value(primary, effect::CleanupFailure::ReleaseFailure(error))
                }
                effect::PrimaryOutcome::Defected(defect) => {
                    append_cleanup_value(primary, effect::CleanupFailure::ReleaseDefect(defect))
                }
            };
            result = append_cleanup_value(result, failure.first);
            for failure in failure.rest {
                result = append_cleanup_value(result, failure);
            }
            result
        }
    }
}

/// Drive native futures under the selected Tokio handle on each poll; no enter guard crosses await.
struct NativeIo<F: std::future::Future> {
    /// Native reactor/caller runtime selection.
    handle: tokio::runtime::Handle,
    /// Structurally pinned native future, destroyed in place under the runtime.
    future: std::mem::ManuallyDrop<F>,
}
impl<F: std::future::Future> std::future::Future for NativeIo<F> {
    /// Preserve the native operation's actual result type.
    type Output = F::Output;
    /// Enter the selected reactor only during one native poll.
    fn poll(
        self: std::pin::Pin<&mut Self>,
        context: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        // SAFETY: the inline future is structurally pinned and never moved
        // until its explicit in-place destructor runs.
        let this = unsafe { self.get_unchecked_mut() };
        let _guard = this.handle.enter();
        // SAFETY: this is the unique projection of the pinned future field.
        unsafe { std::pin::Pin::new_unchecked(&mut *this.future) }.poll(context)
    }
}
impl<F: std::future::Future> Drop for NativeIo<F> {
    fn drop(&mut self) {
        let mut failures = effect::__private::CleanupUnwinds::new();
        let mut entered = None;
        let handle = &self.handle;
        failures.capture(|| entered = Some(handle.enter()));
        failures.capture(|| {
            // SAFETY: the field was initialized once and is destroyed in place once,
            // even when reactor entry failed. ManuallyDrop prevents a second drop.
            unsafe {
                std::mem::ManuallyDrop::drop(&mut self.future);
            }
        });
        failures.capture(|| drop(entered));
        failures.finish();
    }
}
/// Wrap a future in caller-selected poll-scoped native reactor access.
const fn native_io<F: std::future::Future>(
    handle: tokio::runtime::Handle,
    future: F,
) -> NativeIo<F> {
    NativeIo {
        handle,
        future: std::mem::ManuallyDrop::new(future),
    }
}
// One immutable Allow value per host/port matching class, prepared at mount.
/// Precomputed method header for one host and optional port matching class.
struct AllowCase {
    /// Hostname used when selecting this header value.
    hostname: String,
    /// Optional port that refines host matching.
    port: Option<u16>,
    /// Prepared Allow header for the matching registered routes.
    value: Option<HeaderValue>,
}
/// Mounted route definitions and their precomputed method headers.
struct RouteCatalogue<E: Send + 'static, R: Send + Sync + 'static> {
    /// Mounted route entries retaining their metadata and endpoints.
    entries: Box<[Arc<crate::route::RouteEntry<E, R>>]>,
    /// Allow header for routes without a more specific matching host case.
    default_allow: Option<HeaderValue>,
    /// Host and port classes with precomputed Allow headers.
    allow_cases: Vec<AllowCase>,
    /// Whether this mounted route pattern (or an enclosing group prefix) contains path captures.
    has_captures: bool,
}
impl<E: Send + 'static, R: Send + Sync + 'static> RouteCatalogue<E, R> {
    fn prepare(
        entries: Vec<Arc<crate::route::RouteEntry<E, R>>>,
        has_captures: bool,
    ) -> Result<Self, ServerError> {
        let mut classes: Vec<(String, Option<u16>)> = Vec::new();
        for entry in &entries {
            for value in &entry.metadata.hosts {
                let mut values = std::iter::once(value);
                let host = <headers::Host as headers::Header>::decode(&mut values)
                    .map_err(|_| ServerError::Configuration("registered Host".into()))?;
                for port in [None, host.port()] {
                    if !classes.iter().any(|(name, existing)| {
                        name.eq_ignore_ascii_case(host.hostname()) && *existing == port
                    }) {
                        classes.push((host.hostname().to_owned(), port));
                    }
                }
            }
        }
        let make_allow = |class: Option<(&str, Option<u16>)>| {
            let mut allowed = std::collections::BTreeSet::new();
            for entry in &entries {
                let matches = entry.metadata.hosts.is_empty()
                    || class.is_some_and(|(hostname, port)| {
                        entry.metadata.hosts.iter().any(|value| {
                            let mut values = std::iter::once(value);
                            <headers::Host as headers::Header>::decode(&mut values).is_ok_and(
                                |host| {
                                    host.hostname().eq_ignore_ascii_case(hostname)
                                        && host.port().is_none_or(|expected| port == Some(expected))
                                },
                            )
                        })
                    });
                if matches {
                    for method in entry.methods.methods() {
                        allowed.insert(method.as_str());
                        if method == Method::GET {
                            allowed.insert("HEAD");
                        }
                    }
                }
            }
            let value =
                HeaderValue::from_str(&allowed.into_iter().collect::<Vec<_>>().join(", ")).ok();
            // Bytes may promote on its first clone; perform that once at startup.
            if let Some(value) = &value {
                drop(value.clone());
            }
            value
        };
        let default_allow = make_allow(None);
        let allow_cases = classes
            .into_iter()
            .map(|(hostname, port)| {
                let value = make_allow(Some((&hostname, port)));
                AllowCase {
                    hostname,
                    port,
                    value,
                }
            })
            .collect();
        Ok(Self {
            entries: entries.into_boxed_slice(),
            default_allow,
            allow_cases,
            has_captures,
        })
    }
    fn allow(&self, request: &http::Request<Body>) -> Option<&HeaderValue> {
        let Some(host) = request_host(request) else {
            return self.default_allow.as_ref();
        };
        let exact = host.port().and_then(|port| {
            self.allow_cases.iter().find(|case| {
                case.port == Some(port) && case.hostname.eq_ignore_ascii_case(host.hostname())
            })
        });
        let fallback = || {
            self.allow_cases.iter().find(|case| {
                case.port.is_none() && case.hostname.eq_ignore_ascii_case(host.hostname())
            })
        };
        exact
            .or_else(fallback)
            .map_or(self.default_allow.as_ref(), |case| case.value.as_ref())
    }
}

fn classify_endpoint_request(
    request: &Request,
    metadata: crate::Registration,
    captures: crate::Captures,
    prepared: bool,
) -> Result<(), MemoryError> {
    request.insert_extension(RouteKind::Endpoint);
    request.insert_extension(metadata);
    request.insert_extension(crate::route::NativeCaptures(captures));
    if !request.with_extensions(|extensions| extensions.get::<ResponseHeaders>().is_some()) {
        if prepared {
            return Err(MemoryError::MissingRuntimeStorage);
        }
        request.insert_extension(ResponseHeaders::default());
    }
    Ok(())
}

type NativeRegistrations<E, R> = BTreeMap<String, Vec<Arc<crate::route::RouteEntry<E, R>>>>;

fn group_native_registrations<E, R>(
    routes: &mut Router<E, R>,
) -> Result<NativeRegistrations<E, R>, ServerError>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let mut grouped = NativeRegistrations::new();
    for mut entry in std::mem::take(&mut routes.entries) {
        validate_registration(&entry.metadata)?;
        let policy = routes.on_error.clone();
        let handler = entry.endpoint.clone();
        let pipeline = routes.pipeline.clone();
        entry.endpoint = Arc::new(move |captures| {
            let mut endpoint =
                endpoint! { source: handler(captures)?, pipe_through: pipeline.clone(), };
            if endpoint.on_error.is_none() {
                endpoint.on_error.clone_from(&policy);
            }
            Ok(endpoint)
        });
        let entry = Arc::new(entry);
        for pattern in &entry.patterns {
            grouped
                .entry(pattern.clone())
                .or_default()
                .push(entry.clone());
        }
    }
    Ok(grouped)
}

fn select_native_registration<'a, E: Send + 'static, R: Send + Sync + 'static>(
    entries: &'a [Arc<crate::route::RouteEntry<E, R>>],
    request: &http::Request<Body>,
    method: &Method,
) -> Option<&'a Arc<crate::route::RouteEntry<E, R>>> {
    entries
        .iter()
        .find(|entry| {
            host_matches(&entry.metadata, request) && entry.methods.methods().contains(method)
        })
        .or_else(|| {
            if *method == Method::HEAD {
                entries.iter().find(|entry| {
                    host_matches(&entry.metadata, request)
                        && entry.methods.methods().contains(&Method::GET)
                })
            } else {
                None
            }
        })
}

fn native_method_mismatch<E: Send + 'static, R: Send + Sync + 'static>(
    catalogue: &RouteCatalogue<E, R>,
    request: &http::Request<Body>,
) -> http::Response<Body> {
    let host_entries = catalogue
        .entries
        .iter()
        .filter(|entry| host_matches(&entry.metadata, request));
    if host_entries.clone().next().is_none() {
        terminal_response(StatusCode::NOT_FOUND)
    } else {
        let mut response = terminal_response(StatusCode::METHOD_NOT_ALLOWED);
        if let Some(allow) = catalogue.allow(request) {
            response
                .headers_mut()
                .insert(http::header::ALLOW, allow.clone());
        }
        response
    }
}

fn reserve_route_bytes<E, R>(
    entry: &crate::route::RouteEntry<E, R>,
    boundary: &Boundary<E, R>,
    request: &http::Request<Body>,
    on_capacity: Option<StaticOverloadReply>,
) -> ControlFlow<http::Response<Body>, Option<crate::prepared_endpoint::EndpointByteLeases>>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    Continue(if let Some(pools) = &entry.byte_pools {
        let Some(slot) = request.extensions().get::<NativeSlotExtension<E, R>>() else {
            return Break(terminal_response(StatusCode::SERVICE_UNAVAILABLE));
        };
        let slot = match &slot.0 {
            Ok(slot) => slot,
            Err(error) => {
                return Break(route_admission_refusal::<E, R>(None, *error, on_capacity));
            }
        };
        match pools.reserve(boundary.request_byte_pools.as_deref()) {
            Ok(leases) => Some(leases),
            Err(error) => {
                return Break(route_admission_refusal(
                    Some(&slot.output),
                    error,
                    on_capacity,
                ));
            }
        }
    } else {
        None
    })
}

fn admit_route_output<E: Send + 'static, R: Send + Sync + 'static>(
    entry: &crate::route::RouteEntry<E, R>,
    request: &http::Request<Body>,
    on_capacity: Option<StaticOverloadReply>,
) -> ControlFlow<http::Response<Body>> {
    if let Some(prepared) = &entry.prepared {
        let Some(slot) = request.extensions().get::<NativeSlotExtension<E, R>>() else {
            return Break(terminal_response(StatusCode::SERVICE_UNAVAILABLE));
        };
        let slot = match &slot.0 {
            Ok(slot) => slot,
            Err(error) => {
                return Break(route_admission_refusal::<E, R>(None, *error, on_capacity));
            }
        };
        let has_front = {
            let state = slot
                .output
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.retention.is_some() && state.terminal.is_some()
        };
        if !has_front {
            return Break(terminal_response(StatusCode::SERVICE_UNAVAILABLE));
        }
        let admission = match prepared.admit_shared() {
            Ok(admission) => admission,
            Err(error) => {
                return Break(route_admission_refusal(
                    Some(&slot.output),
                    error,
                    on_capacity,
                ));
            }
        };
        let origins = match admission.reserve_output_origins() {
            Ok(origins) => origins,
            Err(error) => {
                drop(admission);
                return Break(route_admission_refusal(
                    Some(&slot.output),
                    error,
                    on_capacity,
                ));
            }
        };
        let admission = match admission.into_owned(origins) {
            Ok(admission) => admission,
            Err((_admission, _origins)) => {
                return Break(terminal_response(StatusCode::SERVICE_UNAVAILABLE));
            }
        };
        slot.output
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .admission = Some(admission);
    }
    Continue(())
}

/// Unpublished endpoint input admitted before capturing the native request.
struct PreparedRouteInput<E: Send + 'static, R: Send + Sync + 'static> {
    /// One-shot prepared capture awaiting request input.
    pending: crate::prepared_endpoint::CaptureOnce<E, R>,
    /// Retained bridge used by the selected native endpoint.
    slot: NativeSlotOwner<E, R>,
}

fn admit_route_input<E: Send + 'static, R: Send + Sync + 'static>(
    entry: &crate::route::RouteEntry<E, R>,
    request: &http::Request<Body>,
    on_capacity: Option<StaticOverloadReply>,
) -> ControlFlow<http::Response<Body>, Option<PreparedRouteInput<E, R>>> {
    Continue(if let Some(admit) = &entry.prepared_input {
        let Some(slot) = request.extensions().get::<NativeSlotExtension<E, R>>() else {
            return Break(terminal_response(StatusCode::SERVICE_UNAVAILABLE));
        };
        let slot = match &slot.0 {
            Ok(slot) => slot,
            Err(error) => {
                return Break(route_admission_refusal::<E, R>(None, *error, on_capacity));
            }
        };
        let has_front = {
            let state = slot
                .output
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.retention.is_some() && state.terminal.is_some()
        };
        if !has_front {
            return Break(terminal_response(StatusCode::SERVICE_UNAVAILABLE));
        }
        match admit() {
            Ok(pending) => match slot.try_clone() {
                Ok(slot) => Some(PreparedRouteInput { pending, slot }),
                Err(error) => {
                    return Break(route_admission_refusal(
                        Some(&slot.output),
                        error,
                        on_capacity,
                    ));
                }
            },
            Err(error) => {
                return Break(route_admission_refusal(
                    Some(&slot.output),
                    error,
                    on_capacity,
                ));
            }
        }
    } else {
        None
    })
}

fn select_route_endpoint<E: Send + 'static, R: Send + Sync + 'static>(
    entry: &crate::route::RouteEntry<E, R>,
    input_pending: Option<PreparedRouteInput<E, R>>,
    captures: crate::Captures,
) -> (crate::Captures, Result<Endpoint<E, R>, ServerError>) {
    if let Some(PreparedRouteInput { pending, slot }) = input_pending {
        let (captures, admission) = pending.call(captures);
        let endpoint = match admission {
            Ok(admission) => {
                slot.output
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .admission = Some(crate::prepared_endpoint::PreparedOwnedEndpointAdmission {
                    pending: admission,
                });
                (entry.endpoint)(&captures)
            }
            Err(error) => Err(error),
        };
        (captures, endpoint)
    } else {
        let endpoint = (entry.endpoint)(&captures);
        (captures, endpoint)
    }
}

async fn route_native_request<E, R>(
    catalogue: &RouteCatalogue<E, R>,
    boundary: Arc<Boundary<E, R>>,
    mut request: http::Request<Body>,
) -> Result<http::Response<Body>, Infallible>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let entries = &catalogue.entries;
    let method = request.method().clone();
    let selected = select_native_registration(entries, &request, &method);
    let response = if let Some(entry) = selected {
        let on_capacity = entry.on_capacity.or(boundary.overload_reply);
        let endpoint_bytes = match reserve_route_bytes(entry, &boundary, &request, on_capacity) {
            Continue(leases) => leases,
            Break(response) => return Ok(response),
        };
        if let Break(response) = admit_route_output(entry, &request, on_capacity) {
            return Ok(response);
        }
        let input_pending = match admit_route_input(entry, &request, on_capacity) {
            Continue(pending) => pending,
            Break(response) => return Ok(response),
        };
        let (mut parts, body) = request.into_parts();
        let extracted_path = if catalogue.has_captures {
            axum::extract::Path::<BTreeMap<String, String>>::from_request_parts(&mut parts, &())
                .await
        } else {
            Ok(axum::extract::Path(BTreeMap::new()))
        };
        #[cfg(feature = "websocket")]
        if entry
            .metadata
            .extensions
            .get::<crate::websocket::WebSocketRoute>()
            .is_some()
            && let Ok(upgrade) =
                axum::extract::ws::WebSocketUpgrade::from_request_parts(&mut parts, &()).await
        {
            let slot = match boundary.request_controls.as_deref() {
                Some(controls) => match controls.reserve_upgrade_slot(upgrade) {
                    Ok(slot) => slot,
                    Err(error) => return Ok(admission_refusal(error, on_capacity)),
                },
                None if boundary.is_prepared() => {
                    return Ok(admission_refusal(
                        MemoryError::MissingRuntimeStorage,
                        on_capacity,
                    ));
                }
                None => crate::websocket::UpgradeSlot::ordinary(upgrade),
            };
            parts.extensions.insert(slot);
        }
        request = http::Request::from_parts(parts, body);
        match extracted_path {
            Ok(axum::extract::Path(captures)) => {
                boundary
                    .dispatch(
                        request,
                        |captures| select_route_endpoint(entry, input_pending, captures),
                        entry.metadata.clone(),
                        captures,
                        EndpointDispatchResources {
                            on_capacity,
                            bytes: endpoint_bytes,
                        },
                    )
                    .await
            }
            Err(_) => terminal_response(StatusCode::BAD_REQUEST),
        }
    } else {
        native_method_mismatch(catalogue, &request)
    };
    Ok::<_, Infallible>(response)
}

/// Mount native method/path registrations once, retaining typed metadata before requests arrive.
fn mount<E, R>(
    routes: Router<E, R>,
    boundary: Arc<Boundary<E, R>>,
) -> Result<axum::Router, ServerError>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    mount_with_prefix(routes, boundary, false)
}

fn mount_with_prefix<E, R>(
    mut routes: Router<E, R>,
    boundary: Arc<Boundary<E, R>>,
    parent_has_captures: bool,
) -> Result<axum::Router, ServerError>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let grouped = group_native_registrations(&mut routes)?;
    let mut native_router = axum::Router::new();
    for (pattern, entries) in grouped {
        let has_captures = parent_has_captures || pattern.contains('{');
        let catalogue = Arc::new(RouteCatalogue::prepare(entries, has_captures)?);
        let boundary = boundary.clone();
        let service = service_fn(move |request| {
            let catalogue = catalogue.clone();
            let boundary = boundary.clone();
            async move { route_native_request(&catalogue, boundary, request).await }
        });
        native_router = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            native_router.route_service(&pattern, service)
        }))
        .map_err(|_| ServerError::Configuration("native route registration conflict".into()))?;
    }
    for group in routes.groups {
        let mut child = *group.child;
        child.pipeline = pipeline! { source: routes.pipeline.clone(), include: child.pipeline, };
        if child.on_error.is_none() {
            child.on_error.clone_from(&routes.on_error);
        }
        let child_has_captures = parent_has_captures || group.prefix.contains('{');
        let child = mount_with_prefix(child, boundary.clone(), child_has_captures)?;
        native_router = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            native_router.nest(&group.prefix, child)
        }))
        .map_err(|_| ServerError::Configuration("native route group conflict".into()))?;
    }
    if let Some(mut endpoint) = routes.fallback {
        endpoint = endpoint! { source: endpoint, pipe_through: routes.pipeline.clone(), };
        if endpoint.on_error.is_none() {
            endpoint.on_error.clone_from(&routes.on_error);
        }
        let owner = boundary;
        native_router = native_router.fallback_service(service_fn(move |request| {
            let owner = owner.clone();
            let endpoint = endpoint.clone();
            async move {
                let registered = registered! { endpoint: endpoint, };
                let on_capacity = owner.overload_reply;
                Ok::<_, Infallible>(
                    owner
                        .dispatch(
                            request,
                            move |captures| (captures, Ok(registered.endpoint)),
                            registered.metadata,
                            BTreeMap::new(),
                            EndpointDispatchResources {
                                on_capacity,
                                bytes: None,
                            },
                        )
                        .await,
                )
            }
        }));
    }
    for configure in routes.native {
        native_router = configure(native_router)?;
    }
    Ok(native_router)
}
/// Match concrete registered media types using native MIME syntax and case-insensitive bases.
fn media_matches(expected: &HeaderValue, actual: &HeaderValue) -> bool {
    let expected = expected
        .to_str()
        .ok()
        .and_then(|value| crate::reply::media_parts(value).ok());
    let actual = actual
        .to_str()
        .ok()
        .and_then(|value| crate::reply::media_parts(value).ok());
    match (expected, actual) {
        (Some(expected), Some(actual)) => expected.accepts(&actual),
        _ => false,
    }
}
/// Validate registration conventions before native serving can be started.
fn validate_registration(metadata: &crate::Registration) -> Result<(), ServerError> {
    for value in metadata.accepts.iter().chain(&metadata.produces) {
        let mut values = std::iter::once(value);
        <headers::ContentType as headers::Header>::decode(&mut values)
            .map_err(|_| ServerError::Configuration("registered media type".into()))?;
        if value.as_bytes().contains(&b'*') {
            return Err(ServerError::Configuration(
                "registered media type must be concrete".into(),
            ));
        }
    }
    for value in &metadata.hosts {
        let mut values = std::iter::once(value);
        <headers::Host as headers::Header>::decode(&mut values)
            .map_err(|_| ServerError::Configuration("registered Host".into()))?;
    }
    Ok(())
}
/// Decode the same request authority used by host restrictions. Duplicate Host
/// values reject constrained registrations even when URI authority exists.
fn request_host(request: &http::Request<Body>) -> Option<headers::Host> {
    if request.headers().get_all(http::header::HOST).iter().count() > 1 {
        return None;
    }
    request
        .uri()
        .authority()
        .map(|authority| headers::Host::from(authority.clone()))
        .or_else(|| {
            let mut values = request.headers().get_all(http::header::HOST).iter();
            <headers::Host as headers::Header>::decode(&mut values).ok()
        })
}
/// Native host restrictions compare authority names and optional explicitly declared ports.
fn host_matches(metadata: &crate::Registration, request: &http::Request<Body>) -> bool {
    if metadata.hosts.is_empty() {
        return true;
    }
    request_host(request).is_some_and(|actual| {
        metadata.hosts.iter().any(|expected| {
            let mut values = std::iter::once(expected);
            <headers::Host as headers::Header>::decode(&mut values).is_ok_and(|expected| {
                expected.hostname().eq_ignore_ascii_case(actual.hostname())
                    && expected
                        .port()
                        .is_none_or(|port| actual.port() == Some(port))
            })
        })
    })
}

/// Retain generic failed-use outcomes plus shutdown cleanup failures without copying A or E.
fn append_cleanup_value<A, E>(
    primary: Exit<A, E>,
    failure: effect::CleanupFailure<E>,
) -> Exit<A, E> {
    match primary {
        Exit::FinalizationFailed(mut finalization) => {
            finalization.rest.push(failure);
            Exit::FinalizationFailed(finalization)
        }
        Exit::Success(_) => Exit::FinalizationFailed(effect::Finalization {
            primary: effect::PrimaryOutcome::Succeeded,
            first: failure,
            rest: effect::CleanupFailures::default(),
        }),
        Exit::Fail(error) => Exit::FinalizationFailed(effect::Finalization {
            primary: effect::PrimaryOutcome::Failed(error),
            first: failure,
            rest: effect::CleanupFailures::default(),
        }),
        Exit::Die(defect) => Exit::FinalizationFailed(effect::Finalization {
            primary: effect::PrimaryOutcome::Defected(defect),
            first: failure,
            rest: effect::CleanupFailures::default(),
        }),
        Exit::Interrupted => Exit::FinalizationFailed(effect::Finalization {
            primary: effect::PrimaryOutcome::WasInterrupted,
            first: failure,
            rest: effect::CleanupFailures::default(),
        }),
    }
}

/// Typed macro conversion for extracted environment resolvers and prebuilt bindings.
pub trait IntoRequestBinding<E: Send + 'static, R: Send + Sync + 'static> {
    /// Retain the resolver as an inert reusable description.
    fn into_binding(self) -> RequestBinding<E, R>;
}
impl<E: Send + 'static, R: Send + Sync + 'static> IntoRequestBinding<E, R>
    for RequestBinding<E, R>
{
    /// A prebuilt binding already preserves the selected environment boundary.
    fn into_binding(self) -> Self {
        self
    }
}
impl<E, R, F> IntoRequestBinding<E, R> for F
where
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(Request) -> Effect<Arc<R>, E, R> + Send + Sync + 'static,
{
    /// Extracted callbacks are selected once and remain lazy until a request arrives.
    fn into_binding(self) -> RequestBinding<E, R> {
        crate::server! { request_binding; body: self, }
    }
}

/// Native response observers cannot abandon admitted work while request/body scopes remain active.
struct RequestDisconnect {
    /// Fresh native request cancellation owner.
    request: Request,
    /// Ownership transfers to the response body once a response is observed.
    armed: bool,
}
impl Drop for RequestDisconnect {
    /// Dropping the native service future signals cancellation to its retained managed driver.
    fn drop(&mut self) {
        if self.armed {
            let _ = self.request.cancellation().request();
        }
    }
}

/// Apply the same explicitly selected HTTP/1 timer to both native serving paths.
fn configure_http1_header_timeout<X>(
    builder: &mut hyper_util::server::conn::auto::Builder<X>,
    timeout: Option<Duration>,
) {
    #[cfg(feature = "http1")]
    if let Some(timeout) = timeout {
        // Hyper's timer returns boxed sleeps; this is ordinary native runtime storage.
        builder
            .http1()
            .timer(hyper_util::rt::TokioTimer::new())
            .header_read_timeout(timeout);
    }
    #[cfg(not(feature = "http1"))]
    let _ = (builder, timeout);
}

// Apply only explicitly selected controls; the native builder still owns its storage.
fn configure_prepared_http_limits<X>(
    builder: &mut hyper_util::server::conn::auto::Builder<X>,
    limits: Option<PreparedHttpLimits>,
    resets: Option<PreparedHttp2ResetLimits>,
) {
    #[cfg(feature = "http1")]
    if let Some(limit) = limits.and_then(|value| value.http1) {
        builder
            .http1()
            .max_headers(limit.max_headers)
            .max_buf_size(limit.read_buffer_bytes);
    }
    #[cfg(feature = "http2")]
    if let Some(limit) = limits.and_then(|value| value.http2) {
        builder
            .http2()
            .adaptive_window(false)
            .max_header_list_size(limit.max_header_list_bytes)
            .max_frame_size(limit.max_frame_bytes)
            .initial_stream_window_size(limit.stream_window_bytes)
            .initial_connection_window_size(limit.connection_window_bytes)
            .max_send_buf_size(limit.max_send_buffer_bytes);
    }
    #[cfg(feature = "http2")]
    if let Some(resets) = resets {
        builder
            .http2()
            .max_pending_accept_reset_streams(Some(resets.pending_accept_resets))
            .max_local_error_reset_streams(Some(resets.local_error_resets));
    }
    #[cfg(not(feature = "http2"))]
    let _ = resets;
    #[cfg(not(any(feature = "http1", feature = "http2")))]
    let _ = (builder, limits);
}

// Socket activity is stored in the already reserved connection record.
/// Native socket that records positive-byte activity in its connection record.
struct MonitoredSocket<E: Send + 'static, R: Send + Sync + 'static> {
    /// Underlying native TCP stream.
    socket: tokio::net::TcpStream,
    /// Optional admitted connection record receiving network activity.
    progress: Option<crate::prepared_connection_retention::ConnectionHandle<E, R>>,
    /// Configured idle duration passed to activity updates.
    idle: Option<Duration>,
}
// The socket is Unpin and the retained metadata handle is never structurally pinned.
impl<E: Send + 'static, R: Send + Sync + 'static> Unpin for MonitoredSocket<E, R> {}
impl<E: Send + 'static, R: Send + Sync + 'static> tokio::io::AsyncRead for MonitoredSocket<E, R> {
    fn poll_read(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        let before = buf.filled().len();
        let result = std::pin::Pin::new(&mut self.socket).poll_read(cx, buf);
        if matches!(&result, std::task::Poll::Ready(Ok(())))
            && buf.filled().len() > before
            && let Some(progress) = &self.progress
        {
            progress.activity(self.idle);
        }
        result
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> tokio::io::AsyncWrite for MonitoredSocket<E, R> {
    fn poll_write(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &[u8],
    ) -> std::task::Poll<std::io::Result<usize>> {
        let result = std::pin::Pin::new(&mut self.socket).poll_write(cx, buf);
        if matches!(&result, std::task::Poll::Ready(Ok(count)) if *count > 0)
            && let Some(progress) = &self.progress
        {
            progress.activity(self.idle);
        }
        result
    }
    fn poll_write_vectored(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        bufs: &[std::io::IoSlice<'_>],
    ) -> std::task::Poll<std::io::Result<usize>> {
        let result = std::pin::Pin::new(&mut self.socket).poll_write_vectored(cx, bufs);
        if matches!(&result, std::task::Poll::Ready(Ok(count)) if *count > 0)
            && let Some(progress) = &self.progress
        {
            progress.activity(self.idle);
        }
        result
    }
    fn is_write_vectored(&self) -> bool {
        self.socket.is_write_vectored()
    }
    fn poll_flush(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.socket).poll_flush(cx)
    }
    fn poll_shutdown(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.socket).poll_shutdown(cx)
    }
}
fn connection_deadline<E: Send + 'static, R: Send + Sync + 'static>(
    handle: &crate::prepared_connection_retention::ConnectionHandle<E, R>,
    timeouts: Option<PreparedHttpTimeouts>,
) -> Result<Option<(tokio::time::Instant, &'static str)>, ()> {
    let Some(timeouts) = timeouts else {
        return Ok(None);
    };
    let (accepted, last, first_head) = handle.progress().ok_or(())?;
    let first = match timeouts.first_head {
        Some(duration) => {
            let at = accepted.checked_add(duration).ok_or(())?;
            if first_head.is_some_and(|observed| observed < at) {
                None
            } else {
                Some((at, "HTTP first head deadline"))
            }
        }
        None => None,
    };
    let idle = match timeouts.idle {
        Some(duration) => Some((
            last.checked_add(duration).ok_or(())?,
            "HTTP network idle deadline",
        )),
        None => None,
    };
    Ok(match (first, idle) {
        (Some(a), Some(b)) => Some(if a.0 <= b.0 { a } else { b }),
        (Some(a), None) | (None, Some(a)) => Some(a),
        (None, None) => None,
    })
}
fn poll_native_task_receipts<E: Send + 'static, R: Send + Sync + 'static>(
    tasks: Option<&dyn crate::prepared_native_task::NativeTaskDispatch<E, R>>,
    handle: &crate::prepared_connection_retention::ConnectionHandle<E, R>,
    cx: &mut std::task::Context<'_>,
    outcomes: &mut effect::PreparedCleanupAccumulator<(), E>,
) -> std::task::Poll<()> {
    let Some(tasks) = tasks else {
        return std::task::Poll::Ready(());
    };
    loop {
        match tasks.poll_connection(handle, cx) {
            std::task::Poll::Ready(Some(defect)) => outcomes.append_cleanup(Exit::Die(defect)),
            std::task::Poll::Ready(None) => return std::task::Poll::Ready(()),
            std::task::Poll::Pending => return std::task::Poll::Pending,
        }
    }
}

/// Prepared owners used to drive and retire a native connection.
struct TrackedConnectionRuntime<E: Send + 'static, R: Send + Sync + 'static> {
    /// Application mapper for transport and admission failures.
    map: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    /// Admitted connection record retained through native children.
    handle: crate::prepared_connection_retention::ConnectionHandle<E, R>,
    /// Runtime used for native socket and child polling.
    reactor: tokio::runtime::Handle,
    /// Prepared cleanup capacity for native connection retirement phases.
    cleanup: (effect::CleanupFailures<E>, effect::CleanupFailures<E>),
    /// Startup pool from which nested native guards are admitted.
    retention: crate::prepared_connection_retention::ConnectionRetentionPoolOwner<E, R>,
    /// Optional prepared execution context for the selected connection.
    prepared_context: Option<effect::__private::prepared_graph::FutureContext<E>>,
}

fn tracked_connection_service<E, R>(
    router: axum::Router,
    boundary: Arc<Boundary<E, R>>,
    prepared_http_timeouts: Option<PreparedHttpTimeouts>,
    service_tracking: crate::prepared_connection_retention::TrackedExecutor<E, R>,
    queue_stop: Option<Cancellation>,
    peer: SocketAddr,
) -> impl hyper::service::Service<
    http::Request<hyper::body::Incoming>,
    Response = http::Response<crate::prepared_transport_body::TransportBody<E, R>>,
    Error = Infallible,
    Future: Send,
>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    hyper::service::service_fn(move |mut request: http::Request<hyper::body::Incoming>| {
        let late = prepared_http_timeouts.is_some_and(|timeouts| {
            service_tracking.first_head(timeouts.first_head, timeouts.idle)
        });
        let fast_dispatch = boundary.can_fast_dispatch();
        let immediate = (!late && queue_stop.is_none()).then(|| {
            if fast_dispatch {
                FastRequestAdmission::reserve(&service_tracking, &boundary, None)
                    .map(TrackedAdmission::Fast)
            } else {
                PreparedRequestAdmission::reserve(&service_tracking, &boundary, None)
                    .map(TrackedAdmission::Full)
            }
        });
        let tracking = service_tracking.clone();
        let boundary = boundary.clone();
        let queue_stop = queue_stop.as_ref().map(Cancellation::try_clone).transpose();
        let router = router.clone();
        async move {
            // Until a queued request is granted a permit, Hyper's Incoming is
            // untouched. Dropping the service future unlinks its FIFO entry.
            let admission = match queue_stop {
                Err(error) => Some(Err(error)),
                Ok(queue_stop) => match (&boundary.request_queue, queue_stop.as_ref()) {
                    (Some(queue), Some(stop)) if !late => {
                        Some(queue.admit(stop).await.and_then(|permit| {
                            if fast_dispatch {
                                FastRequestAdmission::reserve(&tracking, &boundary, Some(permit))
                                    .map(TrackedAdmission::Fast)
                            } else {
                                PreparedRequestAdmission::reserve(
                                    &tracking,
                                    &boundary,
                                    Some(permit),
                                )
                                .map(TrackedAdmission::Full)
                            }
                        }))
                    }
                    _ => immediate,
                },
            };
            let (response, origin) = match admission {
                Some(Ok(TrackedAdmission::Fast(admission))) => {
                    request.extensions_mut().insert(tracking);
                    request.extensions_mut().insert(peer);
                    boundary
                        .dispatch_native_fast(request.map(Body::new), router, Some(admission))
                        .await
                }
                Some(Ok(TrackedAdmission::Full(admission))) => {
                    request.extensions_mut().insert(tracking);
                    request.extensions_mut().insert(peer);
                    boundary
                        .dispatch_native(request.map(Body::new), router, Some(admission))
                        .await
                }
                Some(Err(error)) => (admission_refusal(error, boundary.overload_reply), None),
                None => (terminal_response(StatusCode::SERVICE_UNAVAILABLE), None),
            };
            let response = response.map(|body| match origin {
                Some(origin) => crate::prepared_transport_body::TransportBody::Prepared(
                    crate::prepared_transport_body::PreparedTransportBody::new(body, origin),
                ),
                None => crate::prepared_transport_body::TransportBody::Ordinary(body),
            });
            Ok::<_, Infallible>(response)
        }
    })
}

enum ConnectionAction<T> {
    Native(T),
    Stop,
    Cancelled,
    Refused(crate::prepared_connection_retention::ConnectionRefusal),
    Limit(&'static str),
}

/// State required to poll tracked transport and receipt retirement together.
struct TrackedPoll<'a, E: Send + 'static, R: Send + Sync + 'static, N, Refresh> {
    /// Pinned waiter for changes in tracked native task state.
    notification: std::pin::Pin<&'a mut N>,
    /// Factory for replacing a completed task-state notification.
    refresh: Refresh,
    /// Optional selected dispatcher holding native task receipts.
    tasks: Option<&'a dyn crate::prepared_native_task::NativeTaskDispatch<E, R>>,
    /// Connection identity used to select the relevant child receipts.
    handle: &'a crate::prepared_connection_retention::ConnectionHandle<E, R>,
    /// Accumulator receiving native task defects and cleanup exits.
    outcomes: &'a mut effect::PreparedCleanupAccumulator<(), E>,
    /// Optional first-head and idle deadlines applied to transport polling.
    timeouts: Option<PreparedHttpTimeouts>,
}

impl<E, R, N, Refresh> TrackedPoll<'_, E, R, N, Refresh>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
    N: Future<Output = ()>,
    Refresh: FnMut() -> N,
{
    // Keep the pinned notification across Pending; register its successor before receipt scans.
    fn poll_notice(&mut self, cx: &mut std::task::Context<'_>) {
        if self.tasks.is_some() && self.notification.as_mut().poll(cx).is_ready() {
            self.notification.as_mut().set((self.refresh)());
            if self.notification.as_mut().poll(cx).is_ready() {
                cx.waker().wake_by_ref();
            }
        }
    }

    fn poll_transport<C: Future>(
        &mut self,
        mut connection: std::pin::Pin<&mut C>,
        mut sleep: std::pin::Pin<&mut Option<tokio::time::Sleep>>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<ConnectionAction<C::Output>> {
        self.poll_notice(cx);
        let _ = poll_native_task_receipts(self.tasks, self.handle, cx, self.outcomes);
        let Ok(before) = connection_deadline(self.handle, self.timeouts) else {
            return std::task::Poll::Ready(ConnectionAction::Limit(
                "HTTP connection deadline exceeds clock range",
            ));
        };
        if let Some((at, label)) = before
            && tokio::time::Instant::now() >= at
        {
            return std::task::Poll::Ready(ConnectionAction::Limit(label));
        }
        let native = connection.as_mut().poll(cx);
        let _ = poll_native_task_receipts(self.tasks, self.handle, cx, self.outcomes);
        let Ok(next) = connection_deadline(self.handle, self.timeouts) else {
            return std::task::Poll::Ready(ConnectionAction::Limit(
                "HTTP connection deadline exceeds clock range",
            ));
        };
        if let Some((at, label)) = next
            && tokio::time::Instant::now() >= at
        {
            return std::task::Poll::Ready(ConnectionAction::Limit(label));
        }
        if let std::task::Poll::Ready(result) = native {
            return std::task::Poll::Ready(ConnectionAction::Native(result));
        }
        if let Some((at, label)) = next
            && let Some(mut timer) = sleep.as_mut().as_pin_mut()
        {
            if timer.deadline() != at {
                timer.as_mut().reset(at);
            }
            if timer.poll(cx).is_ready() {
                return std::task::Poll::Ready(ConnectionAction::Limit(label));
            }
        }
        std::task::Poll::Pending
    }

    fn poll_drain<C: Future>(
        &mut self,
        mut connection: std::pin::Pin<&mut C>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<C::Output> {
        self.poll_notice(cx);
        let _ = poll_native_task_receipts(self.tasks, self.handle, cx, self.outcomes);
        let result = connection.as_mut().poll(cx);
        let _ = poll_native_task_receipts(self.tasks, self.handle, cx, self.outcomes);
        result
    }

    async fn settle_children(
        &mut self,
        deadline: Option<tokio::time::Instant>,
        drain: Duration,
        drain_overflow: &mut bool,
    ) -> bool
    where
        N: Send,
        Refresh: Send,
    {
        self.handle.close();
        if let Some(tasks) = self.tasks {
            tasks.cancel_connection(self.handle);
        }
        let until = deadline.or_else(|| tokio::time::Instant::now().checked_add(drain));
        match (until, self.tasks) {
            (Some(until), Some(_)) => {
                tokio::time::timeout_at(until, std::future::poll_fn(|cx| self.poll_children(cx)))
                    .await
                    .is_err()
            }
            (Some(until), None) => tokio::time::timeout_at(until, self.handle.children_retired())
                .await
                .is_err(),
            (None, _) => {
                *drain_overflow = true;
                false
            }
        }
    }

    fn poll_children(&mut self, cx: &mut std::task::Context<'_>) -> std::task::Poll<()> {
        self.poll_notice(cx);
        let tasks_done =
            poll_native_task_receipts(self.tasks, self.handle, cx, self.outcomes).is_ready();
        if tasks_done && self.handle.children_are_retired() {
            std::task::Poll::Ready(())
        } else {
            std::task::Poll::Pending
        }
    }
}

fn poll_prepared_connection_cancellation<E: Send + 'static>(
    prepared_context: &mut Option<effect::__private::prepared_graph::FutureContext<E>>,
    cx: &mut std::task::Context<'_>,
) -> std::task::Poll<()> {
    let Some(context) = prepared_context.as_mut() else {
        return std::task::Poll::Pending;
    };
    if context.is_requested() {
        return std::task::Poll::Ready(());
    }
    let observed = context.poll_cancelled(cx).is_ready();
    if observed || context.is_requested() {
        std::task::Poll::Ready(())
    } else {
        std::task::Poll::Pending
    }
}

fn tracked_native_outcome<E, X>(
    result: Option<Result<(), X>>,
    limit: Option<&'static str>,
    drain_overflow: bool,
    map: &dyn Fn(ServerError) -> E,
) -> Exit<(), E>
where
    X: std::fmt::Display,
{
    match (limit, result) {
        (Some(reason), _) => Exit::Fail(map(ServerError::Limit(reason.into()))),
        (None, Some(Ok(()))) => Exit::Success(()),
        (None, None) if drain_overflow => Exit::Fail(map(ServerError::Limit(
            "HTTP drain deadline exceeds clock range".into(),
        ))),
        (None, None) => Exit::Fail(map(ServerError::Limit(
            "HTTP connection drain deadline".into(),
        ))),
        (None, Some(Err(error))) => {
            Exit::Fail(map(ServerError::Transport(Defect::new(error.to_string()))))
        }
    }
}

fn tracked_connection_primary<E: Send + 'static, R: Send + Sync + 'static>(
    native: Exit<(), E>,
    refusal: Option<crate::prepared_connection_retention::ConnectionRefusal>,
    interrupted: bool,
    handle: &crate::prepared_connection_retention::ConnectionHandle<E, R>,
    map: &dyn Fn(ServerError) -> E,
) -> (Exit<(), E>, Option<Exit<(), E>>) {
    match refusal.or_else(|| handle.refusal()) {
        Some(error) => {
            let refusal = match error {
                crate::prepared_connection_retention::ConnectionRefusal::Memory(error) => {
                    ServerError::Memory(error)
                }
                crate::prepared_connection_retention::ConnectionRefusal::Provider(error) => {
                    ServerError::Provider(error)
                }
            };
            (Exit::Fail(map(refusal)), Some(native))
        }
        None if interrupted => (Exit::Interrupted, Some(native)),
        None => (native, None),
    }
}

fn finish_tracked_connection<E: Send + 'static>(
    mut completion: effect::PreparedCleanupAccumulator<(), E>,
    drain_overflow: bool,
    native_range_primary: bool,
    children_timed_out: bool,
    map: &dyn Fn(ServerError) -> E,
) -> Exit<(), E> {
    if drain_overflow && !native_range_primary {
        completion.append_cleanup(Exit::Fail(map(ServerError::Limit(
            "HTTP drain deadline exceeds clock range".into(),
        ))));
    }
    if children_timed_out {
        completion.append_cleanup(Exit::Fail(map(ServerError::Limit(
            "HTTP child drain deadline".into(),
        ))));
    }
    completion.finish()
}

fn tracked_connection_builder<E, R>(
    executor: crate::prepared_connection_retention::TrackedExecutor<E, R>,
    handle: &crate::prepared_connection_retention::ConnectionHandle<E, R>,
    protocols: HttpProtocols,
    http1_header_timeout: Option<Duration>,
    prepared_http_limits: Option<PreparedHttpLimits>,
    prepared_http2_reset_limits: Option<PreparedHttp2ResetLimits>,
    map: &dyn Fn(ServerError) -> E,
) -> Exit<
    hyper_util::server::conn::auto::Builder<
        crate::prepared_connection_retention::TrackedExecutor<E, R>,
    >,
    E,
>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    // Protocol-specific branches use these parameters under different feature combinations.
    let _ = (handle, map);
    let mut builder = hyper_util::server::conn::auto::Builder::new(executor);
    configure_http1_header_timeout(&mut builder, http1_header_timeout);
    configure_prepared_http_limits(
        &mut builder,
        prepared_http_limits,
        prepared_http2_reset_limits,
    );
    #[cfg(feature = "http2")]
    builder
        .http2()
        .max_concurrent_streams(handle.http2_max_streams());
    let builder = match protocols {
        #[cfg(feature = "http1")]
        HttpProtocols::Http1 => builder.http1_only(),
        #[cfg(feature = "http2")]
        HttpProtocols::Http2 => builder.http2_only(),
        HttpProtocols::Http1And2 => builder,
        #[cfg(not(feature = "http1"))]
        HttpProtocols::Http1 => {
            return Exit::Fail(map(ServerError::Configuration("HTTP/1 disabled".into())));
        }
        #[cfg(not(feature = "http2"))]
        HttpProtocols::Http2 => {
            return Exit::Fail(map(ServerError::Configuration("HTTP/2 disabled".into())));
        }
    };
    Exit::Success(builder)
}

struct TrackedTransportSettlement {
    result: Option<Result<(), Box<dyn std::error::Error + Send + Sync>>>,
    interrupted: bool,
    drain_overflow: bool,
    limit: Option<&'static str>,
    deadline: Option<tokio::time::Instant>,
    refusal: Option<crate::prepared_connection_retention::ConnectionRefusal>,
}

async fn drive_tracked_transport<E, R, S, N, Refresh>(
    builder: &hyper_util::server::conn::auto::Builder<
        crate::prepared_connection_retention::TrackedExecutor<E, R>,
    >,
    socket: MonitoredSocket<E, R>,
    service: S,
    tracked_poll: &mut TrackedPoll<'_, E, R, N, Refresh>,
    cancellation: (
        &Cancellation,
        &mut Option<effect::__private::prepared_graph::FutureContext<E>>,
    ),
    timing: (Option<(tokio::time::Instant, &'static str)>, Duration),
) -> TrackedTransportSettlement
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
    S: hyper::service::Service<
            http::Request<hyper::body::Incoming>,
            Response = http::Response<crate::prepared_transport_body::TransportBody<E, R>>,
            Error = Infallible,
        > + Send
        + 'static,
    S::Future: Send,
    N: Future<Output = ()> + Send,
    Refresh: FnMut() -> N + Send,
{
    let (stop, prepared_context) = cancellation;
    let (initial_deadline, drain) = timing;
    let handle = tracked_poll.handle;
    let mut refusal = None;
    let mut deadline = None;
    let mut limit = None;
    let mut drain_overflow = false;
    let mut interrupted = false;
    let result = {
        let connection =
            builder.serve_connection_with_upgrades(hyper_util::rt::TokioIo::new(socket), service);
        pin!(connection);
        let sleep = initial_deadline.map(|(at, _)| tokio::time::sleep_until(at));
        pin!(sleep);
        let action = select! {
            result = std::future::poll_fn(|cx| {
                tracked_poll.poll_transport(connection.as_mut(), sleep.as_mut(), cx)
            }) => result,
            stopped = stop.cancelled() => match stopped {
                Ok(()) => ConnectionAction::Stop,
                Err(error) => ConnectionAction::Refused(
                    crate::prepared_connection_retention::ConnectionRefusal::Memory(error),
                ),
            },
            () = std::future::poll_fn(|cx| {
                poll_prepared_connection_cancellation(prepared_context, cx)
            }) => ConnectionAction::Cancelled,
            error = handle.refused() => ConnectionAction::Refused(error),
        };
        match action {
            ConnectionAction::Native(result) => Some(result),
            ConnectionAction::Limit(reason) => {
                limit = Some(reason);
                None
            }
            ConnectionAction::Stop | ConnectionAction::Cancelled | ConnectionAction::Refused(_) => {
                interrupted = matches!(action, ConnectionAction::Cancelled);
                if let ConnectionAction::Refused(error) = action {
                    refusal = Some(error);
                }
                if let Some(until) = tokio::time::Instant::now().checked_add(drain) {
                    deadline = Some(until);
                    connection.as_mut().graceful_shutdown();
                    tokio::time::timeout_at(
                        until,
                        std::future::poll_fn(|cx| tracked_poll.poll_drain(connection.as_mut(), cx)),
                    )
                    .await
                    .ok()
                } else {
                    drain_overflow = true;
                    None
                }
            }
        }
    };
    TrackedTransportSettlement {
        result,
        interrupted,
        drain_overflow,
        limit,
        deadline,
        refusal,
    }
}

struct TrackedConnectionSettings<'a> {
    protocols: HttpProtocols,
    http1_header_timeout: Option<Duration>,
    prepared_http_limits: Option<PreparedHttpLimits>,
    prepared_http2_reset_limits: Option<PreparedHttp2ResetLimits>,
    prepared_http_timeouts: Option<PreparedHttpTimeouts>,
    stop: &'a Cancellation,
}

// Preserve retirement order of the original separately declared setup owners.
struct TrackedConnectionSetup<E: Send + 'static, R: Send + Sync + 'static> {
    queue_stop: Option<Cancellation>,
    tasks: Option<Arc<dyn crate::prepared_native_task::NativeTaskDispatch<E, R>>>,
    builder: hyper_util::server::conn::auto::Builder<
        crate::prepared_connection_retention::TrackedExecutor<E, R>,
    >,
    initial_deadline: Option<(tokio::time::Instant, &'static str)>,
    socket_progress: Option<crate::prepared_connection_retention::ConnectionHandle<E, R>>,
    service_tracking: crate::prepared_connection_retention::TrackedExecutor<E, R>,
}

fn setup_tracked_connection<E, R>(
    executor_handle: crate::prepared_connection_retention::ConnectionHandle<E, R>,
    handle: &crate::prepared_connection_retention::ConnectionHandle<E, R>,
    boundary: &Boundary<E, R>,
    reactor: tokio::runtime::Handle,
    retention: crate::prepared_connection_retention::ConnectionRetentionPoolOwner<E, R>,
    settings: &TrackedConnectionSettings<'_>,
    map: &dyn Fn(ServerError) -> E,
) -> Exit<TrackedConnectionSetup<E, R>, E>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let TrackedConnectionSettings {
        protocols,
        http1_header_timeout,
        prepared_http_limits,
        prepared_http2_reset_limits,
        prepared_http_timeouts,
        stop,
    } = *settings;
    let executor = crate::prepared_connection_retention::TrackedExecutor::new(
        executor_handle,
        reactor,
        boundary.native_tasks.clone(),
        retention,
    );
    let service_tracking = executor.clone();
    let monitoring = prepared_http_timeouts
        .is_some_and(|timeouts| timeouts.first_head.is_some() || timeouts.idle.is_some());
    let socket_progress = if monitoring {
        match handle.try_clone() {
            Ok(value) => Some(value),
            Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
        }
    } else {
        None
    };
    let Ok(initial_deadline) = connection_deadline(handle, prepared_http_timeouts) else {
        return Exit::Fail(map(ServerError::Limit(
            "HTTP connection deadline exceeds clock range".into(),
        )));
    };
    let builder = match tracked_connection_builder(
        executor,
        handle,
        protocols,
        http1_header_timeout,
        prepared_http_limits,
        prepared_http2_reset_limits,
        map,
    )
    .into_failure()
    {
        Ok(builder) => builder,
        Err(failure) => return failure,
    };
    let tasks = boundary.native_tasks.clone();
    let queue_stop = match boundary
        .request_queue
        .as_ref()
        .map(|_| stop.try_clone())
        .transpose()
    {
        Ok(stop) => stop,
        Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
    };
    Exit::Success(TrackedConnectionSetup {
        queue_stop,
        tasks,
        builder,
        initial_deadline,
        socket_progress,
        service_tracking,
    })
}

fn complete_tracked_transport<E: Send + 'static, R: Send + Sync + 'static>(
    refusal_rest: effect::CleanupFailures<E>,
    task_outcomes: effect::PreparedCleanupAccumulator<(), E>,
    transport: TrackedTransportSettlement,
    children_timed_out: bool,
    handle: &crate::prepared_connection_retention::ConnectionHandle<E, R>,
    map: &dyn Fn(ServerError) -> E,
) -> Exit<(), E> {
    let native_range_primary =
        transport.limit.is_none() && transport.result.is_none() && transport.drain_overflow;
    let native = tracked_native_outcome(
        transport.result,
        transport.limit,
        transport.drain_overflow,
        map,
    );
    let (primary, native_secondary) = tracked_connection_primary(
        native,
        transport.refusal,
        transport.interrupted,
        handle,
        map,
    );
    let mut completion = effect::PreparedCleanupAccumulator::from_reserved(primary, refusal_rest);
    if let Some(native) = native_secondary {
        completion.append_cleanup(native);
    }
    completion.append_cleanup(task_outcomes.finish());
    finish_tracked_connection(
        completion,
        transport.drain_overflow,
        native_range_primary,
        children_timed_out,
        map,
    )
}

/// Drive one accepted native connection through tracked child settlement.
async fn serve_tracked_connection<E, R>(
    connection: (tokio::net::TcpStream, SocketAddr),
    router: axum::Router,
    boundary: Arc<Boundary<E, R>>,
    serving: ConnectionServing,
    runtime: TrackedConnectionRuntime<E, R>,
) -> Exit<(), E>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let TrackedConnectionRuntime {
        map,
        handle,
        reactor,
        cleanup,
        retention,
        mut prepared_context,
    } = runtime;
    let (socket, peer) = connection;
    let (
        protocols,
        stop,
        drain,
        http1_header_timeout,
        prepared_http_limits,
        prepared_http2_reset_limits,
        prepared_http_timeouts,
    ) = serving;
    let executor_handle = match handle.try_clone() {
        Ok(value) => value,
        Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
    };
    let setup = match setup_tracked_connection(
        executor_handle,
        &handle,
        &boundary,
        reactor,
        retention,
        &TrackedConnectionSettings {
            protocols,
            http1_header_timeout,
            prepared_http_limits,
            prepared_http2_reset_limits,
            prepared_http_timeouts,
            stop: &stop,
        },
        map.as_ref(),
    )
    .into_failure()
    {
        Ok(setup) => setup,
        Err(failure) => return failure,
    };
    let service = tracked_connection_service(
        router,
        boundary,
        prepared_http_timeouts,
        setup.service_tracking,
        setup.queue_stop,
        peer,
    );
    let (native_rest, refusal_rest) = cleanup;
    let mut task_outcomes =
        effect::PreparedCleanupAccumulator::from_reserved(Exit::Success(()), native_rest);
    let notification = handle.tasks_changed();
    pin!(notification);
    let mut tracked_poll = TrackedPoll {
        notification: notification.as_mut(),
        refresh: || handle.tasks_changed(),
        tasks: setup.tasks.as_deref(),
        handle: &handle,
        outcomes: &mut task_outcomes,
        timeouts: prepared_http_timeouts,
    };
    let socket = MonitoredSocket {
        socket,
        progress: setup.socket_progress,
        idle: prepared_http_timeouts.and_then(|timeouts| timeouts.idle),
    };
    let mut transport = drive_tracked_transport(
        &setup.builder,
        socket,
        service,
        &mut tracked_poll,
        (&stop, &mut prepared_context),
        (setup.initial_deadline, drain),
    )
    .await;
    let children_timed_out = tracked_poll
        .settle_children(transport.deadline, drain, &mut transport.drain_overflow)
        .await;
    complete_tracked_transport(
        refusal_rest,
        task_outcomes,
        transport,
        children_timed_out,
        &handle,
        map.as_ref(),
    )
}

enum ServingCompletion<E: Send + 'static> {
    Ordinary(Exit<(), E>),
    Prepared(effect::PreparedCleanupAccumulator<(), E>),
}
impl<E: Send + 'static> ServingCompletion<E> {
    fn append(&mut self, observed: Exit<(), E>) {
        match self {
            Self::Ordinary(exit) => {
                let primary = std::mem::replace(exit, Exit::Success(()));
                *exit = combine_completion(primary, observed);
            }
            Self::Prepared(completion) => completion.append_cleanup(observed),
        }
    }
    fn prepend(&mut self, primary: Exit<(), E>, spare: &mut Option<effect::CleanupFailures<E>>) {
        let previous = std::mem::replace(self, Self::Ordinary(Exit::Success(()))).finish();
        *self = match spare.take() {
            Some(rest) => {
                let mut completion =
                    effect::PreparedCleanupAccumulator::from_reserved(primary, rest);
                completion.append_cleanup(previous);
                Self::Prepared(completion)
            }
            None => Self::Ordinary(combine_completion(primary, previous)),
        };
    }
    fn finish(self) -> Exit<(), E> {
        match self {
            Self::Ordinary(exit) => exit,
            Self::Prepared(completion) => completion.finish(),
        }
    }
}

// Move raw channel failures out of pool gates before mapping each scalar cause.
fn append_orphan_channel_failure<E: Send + 'static>(
    completion: &mut effect::PreparedCleanupAccumulator<(), E>,
    failure: crate::prepared_streaming_channel::BodyChannelFailure,
    map: &Arc<dyn Fn(ServerError) -> E + Send + Sync>,
) {
    use crate::prepared_streaming_channel::BodyChannelFailure;
    fn append_queue<E: Send + 'static>(
        completion: &mut effect::PreparedCleanupAccumulator<(), E>,
        exit: Exit<(), effect::QueueError>,
        map: &Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    ) {
        fn append_cause<E: Send + 'static>(
            completion: &mut effect::PreparedCleanupAccumulator<(), E>,
            cause: effect::CleanupFailure<effect::QueueError>,
            map: &Arc<dyn Fn(ServerError) -> E + Send + Sync>,
        ) {
            let exit = match cause {
                effect::CleanupFailure::ReleaseFailure(_) => {
                    Exit::Fail(map(ServerError::Disconnected))
                }
                effect::CleanupFailure::ReleaseDefect(defect) => Exit::Die(defect),
                effect::CleanupFailure::ReleaseInterrupted => Exit::Interrupted,
            };
            completion.append_cleanup(exit);
        }
        match exit {
            Exit::Success(()) => {}
            Exit::Fail(_) => completion.append_cleanup(Exit::Fail(map(ServerError::Disconnected))),
            Exit::Die(defect) => completion.append_cleanup(Exit::Die(defect)),
            Exit::Interrupted => completion.append_cleanup(Exit::Interrupted),
            Exit::FinalizationFailed(details) => {
                match details.primary {
                    effect::PrimaryOutcome::Succeeded => {}
                    effect::PrimaryOutcome::Failed(_) => {
                        completion.append_cleanup(Exit::Fail(map(ServerError::Disconnected)));
                    }
                    effect::PrimaryOutcome::Defected(defect) => {
                        completion.append_cleanup(Exit::Die(defect));
                    }
                    effect::PrimaryOutcome::WasInterrupted => {
                        completion.append_cleanup(Exit::Interrupted);
                    }
                }
                append_cause(completion, details.first, map);
                for cause in details.rest {
                    append_cause(completion, cause, map);
                }
            }
        }
    }
    match failure {
        BodyChannelFailure::Queue(exit) => append_queue(completion, exit, map),
        BodyChannelFailure::Memory(error) => {
            completion.append_cleanup(Exit::Fail(map(ServerError::Memory(error))));
        }
        BodyChannelFailure::MemoryWithCleanup { primary, cleanup } => {
            completion.append_cleanup(Exit::Fail(map(ServerError::Memory(primary))));
            append_queue(completion, cleanup, map);
        }
    }
}

// The accepted socket and its already-admitted connection authorities move into
// the scheduled graph only after the graph and its provider are admitted.
struct ConnectionInput<E: Send + 'static, R: Send + Sync + 'static> {
    socket: tokio::net::TcpStream,
    peer: SocketAddr,
    router: axum::Router,
    boundary: Arc<Boundary<E, R>>,
    serving: ConnectionServing,
    map: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    ticket: crate::prepared_connection_retention::ConnectionTicket<E, R>,
    cleanup: (effect::CleanupFailures<E>, effect::CleanupFailures<E>),
    retention: crate::prepared_connection_retention::ConnectionRetentionPoolOwner<E, R>,
    reactor: tokio::runtime::Handle,
}
impl<E: Send + 'static, R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static>
    ConnectionInput<E, R>
{
    async fn run(
        self,
        prepared_context: Option<effect::__private::prepared_graph::FutureContext<E>>,
    ) -> Exit<(), E> {
        let Self {
            socket,
            peer,
            router,
            boundary,
            serving,
            map,
            ticket,
            cleanup,
            retention,
            reactor,
        } = self;
        let handle = match ticket.try_handle() {
            Ok(handle) => handle,
            Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
        };
        let actor = match &boundary.native_tasks {
            Some(tasks) => match handle.try_clone() {
                Ok(owner) => Some((tasks.clone(), owner)),
                Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
            },
            None => None,
        };
        let selected_reactor = reactor.clone();
        let (tracked, _owner) = ticket.start(move |_| {
            let future = serve_tracked_connection(
                (socket, peer),
                router,
                boundary,
                serving,
                TrackedConnectionRuntime {
                    map,
                    handle,
                    reactor,
                    cleanup,
                    retention,
                    prepared_context,
                },
            );
            crate::prepared_native_task::NativeConnectionActor::new(future, actor)
        });
        native_io(selected_reactor, tracked).await
    }
}

fn prepared_connection_recipe<E, R>(
    input: ConnectionInput<E, R>,
) -> impl effect::__private::prepared_graph::Description<Value = (), Error = E, Env = R>
where
    E: Send + 'static,
    R: HasTokio
        + HasCancellation
        + HasTaskSpawner
        + effect::prepared_provider::HasPreparedProvider<
            (),
            E,
            effect::prepared_provider::TaskProvider,
        > + Send
        + Sync
        + 'static,
{
    effect::effect_prepare! {
        scheduled;
        provider_kind: effect::prepared_provider::TaskProvider,
        body: move |_environment: effect::__private::prepared_graph::Environment<R>, context: effect::__private::prepared_graph::FutureContext<E>| input.run(Some(context)),
    }
}

#[allow(clippy::type_complexity)] // Retains the exact typed late-input graph.
struct PreparedConnectionPlan<F, D: effect::__private::prepared_graph::Description> {
    graph: effect::__private::prepared_graph::PreparedGraph<
        effect::__private::prepared_graph::InputRecipe<F, ConnectionInput<D::Error, D::Env>>,
        D,
    >,
}
/// Regional dispatch handle for one prepared connection graph (zero System `Arc`).
#[allow(clippy::type_complexity)]
struct PreparedConnectionDispatch<E: Send + 'static, R: Send + Sync + 'static> {
    plan: effect::memory::ErasedSharedFrame,
    admit: fn(
        &effect::memory::ErasedSharedFrame,
        Arc<R>,
    ) -> Result<
        effect::__private::prepared_graph::PendingOwnedInputGraph<ConnectionInput<E, R>, (), E>,
        effect::memory::MemoryError,
    >,
}
impl<E: Send + 'static, R: Send + Sync + 'static> PreparedConnectionDispatch<E, R> {
    fn admit(
        &self,
        environment: Arc<R>,
    ) -> Result<
        effect::__private::prepared_graph::PendingOwnedInputGraph<ConnectionInput<E, R>, (), E>,
        effect::memory::MemoryError,
    > {
        (self.admit)(&self.plan, environment)
    }
}

fn admit_prepared_connection_plan<F, D, E, R>(
    plan: &effect::memory::ErasedSharedFrame,
    environment: Arc<R>,
) -> Result<
    effect::__private::prepared_graph::PendingOwnedInputGraph<ConnectionInput<E, R>, (), E>,
    effect::memory::MemoryError,
>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
    D: effect::__private::prepared_graph::Description<Value = (), Error = E, Env = R>,
    F: Fn(ConnectionInput<E, R>) -> D + Send + Sync + 'static,
{
    plan.downcast_ref::<PreparedConnectionPlan<F, D>>()
        .ok_or(effect::memory::MemoryError::UnsupportedRunContract)?
        .graph
        .admit_owned_input(environment)
}

fn prepare_connection_dispatch<E, R>(
    memory: &effect::memory::PreparedMemory<'static>,
    region: effect::memory::RegionId,
    capacity: usize,
    frames: effect::memory::FramePool<'static>,
    contract: effect::DynamicRunContract,
    cleanup: effect::PreparedCleanupConfig<E>,
    panics: effect::PreparedPanicPool,
) -> Result<PreparedConnectionDispatch<E, R>, effect::memory::MemoryError>
where
    E: Send + 'static,
    R: HasTokio
        + HasCancellation
        + HasTaskSpawner
        + effect::prepared_provider::HasPreparedProvider<
            (),
            E,
            effect::prepared_provider::TaskProvider,
        > + Send
        + Sync
        + 'static,
{
    #[allow(clippy::type_complexity)]
    fn store_plan<F, D, E, R>(
        memory: &effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
        graph: effect::__private::prepared_graph::PreparedGraph<
            effect::__private::prepared_graph::InputRecipe<F, ConnectionInput<E, R>>,
            D,
        >,
    ) -> Result<PreparedConnectionDispatch<E, R>, effect::memory::MemoryError>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        D: effect::__private::prepared_graph::Description<Value = (), Error = E, Env = R>,
        F: Fn(ConnectionInput<E, R>) -> D + Send + Sync + 'static,
    {
        let pool = memory.frames(
            region,
            1,
            std::alloc::Layout::new::<PreparedConnectionPlan<F, D>>(),
        )?;
        let plan = pool
            .reserve::<PreparedConnectionPlan<F, D>>()?
            .initialize_shared(PreparedConnectionPlan { graph })
            .into_erased();
        Ok(PreparedConnectionDispatch {
            plan,
            admit: admit_prepared_connection_plan::<F, D, E, R>,
        })
    }
    let plan = effect::effect_prepare! {
        graph;
        input: prepared_connection_recipe::<E, R>,
        contract: contract,
        cleanup: cleanup,
        panic_diagnostics: panics,
    };
    let demand = plan.demand(capacity)?;
    if capacity != 0 {
        if let effect::DynamicRunContract::GeneratedGraph {
            contexts,
            listeners,
            ..
        } = contract
            && (contexts < crate::PreparedConnectionTaskDemand::MIN_CONTEXTS
                || listeners < crate::PreparedConnectionTaskDemand::MIN_LISTENERS)
        {
            return Err(effect::memory::MemoryError::NoSlot);
        }
        if frames.capacity() < demand.frames_per_run {
            return Err(effect::memory::MemoryError::NoSlot);
        }
        let available = frames.layout();
        if available.align() < demand.frame_layout.align() {
            return Err(effect::memory::MemoryError::UnsupportedAlignment {
                requested: demand.frame_layout.align(),
                supported: available.align(),
            });
        }
        if available.size() < demand.frame_layout.size() {
            return Err(effect::memory::MemoryError::ValueTooLarge {
                requested: effect::memory::Bytes::new(demand.frame_layout.size()),
                capacity: effect::memory::Bytes::new(available.size()),
            });
        }
    }
    let graph = effect::effect_prepare! { prepare; plan: plan, memory: *memory, region: region, capacity: capacity, frames: frames }?;
    store_plan(memory, region, graph)
}

// A driver and its pre-admitted terminal ticket move together until the
// connection has settled. No user future is polled while a metadata gate is held.
struct PreparedConnectionDriver<E: Send + 'static, R: Send + Sync + 'static> {
    driver: effect::PreparedOwnedDriver<(), E>,
    terminal: crate::prepared_terminal::TerminalRequest<E, R>,
}
/// Fixed regional collection of admitted connection drivers and terminal tickets.
/// A rotating cursor distributes polling across active connections.
pub struct PreparedConnectionDrivers<E: Send + 'static, R: Send + Sync + 'static> {
    records: effect::memory::FixedVector<'static, PreparedConnectionDriver<E, R>>,
    cursor: usize,
}
impl<E: Send + 'static, R: Send + Sync + 'static> PreparedConnectionDrivers<E, R> {
    fn poll_next(&mut self, cx: &mut std::task::Context<'_>) -> std::task::Poll<Exit<(), E>> {
        use std::future::Future as _;
        let len = self.records.len();
        if len == 0 {
            self.cursor = 0;
            return std::task::Poll::Pending;
        }
        let start = self.cursor % len;
        let tail = len - start;
        for offset in 0..len {
            let index = if offset < tail {
                start + offset
            } else {
                offset - tail
            };
            let Some(record) = self.records.as_mut_slice().get_mut(index) else {
                continue;
            };
            if let std::task::Poll::Ready((result, [first, second, terminal])) =
                std::pin::Pin::new(&mut record.driver).poll(cx)
            {
                let last = self.records.len() - 1;
                self.records.as_mut_slice().swap(index, last);
                let Some(record) = self.records.pop() else {
                    return std::task::Poll::Ready(Exit::Die(
                        effect::LibraryDefect::PreparedConstructionUnbound.into(),
                    ));
                };
                let remaining = self.records.len();
                self.cursor = if index < remaining && index + 1 < remaining {
                    index + 1
                } else if index < remaining {
                    // The old last element moved here and is next in the cycle.
                    index
                } else {
                    0
                };
                let installed = record.terminal.install_connection(terminal);
                // The installed terminal origin already retains the graph root
                // through every moved error and cleanup descendant.
                let (exit, execution) = unsafe { result.into_parts_unchecked() };
                let mut failures = effect::__private::CleanupUnwinds::new();
                failures.capture(move || drop(first));
                failures.capture(move || drop(second));
                failures.capture(move || drop(execution));
                failures.finish();
                if matches!(&exit, Exit::Success(())) {
                    // Success contains no business value or error to retain.
                    unsafe { installed.release_handled() };
                } else {
                    installed.retain_terminal();
                }
                return std::task::Poll::Ready(exit);
            }
        }
        self.cursor = if start + 1 == len { 0 } else { start + 1 };
        std::task::Poll::Pending
    }
}

///
/// # Errors
///
/// Returns arithmetic overflow or invalid layout if the selected connection
/// graph or driver storage demand cannot be represented.
pub fn connection_task_demand<E, R>(
    capacity: usize,
    contract: effect::DynamicRunContract,
) -> Result<crate::PreparedConnectionTaskDemand, effect::memory::MemoryError>
where
    E: Send + 'static,
    R: HasTokio
        + HasCancellation
        + HasTaskSpawner
        + effect::prepared_provider::HasPreparedProvider<
            (),
            E,
            effect::prepared_provider::TaskProvider,
        > + Send
        + Sync
        + 'static,
{
    #[allow(clippy::type_complexity)] // Match the exact prepared recipe type for layout sizing.
    const fn plan_layout<F, D: effect::__private::prepared_graph::Description>(
        _: &effect::__private::prepared_graph::PreparedGraphPlan<
            effect::__private::prepared_graph::InputRecipe<F, ConnectionInput<D::Error, D::Env>>,
            D,
        >,
    ) -> std::alloc::Layout {
        std::alloc::Layout::new::<PreparedConnectionPlan<F, D>>()
    }
    let plan = effect::effect_prepare! { graph; input: prepared_connection_recipe::<E, R>, contract: contract };
    let graph = plan.demand(capacity)?;
    let drivers_array_bytes = std::alloc::Layout::array::<PreparedConnectionDriver<E, R>>(capacity)
        .map_err(|_| effect::memory::MemoryError::ArithmeticOverflow)?
        .size();
    let plan_bytes = effect::memory::FramePool::storage_bytes(1, plan_layout(&plan))?;
    let owner_bytes = PreparedConnectionSelectionOwner::<E, R>::storage_bytes();
    let driver_bytes = effect::memory::Bytes::new(drivers_array_bytes)
        .checked_add(plan_bytes)?
        .checked_add(owner_bytes)?;
    Ok(crate::PreparedConnectionTaskDemand {
        graph,
        driver_bytes,
        startup_arc_controls: 0,
        startup_arc_payload_bytes: effect::memory::Bytes::new(0),
    })
}

/// Exact fresh-partition demand for the driver vector, plan frame pool, and selection owner
/// allocated by `PreparedServer::with_connection_tasks` (separate from `graph` demand).
///
/// # Errors
///
/// Returns arithmetic overflow or invalid layout if any driver or plan demand cannot be represented.
pub fn connection_task_driver_partition_demand<E, R>(
    capacity: usize,
    contract: effect::DynamicRunContract,
) -> Result<crate::PartitionDemand, effect::memory::MemoryError>
where
    E: Send + 'static,
    R: HasTokio
        + HasCancellation
        + HasTaskSpawner
        + effect::prepared_provider::HasPreparedProvider<
            (),
            E,
            effect::prepared_provider::TaskProvider,
        > + Send
        + Sync
        + 'static,
{
    #[allow(clippy::type_complexity)]
    const fn plan_layout<F, D: effect::__private::prepared_graph::Description>(
        _: &effect::__private::prepared_graph::PreparedGraphPlan<
            effect::__private::prepared_graph::InputRecipe<F, ConnectionInput<D::Error, D::Env>>,
            D,
        >,
    ) -> std::alloc::Layout {
        std::alloc::Layout::new::<PreparedConnectionPlan<F, D>>()
    }
    let plan = effect::effect_prepare! { graph; input: prepared_connection_recipe::<E, R>, contract: contract };
    let _ = plan.demand(capacity)?;
    crate::partition_demand::fixed_vector_demand::<PreparedConnectionDriver<E, R>>(capacity)?
        .checked_add(crate::partition_demand::frame_pool_demand(
            1,
            plan_layout(&plan),
        )?)?
        .checked_add(crate::partition_demand::regional_owner_demand::<
            PreparedConnectionSelection<E, R>,
        >()?)
}

/// Regional strong owner for [`PreparedConnectionSelection`].
pub type PreparedConnectionSelectionOwner<E, R> = effect::memory::RegionalOwner<
    PreparedConnectionSelection<E, R>,
    effect::memory::RegionAllocator<'static>,
>;

/// Prepared connection admission paired with its exclusively acquired driver collection.
pub struct PreparedConnectionSelection<E: Send + 'static, R: Send + Sync + 'static> {
    dispatch: PreparedConnectionDispatch<E, R>,
    drivers: Mutex<Option<PreparedConnectionDrivers<E, R>>>,
}
impl<E, R> PreparedConnectionSelection<E, R>
where
    E: Send + 'static,
    R: HasTokio
        + HasCancellation
        + HasTaskSpawner
        + effect::prepared_provider::HasPreparedProvider<
            (),
            E,
            effect::prepared_provider::TaskProvider,
        > + Send
        + Sync
        + 'static,
{
    pub(crate) fn prepare_owner(
        memory: &effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
        capacity: usize,
        frames: effect::memory::FramePool<'static>,
        contract: effect::DynamicRunContract,
        cleanup: effect::PreparedCleanupConfig<E>,
        panics: effect::PreparedPanicPool,
    ) -> Result<PreparedConnectionSelectionOwner<E, R>, effect::memory::MemoryError> {
        let selection = Self::prepare(memory, region, capacity, frames, contract, cleanup, panics)?;
        effect::memory::RegionalOwner::try_new_in(selection, memory.allocator(region)?)
    }
    pub(crate) fn prepare(
        memory: &effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
        capacity: usize,
        frames: effect::memory::FramePool<'static>,
        contract: effect::DynamicRunContract,
        cleanup: effect::PreparedCleanupConfig<E>,
        panics: effect::PreparedPanicPool,
    ) -> Result<Self, effect::memory::MemoryError> {
        let records = effect::memory::FixedVector::prepare(memory.allocator(region)?, capacity)?;
        let dispatch = prepare_connection_dispatch(
            memory, region, capacity, frames, contract, cleanup, panics,
        )?;
        Ok(Self {
            dispatch,
            drivers: Mutex::new(Some(PreparedConnectionDrivers { records, cursor: 0 })),
        })
    }
}

async fn next_prepared_connection<E: Send + 'static, R: Send + Sync + 'static>(
    drivers: &mut Option<PreparedConnectionDrivers<E, R>>,
) -> Exit<(), E> {
    std::future::poll_fn(|cx| {
        drivers
            .as_mut()
            .map_or(std::task::Poll::Pending, |drivers| drivers.poll_next(cx))
    })
    .await
}

type ConnectionCapacity<E, R> = (
    Option<crate::prepared_connection_retention::ConnectionTicket<E, R>>,
    Option<(effect::CleanupFailures<E>, effect::CleanupFailures<E>)>,
);

struct ConnectionCapacityWait<'a, E: Send + 'static, R: Send + Sync + 'static, F> {
    pool: &'a crate::prepared_connection_retention::ConnectionRetentionPool<E, R>,
    waiter: &'a mut effect::CleanupReturnWaiter<E>,
    stop: &'a Cancellation,
    connections: &'a mut Option<futures_util::stream::FuturesUnordered<F>>,
    selected_drivers: &'a mut Option<PreparedConnectionDrivers<E, R>>,
    result: &'a mut ServingCompletion<E>,
    spare: &'a mut Option<effect::CleanupFailures<E>>,
    context: &'a NativeContext,
    env: &'a Arc<R>,
    map: &'a Arc<dyn Fn(ServerError) -> E + Send + Sync>,
}

impl<E, R, F> ConnectionCapacityWait<'_, E, R, F>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
    F: std::future::Future<Output = Result<effect::Fiber<(), E>, E>>,
{
    async fn reserve(self) -> ConnectionCapacity<E, R> {
        let Self {
            pool,
            waiter,
            stop,
            connections,
            selected_drivers,
            result,
            spare,
            context,
            env,
            map,
        } = self;
        loop {
            let ticket = select! {
                stopped = stop.cancelled() => {
                    if let Err(error) = stopped {
                        result.prepend(Exit::Fail(map(ServerError::Memory(error))), spare);
                    }
                    break (None, None);
                }
                Some(connection) = async { match connections.as_mut() { Some(connections) => connections.next().await, None => std::future::pending().await } }, if connections.as_ref().is_some_and(|connections| !connections.is_empty()) => {
                    let connection: effect::Fiber<(), E> = match connection {
                        Ok(connection) => connection,
                        Err(error) => {
                            result.prepend(Exit::Fail(error), spare);
                            break (None, None);
                        }
                    };
                    let exit = effect::effect! {
                        run_in_context;
                        context: context,
                        program: effect_uninterruptible! { program: effect::effect_scope! { join; fiber: connection, }, },
                        environment: env.clone(),
                    }.await;
                    result.append(exit);
                    continue;
                },
                exit = next_prepared_connection(selected_drivers), if selected_drivers.as_ref().is_some_and(|drivers| !drivers.records.is_empty()) => { result.append(exit); continue; },
                admitted = pool.reserve_when_available() => match admitted {
                    Ok(ticket) => ticket,
                    Err(error) => { result.prepend(Exit::Fail(map(ServerError::Memory(error))), spare); break (None, None); }
                },
            };
            match waiter.try_reserve_pair() {
                Ok(pair) => break (Some(ticket), Some(pair.into())),
                Err(effect::memory::MemoryError::NoSlot) => {
                    // Do not hold the connection ticket or either partial buffer while waiting.
                    drop(ticket);
                    select! {
                        stopped = stop.cancelled() => {
                            if let Err(error) = stopped {
                                result.prepend(Exit::Fail(map(ServerError::Memory(error))), spare);
                            }
                            break (None, None);
                        }
                        Some(connection) = async { match connections.as_mut() { Some(connections) => connections.next().await, None => std::future::pending().await } }, if connections.as_ref().is_some_and(|connections| !connections.is_empty()) => {
                            let connection: effect::Fiber<(), E> = match connection {
                                Ok(connection) => connection,
                                Err(error) => {
                                    result.prepend(Exit::Fail(error), spare);
                                    break (None, None);
                                }
                            };
                            let exit = effect::effect! {
                                run_in_context;
                                context: context,
                                program: effect_uninterruptible! { program: effect::effect_scope! { join; fiber: connection, }, },
                                environment: env.clone(),
                            }.await;
                            result.append(exit);
                        },
                        exit = next_prepared_connection(selected_drivers), if selected_drivers.as_ref().is_some_and(|drivers| !drivers.records.is_empty()) => result.append(exit),
                        available = waiter.wait_pair_available() => if let Err(error) = available {
                            result.prepend(Exit::Fail(map(ServerError::Memory(error))), spare);
                            break (None, None);
                        },
                    }
                }
                Err(error) => {
                    drop(ticket);
                    result.prepend(Exit::Fail(map(ServerError::Memory(error))), spare);
                    break (None, None);
                }
            }
        }
    }
}

struct ConnectionDrain<'a, E: Send + 'static, R: Send + Sync + 'static, F> {
    stop: &'a Cancellation,
    connections: &'a mut Option<futures_util::stream::FuturesUnordered<F>>,
    selected_drivers: &'a mut Option<PreparedConnectionDrivers<E, R>>,
    result: &'a mut ServingCompletion<E>,
    context: &'a NativeContext,
    env: &'a Arc<R>,
    boundary: &'a Boundary<E, R>,
    map: &'a Arc<dyn Fn(ServerError) -> E + Send + Sync>,
}

impl<E, R, F> ConnectionDrain<'_, E, R, F>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
    F: std::future::Future<Output = Result<effect::Fiber<(), E>, E>>,
{
    async fn drain(self) {
        let Self {
            stop,
            connections,
            selected_drivers,
            result,
            context,
            env,
            boundary,
            map,
        } = self;
        let _ = stop.request();
        while let Some(connection) = match connections.as_mut() {
            Some(connections) => connections.next().await,
            None => None,
        } {
            let connection = match connection {
                Ok(connection) => connection,
                Err(error) => {
                    result.append(Exit::Fail(error));
                    continue;
                }
            };
            let exit = effect::effect! {
                run_in_context;
                context: context,
                program: effect_uninterruptible! { program: effect::effect_scope! { join; fiber: connection, }, },
                environment: env.clone(),
            }
                .await;
            result.append(exit);
        }
        while selected_drivers
            .as_ref()
            .is_some_and(|drivers| !drivers.records.is_empty())
        {
            result.append(next_prepared_connection(selected_drivers).await);
        }
        if let (Some(pool), ServingCompletion::Prepared(completion)) = (&boundary.body_pool, result)
        {
            while let Some((_phase, failure)) = pool.take_channel_failure() {
                append_orphan_channel_failure(completion, failure, map);
            }
        }
    }
}

struct OrdinaryConnectionAdmission<'a, E: Send + 'static, R: Send + Sync + 'static> {
    socket: tokio::net::TcpStream,
    peer: std::net::SocketAddr,
    serving: ConnectionServing,
    capacity: ConnectionCapacity<E, R>,
    scope: &'a Scope<E>,
    context: &'a NativeContext,
    env: &'a Arc<R>,
    endpoint_hosting:
        &'a Option<crate::prepared_connection_retention::ConnectionRetentionPoolOwner<E, R>>,
    router: &'a axum::Router,
    map: &'a Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    boundary: &'a Arc<Boundary<E, R>>,
}

impl<E, R> OrdinaryConnectionAdmission<'_, E, R>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    #[allow(clippy::too_many_lines)]
    async fn admit(self) -> Exit<effect::Fiber<(), E>, E> {
        let Self {
            socket,
            peer,
            serving,
            capacity: (ticket, connection_cleanup),
            scope,
            context,
            env,
            endpoint_hosting,
            router,
            map,
            boundary,
        } = self;
        let (
            protocols,
            stop,
            drain,
            http1_header_timeout,
            prepared_http_limits,
            prepared_http2_reset_limits,
            prepared_http_timeouts,
        ) = serving;
        let retention = match endpoint_hosting
            .as_ref()
            .map(effect::memory::RegionalOwner::try_clone)
            .transpose()
        {
            Ok(retention) => retention,
            Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
        };
        let router = router.clone();
        let map = map.clone();
        let boundary = boundary.clone();
        let conn_storage = match boundary.scopes.value().storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
        };
        let connection_program = if let Some(ticket) = ticket {
            let Some(cleanup) = connection_cleanup else {
                return Exit::Die(Defect::new("prepared connection cleanup missing"));
            };
            let Some(retention) = retention else {
                return Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into());
            };
            let input = ConnectionInput {
                socket,
                peer,
                router,
                boundary,
                serving: (
                    protocols,
                    stop,
                    drain,
                    http1_header_timeout,
                    prepared_http_limits,
                    prepared_http2_reset_limits,
                    prepared_http_timeouts,
                ),
                map,
                ticket,
                cleanup,
                retention,
                reactor: env.tokio().clone(),
            };
            crate::endpoint::native_once_in_args(
                Some(&conn_storage),
                input,
                connection_input_witness::<E, R>,
            )
        } else {
            crate::endpoint::native_once_in_args(
                Some(&conn_storage),
                (
                    socket,
                    peer,
                    router,
                    boundary,
                    (
                        protocols,
                        stop,
                        drain,
                        http1_header_timeout,
                        prepared_http_limits,
                        prepared_http2_reset_limits,
                        prepared_http_timeouts,
                    ),
                    map,
                ),
                ordinary_connection_witness::<E, R>,
            )
        };
        let connection = effect_uninterruptible! {
            storage: &conn_storage,
            program: connection_program,
        };
        effect::effect! {
            run_in_context;
            context: context,
            // The accept loop retains the join handle. Retire a successful
            // connection's scope entry so it releases its cancellation link now.
            program: effect::effect_scope! { fork_unit_with_task_guard; scope: scope, program: connection, owner: (), guard: (), },
            environment: env.clone(),
        }.await
    }
}

struct ConnectionServingState<E: Send + 'static, R: Send + Sync + 'static> {
    cleanup_waiter: Option<effect::CleanupReturnWaiter<E>>,
    spare: Option<effect::CleanupFailures<E>>,
    selected_drivers: Option<PreparedConnectionDrivers<E, R>>,
    result: ServingCompletion<E>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> ConnectionServingState<E, R> {
    fn take(boundary: &Boundary<E, R>) -> Result<Self, Exit<(), E>> {
        let selected_drivers = match &boundary.connection_tasks {
            Some(selection) => {
                let drivers = selection
                    .drivers
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take();
                match drivers {
                    Some(drivers) => Some(drivers),
                    None => {
                        return Err(Exit::Die(
                            effect::LibraryDefect::PreparedConstructionUnbound.into(),
                        ));
                    }
                }
            }
            None => None,
        };
        let prepared = boundary
            .serving_cleanup
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let (result, spare) = match prepared {
            Some([rest, spare]) => (
                ServingCompletion::Prepared(effect::PreparedCleanupAccumulator::from_reserved(
                    Exit::Success(()),
                    rest,
                )),
                Some(spare),
            ),
            None => (ServingCompletion::Ordinary(Exit::Success(())), None),
        };
        if boundary
            .body_pool
            .as_ref()
            .is_some_and(|pool| pool.channels_configured())
            && !matches!(&result, ServingCompletion::Prepared(_))
        {
            return Err(Exit::Die(
                effect::LibraryDefect::PreparedConstructionUnbound.into(),
            ));
        }
        let cleanup_waiter = boundary
            .cleanup_waiter
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        Ok(Self {
            cleanup_waiter,
            spare,
            selected_drivers,
            result,
        })
    }
}

type SelectedConnectionAdmission<E, R> = (
    crate::prepared_terminal::TerminalRequest<E, R>,
    effect::__private::prepared_graph::PendingOwnedInputGraph<ConnectionInput<E, R>, (), E>,
);

enum ConnectionSelectionFailure {
    Unbound,
    Transient,
    Memory(effect::memory::MemoryError),
}
struct ConnectionSelectionRefusal<E: Send + 'static, R: Send + Sync + 'static> {
    terminal: Option<crate::prepared_terminal::TerminalRequest<E, R>>,
    failure: ConnectionSelectionFailure,
}

fn select_connection_admission<E: Send + 'static, R: Send + Sync + 'static>(
    boundary: &Boundary<E, R>,
    env: &Arc<R>,
) -> Result<Option<SelectedConnectionAdmission<E, R>>, ConnectionSelectionRefusal<E, R>> {
    let Some(selection) = &boundary.connection_tasks else {
        return Ok(None);
    };
    let Some(terminal) = boundary.terminal.as_ref() else {
        return Err(ConnectionSelectionRefusal {
            terminal: None,
            failure: ConnectionSelectionFailure::Unbound,
        });
    };
    let terminal = match terminal.reserve_request() {
        Ok(value) => value,
        Err(
            effect::memory::MemoryError::NoSlot
            | effect::memory::MemoryError::Busy
            | effect::memory::MemoryError::CapacityExceeded { .. },
        ) => {
            return Err(ConnectionSelectionRefusal {
                terminal: None,
                failure: ConnectionSelectionFailure::Transient,
            });
        }
        Err(error) => {
            return Err(ConnectionSelectionRefusal {
                terminal: None,
                failure: ConnectionSelectionFailure::Memory(error),
            });
        }
    };
    match selection.dispatch.admit(env.clone()) {
        Ok(pending) => Ok(Some((terminal, pending))),
        Err(effect::memory::MemoryError::NoSlot | effect::memory::MemoryError::Busy) => {
            Err(ConnectionSelectionRefusal {
                terminal: Some(terminal),
                failure: ConnectionSelectionFailure::Transient,
            })
        }
        Err(error) => Err(ConnectionSelectionRefusal {
            terminal: Some(terminal),
            failure: ConnectionSelectionFailure::Memory(error),
        }),
    }
}

enum ConnectionIteration<T> {
    Stop,
    Retry,
    Ready(T),
}
struct AcceptedConnection<E: Send + 'static, R: Send + Sync + 'static> {
    capacity: ConnectionCapacity<E, R>,
    socket: tokio::net::TcpStream,
    peer: std::net::SocketAddr,
}
struct PreparedConnectionAdmission<'a, E: Send + 'static, R: Send + Sync + 'static> {
    admission: OrdinaryConnectionAdmission<'a, E, R>,
    selected_admission: Option<SelectedConnectionAdmission<E, R>>,
}
type BorrowedConnectionServing<'a> = (
    HttpProtocols,
    &'a Cancellation,
    Duration,
    Option<Duration>,
    Option<PreparedHttpLimits>,
    Option<PreparedHttp2ResetLimits>,
    Option<PreparedHttpTimeouts>,
);
struct ConnectionServingSession<'a, E: Send + 'static, R: Send + Sync + 'static> {
    listener: &'a tokio::net::TcpListener,
    router: &'a axum::Router,
    serving: &'a BorrowedConnectionServing<'a>,
    scope: &'a Scope<E>,
    context: &'a NativeContext,
    env: &'a Arc<R>,
    map: &'a Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    boundary: &'a Arc<Boundary<E, R>>,
    endpoint_hosting:
        &'a Option<crate::prepared_connection_retention::ConnectionRetentionPoolOwner<E, R>>,
}
impl<E, R> OrdinaryConnectionAdmission<'_, E, R>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    fn publish_prepared(
        self,
        selected: SelectedConnectionAdmission<E, R>,
        selected_drivers: &mut Option<PreparedConnectionDrivers<E, R>>,
        result: &mut ServingCompletion<E>,
        spare: &mut Option<effect::CleanupFailures<E>>,
    ) -> bool {
        let (ticket, connection_cleanup) = self.capacity;
        let (socket, peer) = (self.socket, self.peer);
        let serving = self.serving;
        let (router, boundary, map, endpoint_hosting, env) = (
            self.router,
            self.boundary,
            self.map,
            self.endpoint_hosting,
            self.env,
        );
        let (terminal, pending) = selected;
        let Some(ticket) = ticket else {
            result.prepend(
                Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into()),
                spare,
            );
            return false;
        };
        let Some(cleanup) = connection_cleanup else {
            result.prepend(
                Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into()),
                spare,
            );
            return false;
        };
        let retention = match endpoint_hosting
            .as_ref()
            .map(effect::memory::RegionalOwner::try_clone)
            .transpose()
        {
            Ok(Some(retention)) => retention,
            Ok(None) => {
                result.prepend(
                    Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into()),
                    spare,
                );
                return false;
            }
            Err(error) => {
                result.prepend(Exit::Fail(map(ServerError::Memory(error))), spare);
                return false;
            }
        };
        let input = ConnectionInput {
            socket,
            peer,
            router: router.clone(),
            boundary: boundary.clone(),
            serving,
            map: map.clone(),
            ticket,
            cleanup,
            retention,
            reactor: env.tokio().clone(),
        };
        let record = PreparedConnectionDriver {
            driver: pending.publish_input(input),
            terminal,
        };
        if let Some(drivers) = selected_drivers.as_mut() {
            if let Err(record) = drivers.records.push(record) {
                drop(record);
                result.prepend(
                    Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into()),
                    spare,
                );
                return false;
            }
        } else {
            drop(record);
            result.prepend(
                Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into()),
                spare,
            );
            return false;
        }
        true
    }
}
impl<E, R> ConnectionServingSession<'_, E, R>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    async fn accept<F>(
        &self,
        state: &mut ConnectionServingState<E, R>,
        connections: &mut Option<futures_util::stream::FuturesUnordered<F>>,
    ) -> ConnectionIteration<AcceptedConnection<E, R>>
    where
        F: std::future::Future<Output = Result<effect::Fiber<(), E>, E>>,
    {
        let Self {
            listener,
            serving,
            endpoint_hosting,
            context,
            env,
            map,
            ..
        } = *self;
        let stop = serving.1;
        let ConnectionServingState {
            selected_drivers,
            result,
            spare,
            cleanup_waiter,
        } = state;
        let (ticket, connection_cleanup) = if let Some(pool) = endpoint_hosting {
            let Some(waiter) = cleanup_waiter else {
                result.prepend(
                    Exit::Die(Defect::new("prepared cleanup waiter missing")),
                    spare,
                );
                return ConnectionIteration::Stop;
            };
            ConnectionCapacityWait {
                pool,
                waiter,
                stop,
                connections,
                selected_drivers,
                result,
                spare,
                context,
                env,
                map,
            }
            .reserve()
            .await
        } else {
            (None, None)
        };
        if endpoint_hosting.is_some() && ticket.is_none() {
            return ConnectionIteration::Stop;
        }
        let accepted = select! {
            stopped = stop.cancelled() => {
                if let Err(error) = stopped {
                    result.prepend(Exit::Fail(map(ServerError::Memory(error))), spare);
                }
                return ConnectionIteration::Stop;
            }
            Some(connection)=async { match connections.as_mut() { Some(connections) => connections.next().await, None => std::future::pending().await } },if connections.as_ref().is_some_and(|connections| !connections.is_empty())=>{
                let connection: effect::Fiber<(), E> = match connection {
                    Ok(connection) => connection,
                    Err(error) => {
                        result.prepend(Exit::Fail(error), spare);
                        return ConnectionIteration::Stop;
                    }
                };
                let exit=effect::effect! {
                    run_in_context;
                    context: context,
                    program: effect_uninterruptible! { program: effect::effect_scope! { join; fiber: connection, }, },
                    environment: env.clone(),
                }.await;
                result.append(exit);return ConnectionIteration::Retry;
            },
            exit = next_prepared_connection(selected_drivers), if selected_drivers.as_ref().is_some_and(|drivers| !drivers.records.is_empty()) => { result.append(exit); return ConnectionIteration::Retry; },
            accepted = listener.accept() => accepted
        };
        let (socket, peer) = match accepted {
            Ok(accepted) => accepted,
            Err(error) => {
                result.prepend(Exit::Fail(map(ServerError::Io(error))), spare);
                return ConnectionIteration::Stop;
            }
        };
        if let Some(ticket) = &ticket {
            ticket.accepted(tokio::time::Instant::now());
        }
        ConnectionIteration::Ready(AcceptedConnection {
            capacity: (ticket, connection_cleanup),
            socket,
            peer,
        })
    }
    fn prepare_admission(
        &self,
        accepted: AcceptedConnection<E, R>,
        state: &mut ConnectionServingState<E, R>,
    ) -> ConnectionIteration<PreparedConnectionAdmission<'_, E, R>> {
        let Self {
            env,
            map,
            boundary,
            endpoint_hosting,
            ..
        } = *self;
        let stop = self.serving.1;
        let (ticket, connection_cleanup) = accepted.capacity;
        let (socket, peer) = (accepted.socket, accepted.peer);
        let ConnectionServingState { result, spare, .. } = state;
        // This socket has not been passed to a parser or task. A transient
        // physical admission refusal closes it and releases all partial owners.
        let selected_admission = match select_connection_admission(boundary, env) {
            Ok(selected) => selected,
            Err(ConnectionSelectionRefusal { terminal, failure }) => {
                drop(socket);
                drop(terminal);
                drop(ticket);
                drop(connection_cleanup);
                let exit = match failure {
                    ConnectionSelectionFailure::Transient => return ConnectionIteration::Retry,
                    ConnectionSelectionFailure::Unbound => {
                        Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into())
                    }
                    ConnectionSelectionFailure::Memory(error) => {
                        Exit::Fail(map(ServerError::Memory(error)))
                    }
                };
                result.prepend(exit, spare);
                return ConnectionIteration::Stop;
            }
        };
        if let (Some(pool), Some(ticket)) = (endpoint_hosting, &ticket)
            && let Err(error) = pool.admit_quota(ticket)
        {
            drop(socket);
            drop(selected_admission);
            drop(connection_cleanup);
            if matches!(
                error,
                effect::memory::MemoryError::NoSlot
                    | effect::memory::MemoryError::Busy
                    | effect::memory::MemoryError::CapacityExceeded { .. }
            ) {
                return ConnectionIteration::Retry;
            }
            result.prepend(Exit::Fail(map(ServerError::Memory(error))), spare);
            return ConnectionIteration::Stop;
        }
        let connection_stop = match stop.try_clone() {
            Ok(stop) => stop,
            Err(error) => {
                result.prepend(Exit::Fail(map(ServerError::Memory(error))), spare);
                return ConnectionIteration::Stop;
            }
        };
        let admission = OrdinaryConnectionAdmission {
            socket,
            peer,
            serving: (
                self.serving.0,
                connection_stop,
                self.serving.2,
                self.serving.3,
                self.serving.4,
                self.serving.5,
                self.serving.6,
            ),
            capacity: (ticket, connection_cleanup),
            scope: self.scope,
            context: self.context,
            env,
            endpoint_hosting,
            router: self.router,
            map,
            boundary,
        };
        ConnectionIteration::Ready(PreparedConnectionAdmission {
            admission,
            selected_admission,
        })
    }
    async fn admit(
        &self,
        accepted: AcceptedConnection<E, R>,
        state: &mut ConnectionServingState<E, R>,
    ) -> ConnectionIteration<Option<effect::Fiber<(), E>>> {
        let PreparedConnectionAdmission {
            admission,
            selected_admission,
        } = match self.prepare_admission(accepted, state) {
            ConnectionIteration::Stop => return ConnectionIteration::Stop,
            ConnectionIteration::Retry => return ConnectionIteration::Retry,
            ConnectionIteration::Ready(prepared) => prepared,
        };
        let ConnectionServingState {
            selected_drivers,
            result,
            spare,
            ..
        } = state;
        if let Some(selected) = selected_admission {
            return if admission.publish_prepared(selected, selected_drivers, result, spare) {
                ConnectionIteration::Ready(None)
            } else {
                ConnectionIteration::Stop
            };
        }
        let admitted = admission.admit().await;
        match admitted {
            Exit::Success(connection) => ConnectionIteration::Ready(Some(connection)),
            Exit::Fail(error) => {
                result.prepend(Exit::Fail(error), spare);
                ConnectionIteration::Stop
            }
            Exit::Die(defect) => {
                result.prepend(Exit::Die(defect), spare);
                ConnectionIteration::Stop
            }
            Exit::Interrupted => {
                result.prepend(Exit::Interrupted, spare);
                ConnectionIteration::Stop
            }
            Exit::FinalizationFailed(failure) => {
                result.prepend(Exit::FinalizationFailed(failure), spare);
                ConnectionIteration::Stop
            }
        }
    }
    async fn run<F>(
        &self,
        state: &mut ConnectionServingState<E, R>,
        connections: &mut Option<futures_util::stream::FuturesUnordered<F>>,
        settle: impl Fn(effect::Fiber<(), E>) -> F,
    ) where
        F: std::future::Future<Output = Result<effect::Fiber<(), E>, E>>,
    {
        loop {
            if state
                .selected_drivers
                .as_ref()
                .is_some_and(|drivers| drivers.records.capacity() == 0)
            {
                if let Err(error) = self.serving.1.cancelled().await {
                    state.result.prepend(
                        Exit::Fail((self.map)(ServerError::Memory(error))),
                        &mut state.spare,
                    );
                }
                break;
            }
            if state
                .selected_drivers
                .as_ref()
                .is_some_and(|drivers| drivers.records.len() == drivers.records.capacity())
            {
                select! {
                    stopped = self.serving.1.cancelled() => {
                        if let Err(error) = stopped {
                            state
                                .result
                                .prepend(Exit::Fail((self.map)(ServerError::Memory(error))), &mut state.spare);
                        }
                        break;
                    }
                    exit = next_prepared_connection(&mut state.selected_drivers) => state.result.append(exit),
                }
                continue;
            }
            let accepted = match self.accept(state, connections).await {
                ConnectionIteration::Stop => break,
                ConnectionIteration::Retry => continue,
                ConnectionIteration::Ready(accepted) => accepted,
            };
            match self.admit(accepted, state).await {
                ConnectionIteration::Stop => break,
                ConnectionIteration::Retry | ConnectionIteration::Ready(None) => {}
                ConnectionIteration::Ready(Some(connection)) => {
                    if let Some(connections) = connections {
                        connections.push(settle(connection));
                    }
                }
            }
        }
    }
}

async fn serve_connections<E, R>(
    listener: tokio::net::TcpListener,
    router: axum::Router,
    serving: ConnectionServing,
    execution: (Scope<E>, NativeContext, Arc<R>),
    map: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    boundary: Arc<Boundary<E, R>>,
    endpoint_hosting: Option<
        crate::prepared_connection_retention::ConnectionRetentionPoolOwner<E, R>,
    >,
) -> Exit<(), E>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let (
        protocols,
        stop,
        drain,
        http1_header_timeout,
        prepared_http_limits,
        prepared_http2_reset_limits,
        prepared_http_timeouts,
    ) = serving;
    let (scope, context, env) = execution;
    let serving = (
        protocols,
        &stop,
        drain,
        http1_header_timeout,
        prepared_http_limits,
        prepared_http2_reset_limits,
        prepared_http_timeouts,
    );
    let mut connections = if boundary.connection_tasks.is_none() {
        Some(futures_util::stream::FuturesUnordered::new())
    } else {
        None
    };
    let mut state = match ConnectionServingState::take(&boundary) {
        Ok(state) => state,
        Err(exit) => return exit,
    };
    ConnectionServingSession {
        listener: &listener,
        router: &router,
        serving: &serving,
        scope: &scope,
        context: &context,
        env: &env,
        map: &map,
        boundary: &boundary,
        endpoint_hosting: &endpoint_hosting,
    }
    .run(&mut state, &mut connections, |connection| async move {
        connection.settled().await.map(|_| connection)
    })
    .await;
    ConnectionDrain {
        stop: &stop,
        connections: &mut connections,
        selected_drivers: &mut state.selected_drivers,
        result: &mut state.result,
        context: &context,
        env: &env,
        boundary: &boundary,
        map: &map,
    }
    .drain()
    .await;
    state.result.finish()
}

type HostUseFn<A, E, R> = dyn Fn(ServerHost) -> Effect<A, E, R> + Send + Sync;
type HostInvocationArgs<A, E, R> = (
    Server<E, R>,
    Scope<E>,
    effect::memory::SharedFrameValue<HostScopes<E, R>>,
    Arc<HostUseFn<A, E, R>>,
    HostInvocationAuthorities<E, R>,
);
async fn run_host_invocation_witness<A, E, R>(
    args: HostInvocationArgs<A, E, R>,
    env: Arc<R>,
    context: NativeContext,
) -> Exit<A, E>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let (server, scope, scopes, use_host, authorities) = args;
    server
        .run_host_invocation(scope, scopes, use_host, authorities, (env, context))
        .await
}

type ServeConnectionsArgs<E, R> = (
    tokio::net::TcpListener,
    axum::Router,
    ConnectionServing,
    Scope<E>,
    Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    Arc<Boundary<E, R>>,
    Option<crate::prepared_connection_retention::ConnectionRetentionPoolOwner<E, R>>,
    tokio::runtime::Handle,
    watch::Sender<bool>,
);
async fn serve_connections_witness<E, R>(
    args: ServeConnectionsArgs<E, R>,
    env: Arc<R>,
    context: NativeContext,
) -> Exit<(), E>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let (listener, router, serving, scope, map, boundary, hosting, selected, stopped) = args;
    let result = native_io(
        selected,
        serve_connections(
            listener,
            router,
            serving,
            (scope, context, env),
            map,
            boundary,
            hosting,
        ),
    )
    .await;
    let _ = stopped.send(true);
    result
}

async fn connection_input_witness<E, R>(
    input: ConnectionInput<E, R>,
    _env: Arc<R>,
    _context: NativeContext,
) -> Exit<(), E>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    input.run(None).await
}

type OrdinaryConnectionArgs<E, R> = (
    tokio::net::TcpStream,
    std::net::SocketAddr,
    axum::Router,
    Arc<Boundary<E, R>>,
    ConnectionServing,
    Arc<dyn Fn(ServerError) -> E + Send + Sync>,
);
async fn ordinary_connection_witness<E, R>(
    args: OrdinaryConnectionArgs<E, R>,
    env: Arc<R>,
    _context: NativeContext,
) -> Exit<(), E>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let (socket, peer, router, boundary, serving, map) = args;
    let (protocols, stop, drain, http1_header_timeout, _, _, _) = serving;
    native_io(env.tokio().clone(), async move {
        let mut builder =
            hyper_util::server::conn::auto::Builder::new(hyper_util::rt::TokioExecutor::new());
        configure_http1_header_timeout(&mut builder, http1_header_timeout);
        let builder = match protocols {
            #[cfg(feature = "http1")]
            HttpProtocols::Http1 => builder.http1_only(),
            #[cfg(feature = "http2")]
            HttpProtocols::Http2 => builder.http2_only(),
            HttpProtocols::Http1And2 => builder,
            #[cfg(not(feature = "http1"))]
            HttpProtocols::Http1 => {
                return Exit::Fail(map(ServerError::Configuration("HTTP/1 disabled".into())));
            }
            #[cfg(not(feature = "http2"))]
            HttpProtocols::Http2 => {
                return Exit::Fail(map(ServerError::Configuration("HTTP/2 disabled".into())));
            }
        };
        let service =
            tower::service_fn(move |mut request: http::Request<hyper::body::Incoming>| {
                let router = router.clone();
                let boundary = boundary.clone();
                request.extensions_mut().insert(peer);
                let request = request.map(Body::new);
                async move {
                    Ok::<_, Infallible>(boundary.dispatch_native(request, router, None).await.0)
                }
            });
        let service = hyper_util::service::TowerToHyperService::new(service);
        let connection =
            builder.serve_connection_with_upgrades(hyper_util::rt::TokioIo::new(socket), service);
        pin!(connection);
        let stopped = match stop.try_cancelled() {
            Ok(wait) => wait,
            Err(error) => return Exit::Fail(map(ServerError::Memory(error))),
        };
        let result = select! {
            result = &mut connection => Some(result),
            () = stopped => {
                connection.as_mut().graceful_shutdown();
                tokio::time::timeout(drain, &mut connection).await.ok()
            }
        };
        match result {
            Some(Ok(())) => Exit::Success(()),
            None => Exit::Fail(map(ServerError::Limit(
                "HTTP connection drain deadline".into(),
            ))),
            Some(Err(error)) => {
                Exit::Fail(map(ServerError::Transport(Defect::new(error.to_string()))))
            }
        }
    })
    .await
}

enum FastDeferredHandoff<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary {
        reply: Arc<Mutex<Option<Reply<E, R>>>>,
        sender: Arc<Mutex<Option<oneshot::Sender<http::Response<Body>>>>>,
    },
    Prepared(crate::prepared_request_control::FastDeferredOwner<E, R>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> FastDeferredHandoff<E, R> {
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary { reply, sender } => Ok(Self::Ordinary {
                reply: Arc::clone(reply),
                sender: Arc::clone(sender),
            }),
            Self::Prepared(owner) => Ok(Self::Prepared(owner.try_clone()?)),
        }
    }
    fn take_reply(&self) -> Option<Reply<E, R>> {
        match self {
            Self::Ordinary { reply, .. } => reply
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take(),
            Self::Prepared(owner) => owner.take_reply(),
        }
    }
    #[allow(clippy::result_large_err)]
    fn send_response(&self, response: http::Response<Body>) -> Result<(), http::Response<Body>> {
        match self {
            Self::Ordinary { sender, .. } => {
                let tx = sender
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take();
                match tx {
                    Some(tx) => tx.send(response),
                    None => Err(response),
                }
            }
            Self::Prepared(owner) => owner.send_response(response),
        }
    }
}

type ExecuteNativeArgs<E, R> = (
    Arc<Boundary<E, R>>,
    NativeRoutingOwner<E, R>,
    axum::Router,
    Scope<E>,
    NativeOutput<E, R>,
);
async fn execute_native_witness<E, R>(
    args: ExecuteNativeArgs<E, R>,
    env: Arc<R>,
    context: NativeContext,
) -> Exit<(), E>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let (owner, routing, router, scope, output) = args;
    let Some(routing) = routing.take() else {
        return Exit::Die(Defect::new("native routing owner already consumed"));
    };
    let cancellation = match routing.cancellation().try_clone() {
        Ok(token) => token,
        Err(error) => return Exit::Fail((owner.policy.native_error)(ServerError::Memory(error))),
    };
    let interrupted = match context.cancellation().and_then(Cancellation::try_clone) {
        Ok(token) => token,
        Err(error) => return Exit::Fail((owner.policy.native_error)(ServerError::Memory(error))),
    };
    let cancelled = match cancellation.try_cancelled() {
        Ok(wait) => wait,
        Err(error) => return Exit::Fail((owner.policy.native_error)(ServerError::Memory(error))),
    };
    let running = owner.execute_native(routing, router, scope, output, context, env.clone());
    pin!(running);
    native_io(env.tokio().clone(), async {
        select! {
            exit = &mut running => exit,
            () = cancelled => {
                let _ = interrupted.request();
                running.await
            }
        }
    })
    .await
}

type CompleteSelectionArgs<E, R> = (
    Arc<Boundary<E, R>>,
    NativeResponseState<E>,
    Scope<E>,
    NativeOutput<E, R>,
    Option<(NativeSlotOwner<E, R>, NativeSelectionGates<E, R>)>,
    bool,
);
async fn complete_selection_witness<E, R>(
    args: CompleteSelectionArgs<E, R>,
    root: Arc<R>,
    decorated: NativeContext,
) -> Exit<(), E>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let (owner, state, scope, output, bundle, matched) = args;
    owner
        .complete_native_selection(state, (scope, decorated, root), output, bundle, matched)
        .await
}

type FinishNativeArgs<E, R> = (
    NativeResponseState<E>,
    Scope<E>,
    NativeOutput<E, R>,
    BodySignalState<E, R>,
    BodySignalState<E, R>,
    Request,
    ServerPolicy<E, R>,
    Option<Arc<[ResponseHook<E, R>]>>,
    NativeOutput<E, R>,
    Scope<E>,
    Option<NativeInnerDriver<E, R>>,
    Option<crate::PreparedResponseLimits>,
    Option<NativeContextSender<E, R>>,
);
async fn finish_native_witness<E, R>(
    args: FinishNativeArgs<E, R>,
    environment: Arc<R>,
    decorated: NativeContext,
) -> Exit<(), E>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let (
        state,
        scope,
        output,
        body_state,
        final_state,
        response_request,
        policy,
        hooks,
        observation_output,
        close_scope,
        inner,
        response_limits,
        start,
    ) = args;
    if let Some(start) = start {
        start.send(decorated.clone());
    }
    let capacity = state.capacity;
    let mut exit = finish_native_response(
        state,
        (scope, &decorated, environment.clone()),
        output,
        body_state,
        policy.clone(),
        hooks,
        response_limits,
    )
    .await;
    record_native_delivery(&mut exit, &response_request, &final_state, &policy);
    let NativeSelectionCleanup {
        mut prepared_completion,
        has_prepared_cleanup,
        has_prepared_observers,
    } = match join_native_endpoint(
        &mut exit,
        inner.as_ref(),
        &observation_output,
        capacity,
        &policy,
        (&decorated, &environment),
    )
    .await
    .into_failure()
    {
        Ok(cleanup) => cleanup,
        Err(failure) => return failure,
    };
    let closed = effect::effect! {
        run_in_context;
        context: decorated,
        program: effect_uninterruptible! { program: effect::effect_scope! { close_owned; scope: close_scope, }, },
        environment: environment.clone(),
    }
    .await;
    if let Some(completion) = &mut prepared_completion {
        completion.append_cleanup(closed);
    } else {
        exit = combine_completion(exit, closed);
    }
    observe_native_completion(
        exit,
        NativeSelectionCleanup {
            prepared_completion,
            has_prepared_cleanup,
            has_prepared_observers,
        },
        &final_state,
        (&observation_output, &policy, &response_request),
        (&decorated, &environment),
    )
    .await
}

type FastDeferredReplyArgs<E, R> = (
    Arc<Boundary<E, R>>,
    FastDeferredHandoff<E, R>,
    Result<Request, MemoryError>,
    Scope<E>,
    ServerPolicy<E, R>,
    Arc<[ResponseHook<E, R>]>,
    Arc<ErrorRenderer<E, R>>,
);
#[allow(clippy::too_many_lines)]
async fn fast_deferred_reply_witness<E, R>(
    args: FastDeferredReplyArgs<E, R>,
    env: Arc<R>,
    context: NativeContext,
) -> Exit<(), E>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let (owner, handoff, request, scope, policy, response_hooks, on_error) = args;
    let request = match request {
        Ok(request) => request,
        Err(error) => {
            return Exit::Fail((policy.native_error)(ServerError::Memory(error)));
        }
    };
    let Some(mut reply) = handoff.take_reply() else {
        return Exit::Die(Defect::static_message("fast deferred reply consumed"));
    };
    let reply_storage = Some(&owner.scopes.value().storage);
    if let Err(limit) = apply_request_response_headers(&request, &mut reply.headers) {
        let err = (policy.native_error)(ServerError::OutputLimit(limit));
        let recovered = effect::effect! {
            run_in_context;
            context: context,
            program: on_error(err),
            environment: env.clone(),
        }
        .await;
        match recovered {
            Exit::Success(next) => reply = next,
            Exit::Fail(e) => return Exit::Fail(e),
            Exit::Die(d) => return Exit::Die(d),
            Exit::Interrupted => return Exit::Interrupted,
            Exit::FinalizationFailed(f) => return Exit::FinalizationFailed(f),
        }
    }
    let prepare_request = match request.try_clone() {
        Ok(request) => request,
        Err(error) => {
            return Exit::Fail((policy.native_error)(ServerError::Memory(error)));
        }
    };
    let prepare_scope = match scope.try_clone() {
        Ok(scope) => scope,
        Err(error) => {
            return Exit::Fail((policy.native_error)(ServerError::Memory(error)));
        }
    };
    let prepared = effect::effect! {
        run_in_context;
        context: context,
        program: reply.prepare(
            prepare_request,
            prepare_scope,
            policy.body,
            policy.native_error.clone(),
            None,
            reply_storage,
        ),
        environment: env.clone(),
    }
    .await;
    let mut prepared = match prepared {
        Exit::Success(prepared) => prepared,
        Exit::Fail(error) => {
            let recovered = effect::effect! {
                run_in_context;
                context: context,
                program: on_error(error),
                environment: env.clone(),
            }
            .await;
            let Exit::Success(fallback_reply) = recovered else {
                return Exit::Success(());
            };
            let req2 = match request.try_clone() {
                Ok(req) => req,
                Err(err) => {
                    return Exit::Fail((policy.native_error)(ServerError::Memory(err)));
                }
            };
            let scope2 = match scope.try_clone() {
                Ok(s) => s,
                Err(err) => {
                    return Exit::Fail((policy.native_error)(ServerError::Memory(err)));
                }
            };
            match effect::effect! {
                run_in_context;
                context: context,
                program: fallback_reply.prepare(
                    req2,
                    scope2,
                    policy.body,
                    policy.native_error.clone(),
                    None,
                    reply_storage,
                ),
                environment: env.clone(),
            }
            .await
            {
                Exit::Success(prepared) => prepared,
                Exit::Fail(e) => return Exit::Fail(e),
                Exit::Die(d) => return Exit::Die(d),
                Exit::Interrupted => return Exit::Interrupted,
                Exit::FinalizationFailed(f) => return Exit::FinalizationFailed(f),
            }
        }
        Exit::Die(d) => return Exit::Die(d),
        Exit::Interrupted => return Exit::Interrupted,
        Exit::FinalizationFailed(f) => return Exit::FinalizationFailed(f),
    };
    let produces = request.with_extensions(|extensions| {
        extensions
            .get::<crate::Registration>()
            .map_or_default(|meta| meta.produces.clone())
    });
    if let Some(actual) = prepared.response.headers().get(http::header::CONTENT_TYPE)
        && !produces.is_empty()
        && !produces
            .iter()
            .any(|expected| media_matches(expected, actual))
    {
        return Exit::Fail((policy.native_error)(ServerError::Invalid(
            "response content type not registered in produces".into(),
        )));
    }
    #[cfg(feature = "websocket")]
    let pending_upgrade = match retain_pending_upgrade(&prepared.response) {
        Ok(pending) => pending,
        Err(error) => {
            return Exit::Fail((policy.native_error)(ServerError::Memory(error)));
        }
    };
    #[cfg(feature = "websocket")]
    let pending_upgrade = std::mem::DropGuard::new(pending_upgrade, cancel_unstarted_upgrade);
    let mut response = Some(prepared.response);
    let mut finish = Some(prepared.finish);
    let mut replaced_producer = false;
    for hook in response_hooks.iter() {
        let hook_request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => {
                return Exit::Fail((policy.native_error)(ServerError::Memory(error)));
            }
        };
        let Some(current) = response.take() else {
            return Exit::Die(Defect::static_message("fast deferred response missing"));
        };
        match effect::effect! {
            run_in_context;
            context: context,
            program: hook(hook_request, current),
            environment: env.clone(),
        }
        .await
        {
            Exit::Success(next) => response = Some(next),
            Exit::Fail(error) => {
                let recovered = effect::effect! {
                    run_in_context;
                    context: context,
                    program: on_error(error),
                    environment: env.clone(),
                }
                .await;
                let Exit::Success(fallback_reply) = recovered else {
                    return Exit::Success(());
                };
                let req2 = match request.try_clone() {
                    Ok(req) => req,
                    Err(err) => {
                        return Exit::Fail((policy.native_error)(ServerError::Memory(err)));
                    }
                };
                let scope2 = match scope.try_clone() {
                    Ok(s) => s,
                    Err(err) => {
                        return Exit::Fail((policy.native_error)(ServerError::Memory(err)));
                    }
                };
                match effect::effect! {
                    run_in_context;
                    context: context,
                    program: fallback_reply.prepare(
                        req2,
                        scope2,
                        policy.body,
                        policy.native_error.clone(),
                        None,
                        reply_storage,
                    ),
                    environment: env.clone(),
                }
                .await
                {
                    Exit::Success(next_prepared) => {
                        response = Some(next_prepared.response);
                        finish = Some(next_prepared.finish);
                        prepared.completion = next_prepared.completion;
                        replaced_producer = true;
                    }
                    Exit::Fail(e) => return Exit::Fail(e),
                    Exit::Die(d) => return Exit::Die(d),
                    Exit::Interrupted => return Exit::Interrupted,
                    Exit::FinalizationFailed(f) => return Exit::FinalizationFailed(f),
                }
                break;
            }
            Exit::Die(d) => return Exit::Die(d),
            Exit::Interrupted => return Exit::Interrupted,
            Exit::FinalizationFailed(f) => return Exit::FinalizationFailed(f),
        }
    }
    let _ = replaced_producer;
    let Some(mut response) = response.take() else {
        return Exit::Die(Defect::static_message("fast deferred response missing"));
    };
    #[cfg(feature = "websocket")]
    let publishes_upgrade = reconcile_pending_upgrade(
        pending_upgrade.as_ref(),
        &response,
        replaced_producer,
        &mut finish,
    );
    if owner
        .apply_fast_response_limits(&mut response, None)
        .is_err()
    {
        #[cfg(feature = "websocket")]
        if publishes_upgrade && let Some(pending) = &*pending_upgrade {
            pending.cancel_unstarted();
        }
        drop(finish);
        drop(response);
        return Exit::Success(());
    }
    prepared.completion.arm();
    if handoff.send_response(response).is_err() {
        #[cfg(feature = "websocket")]
        if publishes_upgrade && let Some(pending) = &*pending_upgrade {
            pending.cancel_unstarted();
            finish = None;
        }
        let _ = request.cancellation().request();
    }
    match finish {
        Some(work) => {
            effect::effect! {
                run_in_context;
                context: context,
                program: work,
                environment: env,
            }
            .await
        }
        None => Exit::Success(()),
    }
}

type ExecuteEndpointArgs<E, R> = (
    Arc<Boundary<E, R>>,
    Request,
    Endpoint<E, R>,
    InnerOutput<E, R>,
    Option<NativeSlotOwner<E, R>>,
    Option<DispatchPublications<E, R>>,
);
async fn execute_endpoint_witness<E, R>(
    args: ExecuteEndpointArgs<E, R>,
    env: Arc<R>,
    context: NativeContext,
) -> Exit<(), E>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let (owner, request_for_work, endpoint, output, work_slot, publications) = args;
    let disconnected = match request_for_work.cancellation().try_clone() {
        Ok(token) => token,
        Err(error) => {
            return Exit::Fail((owner.policy.native_error)(ServerError::Memory(error)));
        }
    };
    let interrupted = match context.cancellation().and_then(Cancellation::try_clone) {
        Ok(token) => token,
        Err(error) => {
            return Exit::Fail((owner.policy.native_error)(ServerError::Memory(error)));
        }
    };
    let disconnected_wait = match disconnected.try_cancelled() {
        Ok(wait) => wait,
        Err(error) => {
            return Exit::Fail((owner.policy.native_error)(ServerError::Memory(error)));
        }
    };
    native_io(env.tokio().clone(), async move {
        let executing = owner.execute(
            request_for_work,
            endpoint,
            output,
            context,
            work_slot,
            publications,
        );
        pin!(executing);
        select! {
            exit = &mut executing => exit,
            () = disconnected_wait => {
                let _ = interrupted.request();
                executing.await
            }
        }
    })
    .await
}

type OrdinaryCompletionArgs<E, R> = (
    Effect<(), E, R>,
    ServerPolicy<E, R>,
    BodySignalState<E, R>,
    Request,
    InnerOutput<E, R>,
    bool,
);
async fn ordinary_completion_witness<E, R>(
    args: OrdinaryCompletionArgs<E, R>,
    selected: Arc<R>,
    context: NativeContext,
) -> Exit<(), E>
where
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let (work, policy, final_state, observation_request, completion_output, outer_owned) = args;
    let exit = effect::effect! {
        run_in_context;
        context: context,
        program: work,
        environment: selected.clone(),
    }
    .await;
    if outer_owned {
        return exit;
    }
    let body = final_state.outcome();
    let committed = completion_output.is_none();
    let completion = RequestCompletion {
        exit,
        body,
        committed,
    };
    let observations = policy
        .observers
        .iter()
        .map(|observe| observe(&selected, &observation_request, &completion))
        .collect::<Vec<_>>();
    let mut exit = completion.exit;
    for observation in observations {
        let observed = effect::effect! {
            run_in_context;
            context: context,
            program: effect_uninterruptible! { program: observation, },
            environment: selected.clone(),
        }
        .await;
        exit = combine_completion(exit, observed);
    }
    exit
}

/// Exact compiler-derived frame layouts for internal host and request execution machinery.
pub struct HostExecutionLayouts {
    pub recipe: std::alloc::Layout,
    pub work: std::alloc::Layout,
    pub cleanup_run: std::alloc::Layout,
    pub scope_callback: std::alloc::Layout,
}

/// Measure exact compiler-derived frame layouts for `PreparedServer::with_host` and its
/// internal serving, connection, dispatch, selection, completion, and reply machinery.
///
/// # Errors
///
/// Returns arithmetic overflow or invalid layout if any measured frame layout cannot be represented.
#[allow(clippy::too_many_lines)]
pub fn host_execution_layouts<A, E, R>(
    finalizers_per_scope: usize,
) -> Result<HostExecutionLayouts, MemoryError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    const fn recipe_capture_layout<C, Err>() -> std::alloc::Layout {
        std::alloc::Layout::new::<(Mutex<Option<C>>, fn(MemoryError) -> Err)>()
    }

    let close_a = effect::PreparedScopeClose::<A, E, ()>::demand(finalizers_per_scope)?;
    let close_unit = effect::PreparedScopeClose::<(), E, ()>::demand(finalizers_per_scope)?;
    let [owned_value_work_pending, owned_value_work_complete] =
        Effect::<A, E, R>::owned_run_work_layouts();
    let [owned_unit_work_pending, owned_unit_work_complete] =
        Effect::<(), E, R>::owned_run_work_layouts();
    let sync_a = Effect::<A, E, R>::sync_execution_layout()?;
    let sync_u = Effect::<(), E, R>::sync_execution_layout()?;
    let (host_r, [host_w0, host_w1]) =
        crate::endpoint::native_once_in_args_layouts(run_host_invocation_witness::<A, E, R>);
    let (serve_r, [serve_w0, serve_w1]) =
        crate::endpoint::native_once_in_args_layouts(serve_connections_witness::<E, R>);
    let (conn_r, [conn_w0, conn_w1]) =
        crate::endpoint::native_once_in_args_layouts(connection_input_witness::<E, R>);
    let (ord_conn_r, [ord_conn_w0, ord_conn_w1]) =
        crate::endpoint::native_once_in_args_layouts(ordinary_connection_witness::<E, R>);
    let (exec_native_r, [exec_native_w0, exec_native_w1]) =
        crate::endpoint::native_once_in_args_layouts(execute_native_witness::<E, R>);
    let (sel_r, [sel_w0, sel_w1]) =
        crate::endpoint::native_once_in_args_layouts(complete_selection_witness::<E, R>);
    let (exec_ep_r, [exec_ep_w0, exec_ep_w1]) =
        crate::endpoint::native_once_in_args_layouts(execute_endpoint_witness::<E, R>);
    let (finish_r, [finish_w0, finish_w1]) =
        crate::endpoint::native_once_in_args_layouts(finish_native_witness::<E, R>);
    let (fast_def_r, [fast_def_w0, fast_def_w1]) =
        crate::endpoint::native_once_in_args_layouts(fast_deferred_reply_witness::<E, R>);
    let (ord_comp_r, [ord_comp_w0, ord_comp_w1]) =
        crate::endpoint::native_once_in_args_layouts(ordinary_completion_witness::<E, R>);

    let recipe = crate::partition_demand::layout_envelope(&[
        std::alloc::Layout::new::<HostScopes<E, R>>(),
        std::alloc::Layout::new::<(Effect<A, E, R>, fn(MemoryError) -> E, fn(MemoryError) -> E)>(),
        std::alloc::Layout::new::<(Effect<(), E, R>, fn(MemoryError) -> E, fn(MemoryError) -> E)>(),
        Effect::<A, E, R>::owned_run_frame_layout(),
        Effect::<(), E, R>::owned_run_frame_layout(),
        host_r,
        serve_r,
        conn_r,
        ord_conn_r,
        exec_native_r,
        sel_r,
        exec_ep_r,
        finish_r,
        fast_def_r,
        ord_comp_r,
        recipe_capture_layout::<
            (
                Reply<E, R>,
                Request,
                Scope<E>,
                crate::BodyPolicy,
                Arc<dyn Fn(ServerError) -> E + Send + Sync>,
                Option<crate::BodyAdmission<E>>,
                Option<effect::EffectConstruction<R, E>>,
            ),
            E,
        >(),
    ])?;

    let work = crate::partition_demand::layout_envelope(&[
        owned_value_work_pending,
        owned_value_work_complete,
        owned_unit_work_pending,
        owned_unit_work_complete,
        sync_a,
        sync_u,
        close_a.frame_layout,
        close_unit.frame_layout,
        host_w0,
        host_w1,
        serve_w0,
        serve_w1,
        conn_w0,
        conn_w1,
        ord_conn_w0,
        ord_conn_w1,
        exec_native_w0,
        exec_native_w1,
        sel_w0,
        sel_w1,
        exec_ep_w0,
        exec_ep_w1,
        finish_w0,
        finish_w1,
        fast_def_w0,
        fast_def_w1,
        ord_comp_w0,
        ord_comp_w1,
    ])?;

    // `effect_uninterruptible!` sets `cleanup: true`, routing protected `serving`, `connection`,
    // `execute_native`, `on_error`, `observation`, `join`, and `interrupt` work frames through
    // `RunFrames::cleanup`, so `cleanup_run` envelopes `work` as well as scope-close frames.
    let cleanup_run = crate::partition_demand::layout_envelope(&[
        work,
        close_a.cleanup_frame_layout,
        close_unit.cleanup_frame_layout,
        close_a.frame_layout,
        close_unit.frame_layout,
        effect::PreparedCleanupPool::<E>::frame_layout(),
        Effect::<A, E, R>::owned_run_frame_layout(),
        Effect::<(), E, R>::owned_run_frame_layout(),
        sync_a,
        sync_u,
    ])?;

    let scope_callback = crate::partition_demand::layout_envelope(&[
        close_a.frame_layout,
        close_unit.frame_layout,
        std::alloc::Layout::new::<HostScopes<E, R>>(),
        Effect::<A, E, R>::owned_run_frame_layout(),
        Effect::<(), E, R>::owned_run_frame_layout(),
    ])?;

    Ok(HostExecutionLayouts {
        recipe,
        work,
        cleanup_run,
        scope_callback,
    })
}

/// Typed host failure renderer.
type ErrorRenderer<E, R> = dyn Fn(E) -> Effect<Reply<E, R>, E, R> + Send + Sync;

/// Observer of the selected environment and terminal request outcome.
type CompletionObserver<E, R> =
    dyn Fn(&R, &Request, &RequestCompletion<E>) -> Effect<(), E, R> + Send + Sync;

/// Native router configuration without endpoint execution.
type RouterConfigurator = dyn Fn(axum::Router) -> Result<axum::Router, ServerError> + Send + Sync;
