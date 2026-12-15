//! Operator-authorized finite views and live bounded SSE using the existing sampler.
//!
//! Labels, HTML page/fragment renderers and capacity/rejection responses belong to
//! the application. Native body completion owns session reservations and subscription
//! cleanup; the long-lived stream is never collected into a finite value.

use crate::{
    admission::SessionAdmission,
    diagnostics::{DiagnosticsError, RuntimeSampler, RuntimeSnapshot},
};
use crate::{effect_future, effect_sync, effect_using};
use effect::memory::{
    Buffer, BufferLease, BufferView, Bytes, MemoryError, PreparedMemory, RegionId, SlotPool,
};
use effect::{
    Effect, EffectConstruction, Exit, PreparedAdmissionError, PreparedProviderAdmission, effect,
};
use effect_server::{HasRequest, HtmlContent, Reply, Request, Router, ServerError, SsePolicy};
use effect_server::{endpoint, registered, reply, router, stream};
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::time::Duration;

/// Fixed reference live-fragment protocol target. This is a renderer/transport
/// identity from the existing dashboard contract, not an application quota/default.
pub const FRAGMENT_TARGET: &str = "runtime-snapshot";
/// Prepared operator access; the caller supplies the native policy as a typed
/// Effect. This handle carries no credentials and is not granted by a header value.
#[must_use]
pub struct OperatorAccess<E: Send + 'static, R: Send + Sync + 'static> {
    /// Selected authorization action, retained privately and checked on each route.
    authorize: Arc<dyn Fn(Request) -> Effect<(), E, R> + Send + Sync>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for OperatorAccess<E, R> {
    /// Share selected authority callback without acquiring new credentials.
    fn clone(&self) -> Self {
        Self {
            authorize: self.authorize.clone(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> OperatorAccess<E, R> {
    /// Adapt an explicit native/application operator policy; no default allow rule.
    pub fn native(authorize: impl Fn(Request) -> Effect<(), E, R> + Send + Sync + 'static) -> Self {
        Self {
            authorize: Arc::new(authorize),
        }
    }
}
/// Finite safe diagnostic view model; typed sampler errors are excluded.
#[derive(Clone)]
#[must_use]
pub struct DashboardPage {
    /// Last acknowledged native measurement/timestamp retained on source failure.
    pub snapshot: RuntimeSnapshot,
    /// Refresh degraded because the last selected source returned an expected failure.
    pub degraded: bool,
    /// Application-selected diagnostic route identity.
    pub path: Arc<str>,
    /// Explicit elapsed refresh period, also used by the native sampler.
    pub interval: Duration,
}
/// Application-selected finite page/fragment/compatibility renderers and capacity
/// copy. Web never supplies fixed English labels, localization fallbacks or a product.
#[must_use]
pub struct DashboardPresentation<E: Send + 'static, R: Send + Sync + 'static> {
    /// Initial finite operator page.
    pub page: Arc<dyn Fn(DashboardPage) -> Effect<HtmlContent, E, R> + Send + Sync>,
    /// Finite live fragment retaining `FRAGMENT_TARGET` in application markup.
    pub fragment: Arc<dyn Fn(DashboardPage) -> Effect<HtmlContent, E, R> + Send + Sync>,
    /// Finite compatibility view selected by application policy.
    pub compatibility: Arc<dyn Fn(DashboardPage) -> Effect<HtmlContent, E, R> + Send + Sync>,
    /// Finite application Effect rendering a capacity rejection before commitment.
    /// Web supplies HTTP 503 Service Unavailable and `Cache-Control: no-store`.
    pub capacity: Arc<dyn Fn(effect::AdmissionError) -> Effect<HtmlContent, E, R> + Send + Sync>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for DashboardPresentation<E, R> {
    /// Share renderer descriptions only, never model/response payloads.
    fn clone(&self) -> Self {
        Self {
            page: self.page.clone(),
            fragment: self.fragment.clone(),
            compatibility: self.compatibility.clone(),
            capacity: self.capacity.clone(),
        }
    }
}
/// Explicit paths and native frame/finite-body bounds; there are no hidden listener
/// paths, operator concurrency quotas or SSE replay budgets.
#[derive(Clone)]
#[must_use]
pub struct DashboardPolicy {
    /// Initial operator view path.
    pub page: Arc<str>,
    /// Live SSE path with authorization on each connection/reconnection.
    pub live: Arc<str>,
    /// Compatibility finite view path.
    pub compatibility: Arc<str>,
    /// Maximum encoded finite HTML page/fragment bytes.
    pub html_bytes: NonZeroUsize,
    /// Native bounded SSE frame/cursor policy.
    pub sse: SsePolicy,
    /// Positive maximum concurrent live operator sessions.
    pub sessions: NonZeroUsize,
}

/// Dedicated finite HTML, SSE output and live session owners for protected operational routes.
pub struct PreparedDashboardOutput {
    /// Prepared finite HTML destinations for dashboard page responses.
    pages: SlotPool<'static, Buffer<'static>>,
    /// Exact prepared per-page buffer byte capacity.
    page_bytes: Bytes,
    /// Prepared finite byte destinations for live dashboard fragments.
    frames: SlotPool<'static, Buffer<'static>>,
    /// Exact prepared per-frame buffer byte capacity.
    frame_bytes: Bytes,
    /// Prepared live-dashboard session admission authority.
    sessions: PreparedProviderAdmission,
    /// Selected maximum simultaneous dashboard sessions.
    capacity: NonZeroUsize,
}
impl PreparedDashboardOutput {
    /// Region bytes for both buffers and live session admission, excluding allocator overhead.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if prepared page, frame, or session backing cannot be represented.
    pub fn storage_bytes(
        pages: usize,
        html_bytes: Bytes,
        frames: usize,
        frame_bytes: Bytes,
    ) -> Result<Bytes, MemoryError> {
        SlotPool::<Buffer<'static>>::storage_bytes(pages)?
            .checked_add(html_bytes.checked_mul(pages)?)?
            .checked_add(SlotPool::<Buffer<'static>>::storage_bytes(frames)?)?
            .checked_add(frame_bytes.checked_mul(frames)?)?
            .checked_add(PreparedProviderAdmission::storage_bytes(0)?)
    }

    /// Exact fresh-partition demand (including allocator headers and alignment) for [`Self::prepare`].
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the combined partition demand cannot be represented.
    pub fn partition_demand(
        pages: usize,
        html_bytes: Bytes,
        frames: usize,
        frame_bytes: Bytes,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        crate::buffer_pool_partition_demand(pages, html_bytes)?
            .checked_add(crate::buffer_pool_partition_demand(frames, frame_bytes)?)?
            .checked_add(crate::prepared_provider_admission_partition_demand(0)?)
    }

    /// Provision finite views, live frames and the selected session limit.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, or regional allocation refusal while provisioning dashboard output.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        pages: usize,
        html_bytes: Bytes,
        frames: usize,
        frame_bytes: Bytes,
        sessions: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(pages, html_bytes, frames, frame_bytes)?;
        Ok(Self {
            pages: memory.buffers(region, pages, html_bytes)?,
            page_bytes: html_bytes,
            frames: memory.buffers(region, frames, frame_bytes)?,
            frame_bytes,
            sessions: PreparedProviderAdmission::prepare(memory, region, sessions, 0)?,
            capacity: sessions,
        })
    }

    /// Exact prepared per-page HTML buffer capacity.
    #[must_use]
    pub const fn page_capacity(&self) -> Bytes {
        self.page_bytes
    }

    /// Exact prepared per-frame SSE buffer capacity.
    #[must_use]
    pub const fn frame_capacity(&self) -> Bytes {
        self.frame_bytes
    }

    /// Selected maximum simultaneous live dashboard sessions.
    #[must_use]
    pub const fn session_capacity(&self) -> NonZeroUsize {
        self.capacity
    }

    /// Retain this prepared dashboard output handle without allocating.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if any underlying regional pool cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            pages: self.pages.try_clone()?,
            page_bytes: self.page_bytes,
            frames: self.frames.try_clone()?,
            frame_bytes: self.frame_bytes,
            sessions: self.sessions.try_clone()?,
            capacity: self.capacity,
        })
    }
}

enum DashboardSessions {
    Ordinary(SessionAdmission),
    Prepared(PreparedDashboardOutput),
}
impl DashboardSessions {
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(owner) => owner.try_clone().map(Self::Ordinary),
            Self::Prepared(owner) => owner.try_clone().map(Self::Prepared),
        }
    }
}
/// Prepared protected route set, distinct from public availability aliases.
#[must_use]
pub struct ProtectedDashboard<E: Send + 'static, R: Send + Sync + 'static> {
    /// Real existing Server registration descriptions.
    routes: Router<E, R>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for ProtectedDashboard<E, R> {
    /// Reuse inert registrations without duplicating request/body owners.
    fn clone(&self) -> Self {
        Self {
            routes: self.routes.clone(),
        }
    }
}
impl<E: Send + 'static, R: HasRequest + Send + Sync + 'static> ProtectedDashboard<E, R> {
    /// Build protected initial/live/compatibility routes. The sampler remains host
    /// owned; every live session acquires a permit in the actual native body scope.
    ///
    /// # Errors
    /// Returns native Server registration, configuration, or memory failure while constructing the dashboard routes.
    pub fn new<S: Send + 'static>(
        storage: &EffectConstruction<R, E>,
        policy: DashboardPolicy,
        access: OperatorAccess<E, R>,
        presentation: DashboardPresentation<E, R>,
        sampler: RuntimeSampler<S>,
        inject: impl Fn(DiagnosticsError<S>) -> E + Send + Sync + 'static,
        native_error: impl Fn(ServerError) -> E + Send + Sync + 'static,
    ) -> Result<Self, ServerError> {
        Self::build(
            storage,
            policy,
            access,
            presentation,
            sampler,
            inject,
            native_error,
            None,
        )
    }

