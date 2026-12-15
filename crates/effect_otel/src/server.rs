//! Optional request propagation and final-body observation over Server's owners.
//!
//! Extraction and the single request span belong to `Server::around_selection`,
//! after route classification and before authentication or environment resolution.
//! Its poll context covers native authentication and the complete selected request
//! scope, including delivery and joined asynchronous cleanup. Completion
//! observation uses `ServerPolicy::on_exit`; response construction is not completion.
//! This module neither consumes a request body nor constructs an axum/Effect runtime.

use crate::signals::SharedSignalRecord;
use crate::{HasOtel, NativeError, Otel, OtelContext, Propagation};
use crate::{effect_future, effect_sync, effect_try_sync, otel};
use effect::memory::{ErasedSharedFrame, FramePool, MemoryError};
use effect::{Clock, Effect, EffectConstruction, Exit, PrimaryOutcomeRef, SpanOutcome};
use effect::{effect, service};
use effect_server::server;
use effect_server::{BodyOutcome, Request, RequestCompletion, Server};
use opentelemetry::propagation::{Extractor, Injector};
use std::alloc::Layout;
use std::sync::Arc;
use std::time::Duration;

/// Borrowed native HTTP carrier; no request/header payload is duplicated.
pub struct HeaderExtractor<'a> {
    /// Native structured map retains repeated headers and original validation.
    headers: &'a http::HeaderMap,
}
impl<'a> HeaderExtractor<'a> {
    /// Borrow headers for the synchronous native propagator call only.
    #[must_use]
    pub const fn new(headers: &'a http::HeaderMap) -> Self {
        Self { headers }
    }
}
impl Extractor for HeaderExtractor<'_> {
    /// Malformed nontext fields are absent to the selected native propagator.
    fn get(&self, key: &str) -> Option<&str> {
        self.headers.get(key)?.to_str().ok()
    }
    /// Native protocol field names are borrowed, never case-reencoded payloads.
    fn keys(&self) -> Vec<&str> {
        self.headers.keys().map(http::HeaderName::as_str).collect()
    }
    /// Retain repeated carrier values for native composite/W3C propagation.
    fn get_all(&self, key: &str) -> Option<Vec<&str>> {
        let values = self
            .headers
            .get_all(key)
            .iter()
            .filter_map(|value| value.to_str().ok())
            .collect::<Vec<_>>();
        if values.is_empty() {
            None
        } else {
            Some(values)
        }
    }
}

/// Checked native injection carrier retaining invalid native header failures.
pub struct HeaderInjector<'a> {
    /// Fresh outbound header owner; no native body is retained here.
    headers: &'a mut http::HeaderMap,
    /// Native propagator's infallible trait is widened at `finish`.
    error: Option<NativeError>,
}
impl<'a> HeaderInjector<'a> {
    /// Borrow a mutable carrier for one injection without copying headers/body.
    #[must_use]
    pub const fn new(headers: &'a mut http::HeaderMap) -> Self {
        Self {
            headers,
            error: None,
        }
    }
    /// Recover native header validation after the official infallible setter calls.
    ///
    /// # Errors
    /// Returns the first header name/value validation failure recorded during injection.
    pub fn finish(self) -> Result<(), NativeError> {
        self.error.map_or(Ok(()), Err)
    }
}
impl Injector for HeaderInjector<'_> {
    /// Replace an official propagation field only after native name/value validation.
    fn set(&mut self, key: &str, value: String) {
        if self.error.is_some() {
            return;
        }
        let name = match http::HeaderName::from_bytes(key.as_bytes()) {
            Ok(name) => name,
            Err(error) => {
                self.error = Some(NativeError::Native(effect::Defect::new(error.to_string())));
                return;
            }
        };
        match http::HeaderValue::try_from(value) {
            Ok(value) => {
                self.headers.insert(name, value);
            }
            Err(error) => {
                self.error = Some(NativeError::Native(effect::Defect::new(error.to_string())));
            }
        }
    }
}

/// Private parsed parent metadata; telemetry context grants no authentication authority.
#[derive(Clone)]
struct IncomingContext {
    /// Detached native propagation identity produced by the selected parser.
    context: OtelContext,
}
/// Private per-request span observation, retained beyond native body completion.
#[derive(Clone)]
struct ActiveRequest {
    /// Detached context contains no live native span handle or cleanup owner.
    context: OtelContext,
    /// Core monotonic origin used only to compute a duration, never an epoch.
    started: Option<Duration>,
    /// Identity of the selected clock service; different origins cannot be subtracted.
    /// The address is local metadata only, never dereferenced or exported.
    clock_origin: Option<usize>,
}