    /// Build the protected routes with independent finite view and frame backing.
    ///
    /// # Errors
    /// Returns a session-capacity or buffer-capacity mismatch, or native Server registration, configuration, or memory failure.
    #[allow(clippy::too_many_arguments)]
    pub fn new_prepared<S: Send + 'static>(
        storage: &EffectConstruction<R, E>,
        policy: DashboardPolicy,
        access: OperatorAccess<E, R>,
        presentation: DashboardPresentation<E, R>,
        sampler: RuntimeSampler<S>,
        inject: impl Fn(DiagnosticsError<S>) -> E + Send + Sync + 'static,
        native_error: impl Fn(ServerError) -> E + Send + Sync + 'static,
        output: PreparedDashboardOutput,
    ) -> Result<Self, ServerError> {
        Self::build(
            storage,
            policy,
            access,
            presentation,
            sampler,
            inject,
            native_error,
            Some(output),
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn build<S: Send + 'static>(
        storage: &EffectConstruction<R, E>,
        policy: DashboardPolicy,
        access: OperatorAccess<E, R>,
        presentation: DashboardPresentation<E, R>,
        sampler: RuntimeSampler<S>,
        inject: impl Fn(DiagnosticsError<S>) -> E + Send + Sync + 'static,
        native_error: impl Fn(ServerError) -> E + Send + Sync + 'static,
        output: Option<PreparedDashboardOutput>,
    ) -> Result<Self, ServerError> {
        let admission = match &output {
            Some(prepared) if prepared.capacity != policy.sessions => {
                return Err(ServerError::Invalid("dashboard session capacity".into()));
            }
            Some(prepared) if policy.html_bytes.get() > prepared.page_bytes.get() => {
                return Err(ServerError::Memory(MemoryError::ValueTooLarge {
                    requested: Bytes::new(policy.html_bytes.get()),
                    capacity: prepared.page_bytes,
                }));
            }
            Some(prepared) if policy.sse.frame_bytes.get() > prepared.frame_bytes.get() => {
                return Err(ServerError::Memory(MemoryError::ValueTooLarge {
                    requested: Bytes::new(policy.sse.frame_bytes.get()),
                    capacity: prepared.frame_bytes,
                }));
            }
            Some(prepared) => {
                DashboardSessions::Prepared(prepared.try_clone().map_err(ServerError::Memory)?)
            }
            None => DashboardSessions::Ordinary(SessionAdmission::new(policy.sessions)),
        };
        let inject = Arc::new(inject);
        let native_error: Arc<dyn Fn(ServerError) -> E + Send + Sync> = Arc::new(native_error);
        let mut routes = router! {}?;
        routes = dashboard_page_routes(
            storage,
            routes,
            &PageRouteSetup {
                policy: &policy,
                access: &access,
                presentation: &presentation,
                sampler: &sampler,
                inject: &inject,
                native_error: &native_error,
                output: &output,
            },
        )?;
        let live_storage = storage.try_clone().map_err(ServerError::Memory)?;
        let live_sampler = sampler.try_clone().map_err(ServerError::Memory)?;
        let live = dashboard_live_endpoint(LiveDashboardSetup {
            storage: live_storage,
            live_policy: policy.clone(),
            live_sampler,
            live_presentation: presentation,
            live_inject: inject,
            live_errors: native_error,
            admission,
            live_access: access,
            live_output: output,
        });
        routes = router! {
            source: routes,
            get(policy.live.as_ref(), registered! {
                endpoint(live),
            }),
        }?;
        drop(policy);
        drop(sampler);
        Ok(Self { routes })
    }
    /// Consume protected registrations into the existing server/router assembly.
    #[must_use]
    pub fn routes(self) -> Router<E, R> {
        self.routes
    }
}

/// Borrow the request from `R` inside a framed service step without unframed `server! { request; }`.
fn extract_request<R: HasRequest>(env: &R) -> Result<Request, MemoryError> {
    env.request().try_clone()
}

struct LiveDashboardSetup<E: Send + 'static, R: Send + Sync + 'static, S: Send + 'static, I> {
    /// Regional recipe storage framing live dashboard steps and SSE stream frames.
    storage: EffectConstruction<R, E>,
    /// Checked path, timing and session bounds for the live endpoint.
    live_policy: DashboardPolicy,
    /// Runtime sampler retained by the live dashboard stream.
    live_sampler: RuntimeSampler<S>,
    /// Selected application renderers for safe diagnostic projections.
    live_presentation: DashboardPresentation<E, R>,
    /// Selected diagnostic error injection callback.
    live_inject: Arc<I>,
    /// Selected native Server error mapper for the live endpoint.
    live_errors: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    /// Live session admission using its selected ordinary or prepared owner.
    admission: DashboardSessions,
    /// Operator authorization checked before live diagnostic access.
    live_access: OperatorAccess<E, R>,
    /// Optional physical output and session capacity for live dashboards.
    live_output: Option<PreparedDashboardOutput>,
}