/// Extract/install a parent lazily before authentication and resolving request `R`.
///
/// Missing/malformed values follow the selected native propagator's contract;
/// actual propagator panics remain typed through the caller's error mapping.
/// `install` invokes this inside the early outer selection decorator, before the
/// span starts; manually appending it after authentication hooks loses that order.
pub fn extract_parent<E, R>(
    storage: &EffectConstruction<R, E>,
    request: Request,
    propagation: Propagation,
    on_error: impl Fn(NativeError) -> E + Send + Sync + 'static,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    effect_try_sync! {
        storage: storage,
        body: move || {
            let context = propagation.extract_headers(&OtelContext::default(), request.headers())?;
            request.insert_extension(IncomingContext { context });
            Ok(())
        },
        on_error: on_error,
    }
}

/// Borrow the extracted detached identity for a native request environment resolver.
/// This metadata never verifies a user, principal, permission or storage handle.
#[must_use]
pub fn incoming_context(request: &Request) -> Option<OtelContext> {
    request.with_extensions(|extensions| {
        extensions
            .get::<IncomingContext>()
            .map(|value| value.context.clone())
    })
}

/// Application-selected safe server span metadata, with no raw request serializer.
pub struct RequestSpan {
    /// Stable operation name, typically derived from matched route identity.
    pub name: Arc<str>,
    /// Typed attributes pass the configured `OTel` redactor before export.
    pub attributes: Vec<opentelemetry::KeyValue>,
}

/// Zero-heap borrowed server span metadata staged directly into prepared regional
/// signal storage without per-request `Arc<str>` or `Vec<KeyValue>` allocations.
#[derive(Clone, Copy, Debug)]
pub struct PreparedRequestSpan<'a> {
    /// Stable operation name, typically borrowed from matched route identity or static text.
    pub name: &'a str,
    /// Borrowed typed attributes passed to the configured prepared `OTel` redactor before export.
    pub attributes: &'a [opentelemetry::KeyValue],
}

/// Result of lazy request parent extraction and optional span-metadata selection.
enum SelectionSpan {
    /// Ordinary request span metadata succeeded; wrap execution in a server span with this parent.
    TracedOrdinary {
        /// Retained request handle for capturing active span context and clock origin.
        request: Request,
        /// Detached parent extracted from inbound request headers.
        parent: OtelContext,
        /// Caller-selected server span name and attributes.
        span: RequestSpan,
    },
    /// Prepared request span metadata was staged into regional signal storage.
    TracedPrepared {
        /// Retained request handle for capturing active span context and clock origin.
        request: Request,
        /// Detached parent extracted from inbound request headers.
        parent: OtelContext,
        /// Pre-retained core span name shared across requests without allocation.
        core_name: Arc<str>,
        /// Staged regional signal record holding `otel.name` and redacted attributes.
        record: SharedSignalRecord,
    },
    /// Metadata callback panicked or omitted a span; preserve the extracted context via an envelope.
    Detached(
        #[doc = "Detached parent context retained after a metadata callback panic or omission."]
        OtelContext,
    ),
}

/// Regional frame payload storing prepared `RequestHooks` callbacks without global-heap `Arc`s.
struct PreparedHooksPayload<M, O> {
    /// Callback supplying zero-heap borrowed span metadata per request.
    metadata: M,
    /// Callback constructing the completion observation Effect.
    observe: O,
    /// Pre-retained core span name shared across requests without per-request allocation.
    core_span_name: Arc<str>,
}

/// Type-erased callback table borrowed from a prepared `RequestHooks` regional frame.
type PreparedHooksVtable<'a, E, R> = (
    &'a (dyn Fn(&Request, &mut dyn FnMut(PreparedRequestSpan<'_>)) + Send + Sync),
    &'a (dyn Fn(RequestObservation) -> Effect<(), E, R> + Send + Sync),
    &'a Arc<str>,
);

/// Type-erased accessor borrowing prepared `RequestHooks` callbacks from their regional frame.
type PreparedHooksDispatch<E, R> =
    for<'a> fn(&'a ErasedSharedFrame) -> Option<PreparedHooksVtable<'a, E, R>>;

/// Backing storage for ordinary or prepared `RequestHooks` callbacks.
enum RequestHooksStorage<E: Send + 'static, R: HasOtel + Send + Sync + 'static> {
    /// Ordinary shared-callback storage (from [`RequestHooks::new`]).
    Ordinary {
        /// Request span metadata selector.
        metadata: Arc<dyn Fn(&Request) -> RequestSpan + Send + Sync>,
        /// Terminal completion observer factory.
        observe: Arc<dyn Fn(RequestObservation) -> Effect<(), E, R> + Send + Sync>,
        /// Native error projection.
        on_error: Arc<dyn Fn(NativeError) -> E + Send + Sync>,
    },
    /// Regional frame-stored callbacks with zero global-heap `Arc`s (from [`RequestHooks::new_prepared`]).
    Prepared {
        /// Regional frame retaining `PreparedHooksPayload<M, O>`.
        owner: ErasedSharedFrame,
        /// Checked typed accessor borrowing the retained callbacks.
        dispatch: PreparedHooksDispatch<E, R>,
        /// Zero-allocation function pointer mapping native errors into `E`.
        on_error: fn(NativeError) -> E,
    },
}

impl<E: Send + 'static, R: HasOtel + Send + Sync + 'static> RequestHooksStorage<E, R> {
    /// Retain another handle using checked regional ownership.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary {
                metadata,
                observe,
                on_error,
            } => Ok(Self::Ordinary {
                metadata: Arc::clone(metadata),
                observe: Arc::clone(observe),
                on_error: Arc::clone(on_error),
            }),
            Self::Prepared {
                owner,
                dispatch,
                on_error,
            } => Ok(Self::Prepared {
                owner: owner.try_clone()?,
                dispatch: *dispatch,
                on_error: *on_error,
            }),
        }
    }
}

/// Install propagation, the outer request span and joined completion observation.
///
/// `around_selection` runs with the original host `R`, after route classification
/// and matched metadata. Extraction precedes the single request span, every
/// authentication/culture hook and `RequestBinding`. Server hands that decorated
/// `NativeContext` to authentication and retains it through the selected `R`,
/// endpoint/native response, actual body delivery, cleanup and terminal observers.
/// Native short circuits use the same boundary. The selected request environment
/// must share the root's core tracer/OTel services so checked span operations refer
/// to the same native map; no global provider bridges distinct environments.
/// A metadata callback panic is diagnostic-only and the original request program
/// still runs under the extracted detached context. Extraction failures are
/// explicitly checked through `on_error`. No later hook extracts again or starts
/// another request span; Web's installer declaration order cannot move extraction
/// behind its `before_environment` authentication features.
/// No provider, exporter, listener, request body or application error is created
/// or serialized here. Observer errors retain Server's complete primary outcome.
///
/// # Errors
/// Returns the actual memory refusal if hook storage or propagation controls cannot be retained.
pub fn install<E, R>(
    storage: &EffectConstruction<R, E>,
    server: Server<E, R>,
    propagation: Propagation,
    metadata: impl Fn(&Request) -> RequestSpan + Send + Sync + 'static,
    observe: impl Fn(RequestObservation) -> Effect<(), E, R> + Send + Sync + 'static,
    on_error: impl Fn(NativeError) -> E + Send + Sync + 'static,
) -> Result<Server<E, R>, MemoryError>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    otel! {
        install_request_hooks;
        hooks: RequestHooks::new(storage, metadata, observe, on_error)?,
        server: server,
        propagation: propagation,
    }
}

/// Retain the selected metadata, observer and error projection for reuse across
/// server installations. Each observer produces a typed Effect in the host's `R`.
pub struct RequestHooks<E: Send + 'static, R: HasOtel + Send + Sync + 'static> {
    /// Prepared construction backing framing every hook Effect in `R`.
    storage: EffectConstruction<R, E>,
    /// Ordinary or regional frame-backed hook callbacks.
    callbacks: RequestHooksStorage<E, R>,
}