/// Format one bounded 503 capacity reply for a rejected live dashboard session.
#[expect(
    clippy::result_large_err,
    reason = "preserves the typed Exit control-flow value without heap boxing"
)]
fn dashboard_capacity_reply<E: Send + 'static, R: Send + Sync + 'static>(
    html: HtmlContent,
    html_bytes: NonZeroUsize,
    errors: &Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    reserved: Option<BufferLease<'static>>,
) -> Result<Reply<E, R>, Exit<Reply<E, R>, E>> {
    let reply = finite_html(html, html_bytes, errors, reserved).map_err(Exit::Fail)?;
    let status = effect_server::BodyStatus::new(http::StatusCode::SERVICE_UNAVAILABLE)
        .map_err(|error| Exit::Fail(errors(error)))?;
    Ok(reply! { status(status); source(reply); })
}

/// Build the SSE response headers and live fragment body for an admitted dashboard session.
fn dashboard_live_reply<E: Send + 'static, R: Send + Sync + 'static>(
    program: effect_server::BodyProgram<E, R>,
) -> Reply<E, R> {
    reply! {
        header(
            http::header::CACHE_CONTROL,
            http::HeaderValue::from_static("no-store"),
        );
        header(
            http::header::VARY,
            http::HeaderValue::from_static("Authorization, Cookie"),
        );
        sse(program);
    }
}