impl<E: Send + 'static, R: HasOtel + Send + Sync + 'static> RequestHooks<E, R> {
    /// Exact control-frame layout reserved from `frames` by [`Self::new_prepared`]
    /// for the supplied prepared metadata and completion observer closures.
    #[must_use]
    pub const fn control_frame_layout<M, O>(_metadata: &M, _observe: &O) -> Layout
    where
        M: Fn(&Request, &mut dyn FnMut(PreparedRequestSpan<'_>)) + Send + Sync + 'static,
        O: Fn(RequestObservation) -> Effect<(), E, R> + Send + Sync + 'static,
    {
        Layout::new::<PreparedHooksPayload<M, O>>()
    }

    /// Retain another handle to the same backing, propagating refusal before publishing an alias.
    ///
    /// # Errors
    /// Returns the actual memory refusal if construction or regional callback storage cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            storage: self.storage.try_clone()?,
            callbacks: self.callbacks.try_clone()?,
        })
    }

    /// Select the request span metadata, observer and native error mapping using
    /// ordinary callback ownership while framing all constructed Effects in `storage`.
    ///
    /// # Errors
    /// Returns the actual memory refusal if `storage` cannot be retained.
    pub fn new(
        storage: &EffectConstruction<R, E>,
        metadata: impl Fn(&Request) -> RequestSpan + Send + Sync + 'static,
        observe: impl Fn(RequestObservation) -> Effect<(), E, R> + Send + Sync + 'static,
        on_error: impl Fn(NativeError) -> E + Send + Sync + 'static,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            storage: storage.try_clone()?,
            callbacks: RequestHooksStorage::Ordinary {
                metadata: Arc::new(metadata),
                observe: Arc::new(observe),
                on_error: Arc::new(on_error),
            },
        })
    }

    /// Store prepared request metadata and completion observer callbacks in one
    /// caller-provisioned regional frame from `frames` (zero global-heap `Arc`s
    /// for closures and zero per-request `Arc<str>` or `Vec<KeyValue>` allocations).
    ///
    /// `core_span_name` is retained once at startup for core `Effect::with_span_with_storage`
    /// while each request's borrowed `PreparedRequestSpan::name` and attributes are staged
    /// directly into `OtelBackend`'s prepared signal storage (`otel.name`).
    ///
    /// # Errors
    /// Returns the actual memory refusal if `frames` or `storage` cannot admit the hook payload.
    pub fn new_prepared<M, O>(
        frames: &FramePool<'static>,
        storage: &EffectConstruction<R, E>,
        core_span_name: Arc<str>,
        metadata: M,
        observe: O,
        on_error: fn(NativeError) -> E,
    ) -> Result<Self, MemoryError>
    where
        M: Fn(&Request, &mut dyn FnMut(PreparedRequestSpan<'_>)) + Send + Sync + 'static,
        O: Fn(RequestObservation) -> Effect<(), E, R> + Send + Sync + 'static,
    {
        let storage = storage.try_clone()?;
        let owner = frames
            .reserve()?
            .initialize_shared(PreparedHooksPayload {
                metadata,
                observe,
                core_span_name,
            })
            .into_erased();
        Ok(Self {
            storage,
            callbacks: RequestHooksStorage::Prepared {
                owner,
                dispatch: |owner| {
                    let payload = owner.downcast_ref::<PreparedHooksPayload<M, O>>()?;
                    Some((&payload.metadata, &payload.observe, &payload.core_span_name))
                },
                on_error,
            },
        })
    }

    /// Map a checked composition refusal through the same selected request policy.
    #[must_use]
    pub fn map_error(&self, error: NativeError) -> E {
        match &self.callbacks {
            RequestHooksStorage::Ordinary { on_error, .. } => on_error(error),
            RequestHooksStorage::Prepared { on_error, .. } => on_error(error),
        }
    }

    /// Extract inbound propagation headers and select ordinary or staged regional span metadata.
    fn select_request_span(
        &self,
        env: &R,
        request: &Request,
        propagation: &Propagation,
    ) -> Result<SelectionSpan, E> {
        let context = propagation
            .extract_headers(&OtelContext::default(), request.headers())
            .map_err(|error| self.map_error(error))?;
        request.insert_extension(IncomingContext {
            context: context.clone(),
        });
        match &self.callbacks {
            RequestHooksStorage::Ordinary { metadata, .. } => {
                let span = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    metadata(request)
                })) {
                    Ok(span) => Some(span),
                    Err(panic) => {
                        env.otel().record_failure(effect::Defect::from_panic(panic));
                        None
                    }
                };
                match span {
                    Some(span) => {
                        let request = request
                            .try_clone()
                            .map_err(|error| self.map_error(NativeError::Memory(error)))?;
                        Ok(SelectionSpan::TracedOrdinary {
                            request,
                            parent: context,
                            span,
                        })
                    }
                    None => Ok(SelectionSpan::Detached(context)),
                }
            }
            RequestHooksStorage::Prepared {
                owner, dispatch, ..
            } => {
                let Some((metadata, _, core_span_name)) = dispatch(owner) else {
                    return Err(
                        self.map_error(NativeError::Memory(MemoryError::UnsupportedRunContract))
                    );
                };
                let mut staged: Option<Result<SharedSignalRecord, NativeError>> = None;
                let ran = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    metadata(request, &mut |span: PreparedRequestSpan<'_>| {
                        if staged.is_none() {
                            staged =
                                Some(env.otel().stage_prepared_signal(span.name, span.attributes));
                        }
                    });
                }));
                if let Err(panic) = ran {
                    env.otel().record_failure(effect::Defect::from_panic(panic));
                    return Ok(SelectionSpan::Detached(context));
                }
                match staged {
                    Some(Ok(record)) => {
                        let request = request
                            .try_clone()
                            .map_err(|error| self.map_error(NativeError::Memory(error)))?;
                        Ok(SelectionSpan::TracedPrepared {
                            request,
                            parent: context,
                            core_name: Arc::clone(core_span_name),
                            record,
                        })
                    }
                    Some(Err(error)) => {
                        env.otel().record_failure(error.into_defect());
                        Ok(SelectionSpan::Detached(context))
                    }
                    None => Ok(SelectionSpan::Detached(context)),
                }
            }
        }
    }

    /// Invoke the retained completion observer directly without per-request `Arc` boxing.
    fn observe_summary(&self, summary: RequestObservation) -> Effect<(), E, R> {
        match &self.callbacks {
            RequestHooksStorage::Ordinary { observe, .. } => observe(summary),
            RequestHooksStorage::Prepared {
                owner, dispatch, ..
            } => {
                let Some((_, observe, _)) = dispatch(owner) else {
                    let mapped =
                        self.map_error(NativeError::Memory(MemoryError::UnsupportedRunContract));
                    return effect::effect_from_result! {
                        once;
                        storage: &self.storage,
                        result: Err::<(), _>(mapped),
                    };
                };
                observe(summary)
            }
        }
    }

    /// Install the retained hooks using the server's outer selection and completion boundaries.
    /// Every constructed Effect is framed in the retained `storage`.
    ///
    /// # Errors
    /// Returns the actual memory refusal if hook or storage ownership cannot be retained.
    pub fn install(
        &self,
        server: Server<E, R>,
        propagation: Propagation,
    ) -> Result<Server<E, R>, MemoryError> {
        let selection_hooks = self.try_clone()?;
        let observe_hooks = self.try_clone()?;
        Ok(server! {
            source: server,
            around_selection(move |request, complete| {
                let storage = &selection_hooks.storage;
                let hooks = match selection_hooks.try_clone() {
                    Ok(hooks) => hooks,
                    Err(error) => {
                        let mapped = selection_hooks.map_error(NativeError::Memory(error));
                        return effect::effect_from_result! {
                            once;
                            storage: storage,
                            result: Err::<(), _>(mapped),
                        };
                    }
                };
                let propagation = match propagation.try_clone() {
                    Ok(propagation) => propagation,
                    Err(error) => {
                        let mapped = selection_hooks.map_error(NativeError::Memory(error));
                        return effect::effect_from_result! {
                            once;
                            storage: storage,
                            result: Err::<(), _>(mapped),
                        };
                    }
                };
                let bind_storage = match storage.try_clone() {
                    Ok(storage) => storage,
                    Err(error) => return Effect::construction_refused(storage, error),
                };
                let selected = service! {
                    storage: storage,
                    env: move |env: &R| hooks.select_request_span(env, &request, &propagation),
                };
                effect! {
                    bind;
                    storage: storage,
                    program: selected,
                    body: move |selected| {
                        let complete = match complete.try_clone_recipe() {
                            Ok(complete) => complete,
                            Err(error) => return Effect::construction_refused(&bind_storage, error),
                        };
                        match selected {
                            Ok(SelectionSpan::TracedOrdinary {
                                request,
                                parent,
                                span,
                            }) => trace_request_with_parent_in(
                                &bind_storage,
                                request,
                                Some(parent),
                                span.name,
                                span.attributes,
                                complete,
                            ),
                            Ok(SelectionSpan::TracedPrepared {
                                request,
                                parent,
                                core_name,
                                record,
                            }) => trace_request_staged_in(
                                &bind_storage,
                                request,
                                Some(parent),
                                core_name,
                                record,
                                complete,
                            ),
                            Ok(SelectionSpan::Detached(context)) => {
                                otel! {
                                    envelope;
                                    storage: &bind_storage,
                                    context: context,
                                    program: complete,
                                }
                            }
                            Err(error) => effect::effect_from_result! {
                                once;
                                storage: &bind_storage,
                                result: Err::<(), _>(error),
                            },
                        }
                    },
                }
            }),
            on_exit(move |_, request, completion| {
                observe_completion_with_hooks(&observe_hooks, request, completion)
            }),
        })
    }

    /// Install prepared regional hooks onto `server`, rejecting ordinary heap-backed
    /// [`RequestHooks::new`] instances with [`MemoryError::UnsupportedRunContract`].
    ///
    /// # Errors
    /// Returns [`MemoryError::UnsupportedRunContract`] if these hooks were not built
    /// with [`Self::new_prepared`], or any regional ownership refusal.
    pub fn install_prepared(
        &self,
        server: Server<E, R>,
        propagation: Propagation,
    ) -> Result<Server<E, R>, MemoryError> {
        if !matches!(self.callbacks, RequestHooksStorage::Prepared { .. }) {
            return Err(MemoryError::UnsupportedRunContract);
        }
        self.install(server, propagation)
    }
}