fn dashboard_live_endpoint<E, R, S, I>(
    setup: LiveDashboardSetup<E, R, S, I>,
) -> effect_server::Endpoint<E, R>
where
    E: Send + 'static,
    R: HasRequest + Send + Sync + 'static,
    S: Send + 'static,
    I: Fn(DiagnosticsError<S>) -> E + Send + Sync + 'static,
{
    let LiveDashboardSetup {
        storage,
        live_policy,
        live_sampler,
        live_presentation,
        live_inject,
        live_errors,
        admission,
        live_access,
        live_output,
    } = setup;
    let request_recipe = effect::service! {
        storage: &storage,
        env: extract_request::<R>,
    };
    endpoint! {
        body: move |context| {
            let storage = storage.try_clone();
            let request_recipe = request_recipe.try_clone_recipe();
            let policy = live_policy.clone();
            let sampler = live_sampler.try_clone();
            let presentation = live_presentation.clone();
            let inject = live_inject.clone();
            let errors = live_errors.clone();
            let admission = admission.try_clone();
            let access = live_access.clone();
            let output = live_output.as_ref().map(PreparedDashboardOutput::try_clone).transpose();
            async move {
                let storage = storage.map_err(|error| Exit::Fail(errors(ServerError::Memory(error))))?;
                let request_recipe =
                    request_recipe.map_err(|error| Exit::Fail(errors(ServerError::Memory(error))))?;
                let sampler = sampler.map_err(|error| Exit::Fail(inject(DiagnosticsError::Memory(error))))?;
                let admission = admission.map_err(|error| Exit::Fail(inject(DiagnosticsError::Memory(error))))?;
                let output = output.map_err(|error| Exit::Fail(errors(ServerError::Memory(error))))?;
                let request = effect! { bind_in_context; context: context, program: request_recipe, }
                    .await?
                    .map_err(|error| Exit::Die(effect::Defect::from(error)))?;
                let authorized = request
                    .try_clone()
                    .map_err(|error| Exit::Die(effect::Defect::from(error)))?;
                effect! { bind_in_context; context: context, program: (access.authorize)(authorized), }.await?;
                let _cursor = effect_server::sse_cursor(&request, policy.sse)
                    .map_err(|error| Exit::Fail(errors(error)))?;
                let admitted = match admission {
                    DashboardSessions::Ordinary(admission) => {
                        let reservation = effect! { bind_in_context; context: context, program: admission.reservation(&storage), }.await?;
                        reservation.with(|result| result.as_ref().map(|_| ()).map_err(|error| *error)).map_err(Exit::Die)?
                    }
                    DashboardSessions::Prepared(prepared) => {
                        let reservation = effect! {
                            bind_in_context;
                            context: context,
                            program: effect_using! { binding; acquire: effect_sync! { storage: &storage, body: move || prepared.sessions.admit(), }, },
                        }.await?;
                        reservation.with(|result| match result {
                            Ok(_) => Ok(Ok(())),
                            Err(PreparedAdmissionError::Admission(denial)) => Ok(Err(*denial)),
                            Err(PreparedAdmissionError::Memory(error)) => Err(*error),
                        }).map_err(Exit::Die)?
                            .map_err(|error| Exit::Fail(errors(ServerError::Memory(error))))?
                    }
                };
                if let Err(denial) = admitted {
                    let reserved = output.as_ref().map(|prepared| prepared.pages.checkout()).transpose()
                        .map_err(|error| Exit::Fail(errors(ServerError::Memory(error))))?;
                    let html = effect! { bind_in_context; context: context, program: (presentation.capacity)(denial), }.await?;
                    return dashboard_capacity_reply(html, policy.html_bytes, &errors, reserved);
                }
                let source = sampler.changes_with(&storage, {
                    let inject = inject.clone();
                    move |error| inject(error)
                });
                let program = dashboard_fragment_stream(
                    storage,
                    source,
                    presentation.fragment.clone(),
                    errors,
                    policy,
                    sampler.interval,
                    output,
                );
                Ok(dashboard_live_reply(program))
            }
        },
    }
}