/// Wrap the supplied complete request Effect on the existing span lifetime path.
///
/// The host passes its `around_selection` program here after parent extraction.
/// Its existing continuation spans native authentication, R selection and the
/// complete scoped response through observers. Wrapping only endpoint
/// `Reply` construction or an inner pipeline would end before cleanup and is not
/// this contract. `name` and typed attributes are application-selected safe
/// metadata: no URI/query/cookie/authorization/body value is serialized implicitly.
pub fn trace_request<E, R>(
    request: Request,
    name: impl Into<Arc<str>>,
    attributes: Vec<opentelemetry::KeyValue>,
    complete_request: Effect<(), E, R>,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    let parent = incoming_context(&request);
    trace_request_with_parent(request, parent, name, attributes, complete_request)
}

/// Framed prepared counterpart of [`trace_request`] drawing all recipe and
/// poll-hook storage from `storage`.
pub fn trace_request_in<E, R>(
    storage: &EffectConstruction<R, E>,
    request: Request,
    name: impl Into<Arc<str>>,
    attributes: Vec<opentelemetry::KeyValue>,
    complete_request: Effect<(), E, R>,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    let parent = incoming_context(&request);
    trace_request_with_parent_in(storage, request, parent, name, attributes, complete_request)
}

/// Capture active span context and clock origin into `request` extensions, framed in `storage`.
fn capture_active_request_in<E, R>(
    storage: &EffectConstruction<R, E>,
    request: Request,
    complete_request: Effect<(), E, R>,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    let inner_storage = match storage.try_clone() {
        Ok(storage) => storage,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let capture = effect_future! {
        exit_with_context;
        storage: storage,
        body: move |env: Arc<R>, native| {
            let exit = match native.trace() {
                Ok(trace) => match env.otel().current_otel_context(trace) {
                    Ok(context) => {
                        let (started, clock_origin) = match std::panic::catch_unwind(
                            std::panic::AssertUnwindSafe(|| {
                                let clock = env.clock();
                                (clock.now(), clock_origin(clock))
                            }),
                        ) {
                            Ok((now, origin)) => (Some(now), Some(origin)),
                            Err(panic) => {
                                env.otel().record_failure(effect::Defect::from_panic(panic));
                                (None, None)
                            }
                        };
                        request.insert_extension(ActiveRequest {
                            context,
                            started,
                            clock_origin,
                        });
                        Exit::Success(())
                    }
                    Err(defect) => Exit::Die(defect),
                },
                Err(error) => Exit::Die(effect::Defect::from(error)),
            };
            std::future::ready(exit)
        },
    };
    effect! {
        bind;
        storage: storage,
        program: capture,
        body: move |()| match complete_request.try_clone_recipe() {
            Ok(complete) => complete,
            Err(error) => Effect::construction_refused(&inner_storage, error),
        },
    }
}

/// Wrap the complete request Effect with an already resolved optional parent context,
/// framed in `storage`.
fn trace_request_with_parent_in<E, R>(
    storage: &EffectConstruction<R, E>,
    request: Request,
    parent: Option<OtelContext>,
    name: impl Into<Arc<str>>,
    attributes: Vec<opentelemetry::KeyValue>,
    complete_request: Effect<(), E, R>,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    let program = capture_active_request_in(storage, request, complete_request);
    otel! {
        storage: storage,
        name: name,
        kind: opentelemetry::trace::SpanKind::Server,
        parent_option: parent,
        attributes: attributes,
        effect: program,
    }
}

/// Wrap the complete request Effect with a pre-staged regional `SharedSignalRecord`,
/// framed in `storage` with zero per-request `Arc<SpanOptions>` or `Vec<KeyValue>`.
fn trace_request_staged_in<E, R>(
    storage: &EffectConstruction<R, E>,
    request: Request,
    parent: Option<OtelContext>,
    core_name: Arc<str>,
    record: SharedSignalRecord,
    complete_request: Effect<(), E, R>,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    let program = capture_active_request_in(storage, request, complete_request);
    Otel::span_staged_in(
        storage,
        core_name,
        opentelemetry::trace::SpanKind::Server,
        parent,
        record,
        program,
    )
}

/// Wrap the complete request Effect with an already resolved optional parent context (ordinary).
fn trace_request_with_parent<E, R>(
    request: Request,
    parent: Option<OtelContext>,
    name: impl Into<Arc<str>>,
    attributes: Vec<opentelemetry::KeyValue>,
    complete_request: Effect<(), E, R>,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    let program = effect! {
        bind;
        program: effect! {
            bind;
            program: effect! { trace_context; },
            body: move |trace: effect::TraceContext| {
                let request = match request.try_clone() {
                    Ok(request) => request,
                    Err(error) => {
                        return effect::effect_die! { defect: effect::Defect::from(error), };
                    }
                };
                service! {
                    env: move |env: &R| {
                        let context = env.otel().current_otel_context(&trace)?;
                        let (started, clock_origin) = match std::panic::catch_unwind(
                            std::panic::AssertUnwindSafe(|| {
                                let clock = env.clock();
                                (clock.now(), clock_origin(clock))
                            }),
                        ) {
                            Ok((now, origin)) => (Some(now), Some(origin)),
                            Err(panic) => {
                                env.otel().record_failure(effect::Defect::from_panic(panic));
                                (None, None)
                            }
                        };
                        request.insert_extension(ActiveRequest {
                            context,
                            started,
                            clock_origin,
                        });
                        Ok(())
                    },
                }
            },
        },
        body: move |result: Result<(), effect::Defect>| match result {
            Ok(()) => complete_request.clone(),
            Err(defect) => effect::effect_die! { defect: defect, },
        },
    };
    otel! {
        name: name,
        kind: opentelemetry::trace::SpanKind::Server,
        parent_option: parent,
        attributes: attributes,
        effect: program,
    }
}

/// Safe final-body/request summary; no borrowed application error escapes.
#[derive(Clone)]
pub struct RequestObservation {
    /// Detached context correlates completion logs after request cleanup settles.
    pub context: OtelContext,
    /// Duration from the same selected monotonic service; a changed clock origin
    /// yields absence and a diagnostic rather than an invented conversion.
    pub elapsed: Option<Duration>,
    /// Original success/failure/defect/interruption, classified without payloads.
    pub primary: SpanOutcome,
    /// Scope cleanup has finished and reported at least one retained failure.
    pub cleanup_failed: bool,
    /// Acknowledged native body state, distinct from response construction.
    pub body: BodyOutcome,
    /// Whether the native response headers were committed.
    pub committed: bool,
}

/// Compute `RequestObservation` on `env`'s clock, routing anomalies into `OtelBackend::record_failure`.
fn build_request_observation<R: HasOtel>(
    env: &R,
    active: &ActiveRequest,
    primary: SpanOutcome,
    cleanup_failed: bool,
    body: BodyOutcome,
    committed: bool,
) -> RequestObservation {
    let elapsed = active.started.and_then(|started| {
        match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let clock = env.clock();
            (clock.now(), clock_origin(clock))
        })) {
            Ok((now, origin)) => {
                if active.clock_origin != Some(origin) {
                    env.otel().record_failure(effect::Defect::new(
                        "request telemetry clock service changed during environment selection",
                    ));
                    return None;
                }
                let elapsed = now.checked_sub(started);
                if elapsed.is_none() {
                    env.otel().record_failure(effect::Defect::new(
                        "request telemetry clock origin moved backwards",
                    ));
                }
                elapsed
            }
            Err(panic) => {
                env.otel().record_failure(effect::Defect::from_panic(panic));
                None
            }
        }
    });
    RequestObservation {
        context: active.context.clone(),
        elapsed,
        primary,
        cleanup_failed,
        body,
        committed,
    }
}