type DashboardStatusStream<S, E, R> =
    effect::Stream<effect::PubSubValue<crate::diagnostics::RuntimeStatus<S>>, E, R>;
type DashboardFragmentRender<E, R> =
    Arc<dyn Fn(DashboardPage) -> Effect<HtmlContent, E, R> + Send + Sync>;

fn dashboard_fragment_stream<S: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    storage: EffectConstruction<R, E>,
    source: DashboardStatusStream<S, E, R>,
    fragment: DashboardFragmentRender<E, R>,
    native_error: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    view_policy: DashboardPolicy,
    interval: Duration,
    output: Option<PreparedDashboardOutput>,
) -> effect_server::BodyProgram<E, R> {
    stream! {
        source: source,
        write: move |status, writer| {
            let errors = native_error.clone();
            let policy = view_policy.clone();
            let fragment = fragment.clone();
            let output = output.as_ref().map(PreparedDashboardOutput::try_clone).transpose();
            effect_future! {
                exit_with_context;
                storage: &storage,
                body: move |env: Arc<R>, context| {
                    let errors = errors.clone();
                    let policy = policy.clone();
                    let fragment = fragment.clone();
                    let output = output
                        .as_ref()
                        .map_err(|error| *error)
                        .and_then(|value| value.as_ref().map(PreparedDashboardOutput::try_clone).transpose());
                    let writer = writer.clone();
                    let status = status.try_clone();
                    async move {
                        let status = match status {
                            Ok(status) => status,
                            Err(error) => return Exit::Fail(errors(ServerError::Memory(error))),
                        };
                        let output = match output {
                            Ok(output) => output,
                            Err(error) => return Exit::Fail(errors(ServerError::Memory(error))),
                        };
                        let reserved = match output.as_ref().map(|slots| slots.frames.checkout()).transpose() {
                            Ok(reserved) => reserved,
                            Err(error) => return Exit::Fail(errors(ServerError::Memory(error))),
                        };
                        let html = match effect::effect! {
                            run_in_context;
                            context: context,
                            program: fragment(DashboardPage {
                                snapshot: status.sample,
                                degraded: status.failure.is_some(),
                                path: policy.page.clone(),
                                interval,
                            }),
                            environment: env.clone(),
                        }.await.into_failure() {
                            Ok(html) => html,
                            Err(failure) => return failure,
                        };
                        let reply: Reply<E, R> = reply! { html(html) };
                        let finite = match reply.into_finite(policy.html_bytes) {
                            Ok(finite) => finite,
                            Err(error) => return Exit::Fail(errors(error)),
                        };
                        if let Some(buffer) = reserved {
                            let view = match prepared_fragment(buffer, &finite.bytes, policy.sse) {
                                Ok(view) => view,
                                Err(error) => return Exit::Fail(errors(error)),
                            };
                            drop(finite);
                            effect::effect! {
                                run_in_context;
                                context: context,
                                program: effect_server::stream! { write_lease; writer: writer, view: view, },
                                environment: env,
                            }.await
                        } else {
                            let frame = match ordinary_fragment(&finite.bytes, policy.sse) {
                                Ok(frame) => frame,
                                Err(error) => return Exit::Fail(errors(error)),
                            };
                            drop(finite);
                            effect::effect! {
                                run_in_context;
                                context: context,
                                program: effect_server::stream! { write; writer: writer, bytes: frame, },
                                environment: env,
                            }.await
                        }
                    }
                },
            }
        },
    }
}

/// Emit Datastar SSE patch-elements frame fragments directly from UTF-8 HTML bytes.
fn visit_fragment_frame(
    mut remaining: &[u8],
    mut push: impl FnMut(&[u8]) -> Result<(), ServerError>,
) -> Result<(), ServerError> {
    push(b"event: datastar-patch-elements\n")?;
    if remaining.is_empty() {
        return push(b"data: \n\n");
    }
    while !remaining.is_empty() {
        let (html_line, rest) = remaining.iter().position(|&byte| byte == b'\n').map_or(
            (remaining, [].as_slice()),
            |pos| {
                let line = remaining.get(..pos).unwrap_or_default();
                let line = line.strip_suffix(b"\r").unwrap_or(line);
                let next = remaining.get(pos + 1..).unwrap_or_default();
                (line, next)
            },
        );
        remaining = rest;
        for (index, part) in html_line.split(|&byte| byte == b'\r').enumerate() {
            push(if index == 0 {
                b"data: elements "
            } else {
                b"data: "
            })?;
            push(part)?;
            push(b"\n")?;
        }
    }
    push(b"\n")
}

/// Encode one SSE patch-elements frame into a single exact-sized owned byte buffer.
fn ordinary_fragment(html: &[u8], policy: SsePolicy) -> Result<bytes::Bytes, ServerError> {
    let mut len = 0_usize;
    visit_fragment_frame(html, |bytes| {
        len = len
            .checked_add(bytes.len())
            .ok_or(ServerError::Memory(MemoryError::ArithmeticOverflow))?;
        if len > policy.frame_bytes.get() {
            return Err(ServerError::Limit("SSE frame".into()));
        }
        Ok(())
    })?;
    let mut frame = Vec::new();
    frame
        .try_reserve_exact(len)
        .map_err(|_| ServerError::Memory(MemoryError::CollectionReservationFailed))?;
    visit_fragment_frame(html, |bytes| {
        frame.extend_from_slice(bytes);
        Ok(())
    })?;
    Ok(bytes::Bytes::from(frame))
}