/// Extract structural completion fields without retaining borrowed errors.
const fn completion_summary<E>(
    completion: &RequestCompletion<E>,
) -> (SpanOutcome, bool, BodyOutcome, bool) {
    let primary = match completion.exit.primary() {
        PrimaryOutcomeRef::Succeeded => SpanOutcome::Succeeded,
        PrimaryOutcomeRef::Failed(_) => SpanOutcome::Failed,
        PrimaryOutcomeRef::Defected(_) => SpanOutcome::Defected,
        PrimaryOutcomeRef::WasInterrupted => SpanOutcome::Interrupted,
    };
    let cleanup_failed = matches!(completion.exit, Exit::FinalizationFailed(_));
    (
        primary,
        cleanup_failed,
        completion.body,
        completion.committed,
    )
}

/// Build a framed completion observation Effect reusing retained `RequestHooks` (zero per-request `Arc`).
fn observe_completion_with_hooks<E, R>(
    hooks: &RequestHooks<E, R>,
    request: &Request,
    completion: &RequestCompletion<E>,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    let Some(active) =
        request.with_extensions(|extensions| extensions.get::<ActiveRequest>().cloned())
    else {
        return effect_sync! { storage: &hooks.storage, body: || (), };
    };
    let (primary, cleanup_failed, body, committed) = completion_summary(completion);
    let inner_hooks = match hooks.try_clone() {
        Ok(hooks) => hooks,
        Err(error) => {
            let mapped = hooks.map_error(NativeError::Memory(error));
            return effect::effect_from_result! {
                once;
                storage: &hooks.storage,
                result: Err::<(), _>(mapped),
            };
        }
    };
    let summary = service! {
        storage: &hooks.storage,
        env: move |env: &R| {
            build_request_observation(env, &active, primary, cleanup_failed, body, committed)
        },
    };
    effect! {
        bind;
        storage: &hooks.storage,
        program: summary,
        body: move |summary| {
            let context = summary.context.clone();
            let observed = inner_hooks.observe_summary(summary);
            otel! {
                envelope;
                storage: &inner_hooks.storage,
                context: context,
                program: observed,
            }
        },
    }
}