struct PageRouteSetup<'a, E: Send + 'static, R: Send + Sync + 'static, S: Send + 'static, I> {
    /// Borrowed checked dashboard route and refresh policy.
    policy: &'a DashboardPolicy,
    /// Borrowed operator authorization for protected page routes.
    access: &'a OperatorAccess<E, R>,
    /// Borrowed selected dashboard renderers.
    presentation: &'a DashboardPresentation<E, R>,
    /// Borrowed runtime sampler feeding page snapshots.
    sampler: &'a RuntimeSampler<S>,
    /// Borrowed diagnostic failure injection callback.
    inject: &'a Arc<I>,
    /// Borrowed native Server error mapper.
    native_error: &'a Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    /// Optional prepared output backing retained by dashboard routes.
    output: &'a Option<PreparedDashboardOutput>,
}

/// Inputs retained for rendering one protected finite dashboard page route.
struct PageRouteState<E: Send + 'static, R: Send + Sync + 'static, S: Send + 'static, I> {
    /// Operator authorization checked before reading sampler status.
    access: OperatorAccess<E, R>,
    /// Runtime sampler feeding page snapshots.
    sampler: RuntimeSampler<S>,
    /// Regional construction capability for `RuntimeSampler::status`.
    status_storage: EffectConstruction<R, DiagnosticsError<S>>,
    /// Diagnostic failure mapper.
    inject: Arc<I>,
    /// Selected page or compatibility renderer.
    render: DashboardFragmentRender<E, R>,
    /// Route path exposed to the page renderer.
    path: Arc<str>,
    /// Maximum encoded HTML byte bound.
    bound: NonZeroUsize,
    /// Native Server error mapper.
    page_error: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    /// Optional prepared output backing retained by this page route.
    page_output: Option<PreparedDashboardOutput>,
}

/// Execute one authorized finite dashboard page request using retained sampler and output state.
async fn run_dashboard_page<E, R, S, I>(
    env: Arc<R>,
    context: effect::NativeContext,
    state: PageRouteState<E, R, S, I>,
) -> Exit<Reply<E, R>, E>
where
    E: Send + 'static,
    R: HasRequest + Send + Sync + 'static,
    S: Send + 'static,
    I: Fn(DiagnosticsError<S>) -> E + Send + Sync + 'static,
{
    let PageRouteState {
        access,
        sampler,
        status_storage,
        inject,
        render,
        path,
        bound,
        page_error,
        page_output,
    } = state;
    let reserved = match page_output
        .as_ref()
        .map(|prepared| prepared.pages.checkout())
        .transpose()
    {
        Ok(reserved) => reserved,
        Err(error) => return Exit::Fail(page_error(ServerError::Memory(error))),
    };
    let request = match env.request().try_clone() {
        Ok(request) => request,
        Err(error) => return Exit::Die(effect::Defect::from(error)),
    };
    if let Err(failure) = effect! {
        run_in_context;
        context: context,
        program: (access.authorize)(request),
        environment: Arc::clone(&env),
    }
    .await
    .into_failure()
    {
        return failure;
    }
    let status = match effect! {
        run_in_context;
        context: context,
        program: sampler.status(&status_storage),
        environment: Arc::clone(&env),
    }
    .await
    .map_error(|error| inject(error))
    .into_failure()
    {
        Ok(status) => status,
        Err(failure) => return failure,
    };
    let html = match effect! {
        run_in_context;
        context: context,
        program: render(DashboardPage {
            snapshot: status.sample,
            degraded: status.failure.is_some(),
            path,
            interval: sampler.interval,
        }),
        environment: env,
    }
    .await
    .into_failure()
    {
        Ok(html) => html,
        Err(failure) => return failure,
    };
    match finite_html(html, bound, &page_error, reserved) {
        Ok(reply) => Exit::Success(reply),
        Err(error) => Exit::Fail(error),
    }
}