/// Build an observation Effect for `ServerPolicy::on_exit` after joined cleanup.
///
/// Missing active telemetry context yields no observation; it never manufactures
/// a span or replaces a business failure. A clock reversal reports a diagnostic
/// and `elapsed: None`. The selected callback decides metric/log routing and may
/// map checked native errors explicitly. Concise `OTel` operations remain best effort.
pub fn observe_completion<E, R>(
    request: &Request,
    completion: &RequestCompletion<E>,
    observe: impl Fn(RequestObservation) -> Effect<(), E, R> + Send + Sync + 'static,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    let Some(active) =
        request.with_extensions(|extensions| extensions.get::<ActiveRequest>().cloned())
    else {
        return effect_sync! { body: || (), };
    };
    let (primary, cleanup_failed, body, committed) = completion_summary(completion);
    let observe = Arc::new(observe);
    effect! {
        bind;
        program: service! {
            env: move |env: &R| {
                build_request_observation(env, &active, primary, cleanup_failed, body, committed)
            },
        },
        body: move |summary| {
            otel! {
                envelope;
                context: summary.context.clone(),
                program: observe(summary),
            }
        },
    }
}

/// Framed counterpart of [`observe_completion`] drawing all recipe and poll-hook
/// storage from `storage` without per-request `Arc::new(observe)`.
pub fn observe_completion_in<E, R>(
    storage: &EffectConstruction<R, E>,
    request: &Request,
    completion: &RequestCompletion<E>,
    observe: impl Fn(RequestObservation) -> Effect<(), E, R> + Send + Sync + 'static,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    let Some(active) =
        request.with_extensions(|extensions| extensions.get::<ActiveRequest>().cloned())
    else {
        return effect_sync! { storage: storage, body: || (), };
    };
    let (primary, cleanup_failed, body, committed) = completion_summary(completion);
    let inner_storage = match storage.try_clone() {
        Ok(storage) => storage,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let summary = service! {
        storage: storage,
        env: move |env: &R| {
            build_request_observation(env, &active, primary, cleanup_failed, body, committed)
        },
    };
    effect! {
        bind;
        storage: storage,
        program: summary,
        body: move |summary| {
            let context = summary.context.clone();
            let observed = observe(summary);
            otel! {
                envelope;
                storage: &inner_storage,
                context: context,
                program: observed,
            }
        },
    }
}

/// Compare an exact borrowed clock service without retaining `R` in request
/// extensions (which could form a request/environment ownership cycle).
fn clock_origin<C: Clock + ?Sized>(clock: &C) -> usize {
    std::ptr::from_ref(clock).cast::<()>() as usize
}