/// Build one framed protected finite dashboard page Effect.
fn dashboard_page_effect<E, R, S, I>(
    storage: &EffectConstruction<R, E>,
    state: PageRouteState<E, R, S, I>,
) -> Effect<Reply<E, R>, E, R>
where
    E: Send + 'static,
    R: HasRequest + Send + Sync + 'static,
    S: Send + 'static,
    I: Fn(DiagnosticsError<S>) -> E + Send + Sync + 'static,
{
    effect_future! {
        exit_with_context;
        storage: storage,
        body: move |env: Arc<R>, context| {
            let access = state.access.clone();
            let sampler = state.sampler.try_clone();
            let status_storage = state.status_storage.try_clone();
            let inject = state.inject.clone();
            let render = state.render.clone();
            let path = state.path.clone();
            let bound = state.bound;
            let page_error = state.page_error.clone();
            let page_output = state
                .page_output
                .as_ref()
                .map(PreparedDashboardOutput::try_clone)
                .transpose();
            async move {
                let sampler = match sampler {
                    Ok(sampler) => sampler,
                    Err(error) => return Exit::Fail(inject(DiagnosticsError::Memory(error))),
                };
                let status_storage = match status_storage {
                    Ok(storage) => storage,
                    Err(error) => return Exit::Fail(inject(DiagnosticsError::Memory(error))),
                };
                let page_output = match page_output {
                    Ok(output) => output,
                    Err(error) => return Exit::Fail(page_error(ServerError::Memory(error))),
                };
                run_dashboard_page(
                    env,
                    context,
                    PageRouteState {
                        access,
                        sampler,
                        status_storage,
                        inject,
                        render,
                        path,
                        bound,
                        page_error,
                        page_output,
                    },
                )
                .await
            }
        },
    }
}

fn dashboard_page_routes<E, R, S, I>(
    storage: &EffectConstruction<R, E>,
    mut routes: Router<E, R>,
    setup: &PageRouteSetup<'_, E, R, S, I>,
) -> Result<Router<E, R>, ServerError>
where
    E: Send + 'static,
    R: HasRequest + Send + Sync + 'static,
    S: Send + 'static,
    I: Fn(DiagnosticsError<S>) -> E + Send + Sync + 'static,
{
    let PageRouteSetup {
        policy,
        access,
        presentation,
        sampler,
        inject,
        native_error,
        output,
    } = *setup;
    let status_storage = storage
        .with_capacity(DiagnosticsError::Memory)
        .map_err(ServerError::Memory)?;
    for (path, render) in [
        (policy.page.clone(), presentation.page.clone()),
        (
            policy.compatibility.clone(),
            presentation.compatibility.clone(),
        ),
    ] {
        let reply = dashboard_page_effect(
            storage,
            PageRouteState {
                access: access.clone(),
                sampler: sampler.try_clone().map_err(ServerError::Memory)?,
                status_storage: status_storage.try_clone().map_err(ServerError::Memory)?,
                inject: inject.clone(),
                render,
                path: path.clone(),
                bound: policy.html_bytes,
                page_error: native_error.clone(),
                page_output: output
                    .as_ref()
                    .map(PreparedDashboardOutput::try_clone)
                    .transpose()
                    .map_err(ServerError::Memory)?,
            },
        );
        routes = router! {
            source: routes,
            get(path.as_ref(), registered! {
                endpoint(endpoint! { effect(reply) }),
            }),
        }?;
    }
    Ok(routes)
}

/// Bound every finite application view before it can enter native delivery.
fn finite_html<E: Send + 'static, R: Send + Sync + 'static>(
    html: HtmlContent,
    bound: NonZeroUsize,
    errors: &Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    reserved: Option<BufferLease<'static>>,
) -> Result<Reply<E, R>, E> {
    let reply: Reply<E, R> = reply! { html(html) };
    let finite = reply.into_finite(bound).map_err(|error| errors(error))?;
    let reply = if let Some(mut output) = reserved {
        output.clear();
        output
            .extend_from_slice(&finite.bytes)
            .map_err(|error| errors(ServerError::Memory(error)))?;
        reply! { lease(BufferView::new(output.share()), http::HeaderValue::from_static("text/html; charset=utf-8")) }
    } else {
        reply! { finite(finite) }
    };
    Ok(reply! {
        header(
            http::header::CACHE_CONTROL,
            http::HeaderValue::from_static("no-store"),
        );
        header(
            http::header::VARY,
            http::HeaderValue::from_static("Authorization, Cookie"),
        );
        source(reply);
    })
}

fn prepared_fragment(
    mut buffer: BufferLease<'static>,
    html: &[u8],
    policy: SsePolicy,
) -> Result<BufferView<'static>, ServerError> {
    buffer.clear();
    visit_fragment_frame(html, |bytes| {
        let end = buffer
            .len()
            .checked_add(bytes.len())
            .ok_or(ServerError::Memory(MemoryError::ArithmeticOverflow))?;
        if end > policy.frame_bytes.get() {
            return Err(ServerError::Limit("SSE frame".into()));
        }
        buffer.extend_from_slice(bytes).map_err(ServerError::Memory)
    })?;
    Ok(BufferView::new(buffer.share()))
}
