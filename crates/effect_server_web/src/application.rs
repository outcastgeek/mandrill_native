//! Inert Web application assembly over the real Server host/request owners.
//!
//! Startup acquires capabilities in a caller-owned scope before accepting traffic.
//! Native route/authentication/culture selection precedes request projection;
//! authorization/CSRF/admission/output-cache gates run inside the same selected R.
//! Completion uses `ServerPolicy::on_exit` after actual body delivery and cleanup.

use crate::{
    WebError,
    availability::Availability,
    localization::{IntoLocalization, LocalizationRuntimeMemory, PinnedCatalog},
    security::Security,
};
use crate::{
    effect_die, effect_fail, effect_from_result, effect_future, effect_map, effect_sync,
    effect_try_future, effect_try_sync,
};
use effect::effect;
use effect::memory::{Admission, MemoryError, MetadataLock};
use effect::{
    Effect, EffectConstruction, Exit, HasCancellation, HasClock, HasTaskSpawner, Scope,
    effect_scope,
};
use effect_server::{
    HasRequest, HasTokio, HttpProtocols, Pipeline, PreparedEndpointBytePools, PreparedHostResult,
    PreparedServer, Request, RequestCompletion, RequestHook, Router, Server, ServerError,
    ServerHost, ServerPolicy, StaticOverloadReply,
};
use effect_server::{pipeline, router, server};
use std::alloc::Layout;
use std::net::SocketAddr;
use std::sync::Arc;

/// Native configuration callback insertion point, evaluated after resource startup
/// and before the native listener accepts traffic. It creates no new host/runtime.
type NativeHook<C> =
    Arc<dyn Fn(Arc<C>, axum::Router) -> Result<axum::Router, ServerError> + Send + Sync>;
/// Selected complete-server installation, used by optional concrete integrations.
type ServerInstaller<C, E, R> =
    Arc<dyn Fn(Arc<C>, Server<E, R>) -> Result<Server<E, R>, E> + Send + Sync>;
/// Host-scoped feature acquisition returns actual typed request hooks.
type Feature<C, E, R> =
    Arc<dyn Fn(Arc<C>, Scope<E>) -> Effect<Vec<RequestHook<E, R>>, E, R> + Send + Sync>;
/// Selected full terminal observation; borrowed error payloads cannot escape into
/// the returned Effect. The callback captures owned metadata explicitly.
type Observer<E, R> =
    Arc<dyn Fn(&R, &Request, &RequestCompletion<E>) -> Effect<(), E, R> + Send + Sync>;
/// Selected request projection retaining startup capabilities and the sole Effect environment.
type RequestEnvironment<C, E, R> =
    Arc<dyn Fn(Arc<C>, Request) -> Effect<Arc<R>, E, R> + Send + Sync>;
/// Startup transformer preparing concrete host resources from an inert Server description.
type PreparedServerFactory<E, R> =
    Arc<dyn Fn(Server<E, R>) -> Result<PreparedServer<E, R>, ServerError> + Send + Sync>;

/// Caller-funded scope authority retained across startup continuations.
struct HostScopes<E: Send + 'static, R: Send + Sync + 'static> {
    /// Caller-funded Effect construction authority retained through startup.
    storage: effect::EffectConstruction<R, E>,
    /// Caller-selected scoped execution authority retained through host completion.
    execution: effect::PreparedScopedExecution<E>,
}
/// Retain caller construction and execution authority in one captured startup frame.
/// Any clone or capture refusal releases earlier retained handles.
fn host_scopes<E: Send + 'static, R: Send + Sync + 'static>(
    storage: &effect::EffectConstruction<R, E>,
    execution: &effect::PreparedScopedExecution<E>,
) -> Result<effect::memory::SharedFrameValue<HostScopes<E, R>>, effect::memory::MemoryError> {
    storage.capture(HostScopes {
        storage: storage.try_clone()?,
        execution: execution.try_clone()?,
    })
}

/// Reusable complete Web definition. C is immutable startup capability data; R
/// remains the sole environment/provider selection in every application Effect.
#[must_use]
pub struct Web<C: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Root/native/body/drain policy, shared without cloning E.
    policy: ServerPolicy<E, R>,
    /// Explicit Web configuration/selection error injection.
    errors: Arc<dyn Fn(WebError) -> E + Send + Sync>,
    /// Lazy startup capability acquisition in the real outer host scope.
    startup: Arc<dyn Fn(Scope<E>) -> Effect<C, E, R> + Send + Sync>,
    /// Projection after native route/auth/culture stages, preserving selected R.
    environment: RequestEnvironment<C, E, R>,
    /// Explicit native listening endpoint; no hidden port/protocol family.
    listen: SocketAddr,
    /// Selected native compiled transport protocol policy.
    protocols: HttpProtocols,
    /// Capability-derived reusable registration descriptions.
    routes: Arc<dyn Fn(Arc<C>) -> Router<E, R> + Send + Sync>,
    /// Prepared selected security, including runtime validation errors.
    security: Option<Result<Arc<Security<E, R>>, WebError>>,
    /// Ordered host-owned localization and other concrete feature acquisitions.
    features: Vec<Feature<C, E, R>>,
    /// Ordered native builder hooks before app-stage native configuration.
    builders: Vec<NativeHook<C>>,
    /// Ordered native app hooks applied before accepting traffic.
    apps: Vec<NativeHook<C>>,
    /// One root completion observer, evaluated after actual body cleanup.
    observer: Option<Observer<E, R>>,
    /// Optional prepared operational routes merged into the real router.
    availability: Option<Availability<E, R>>,
    /// Typed ordered middleware, including application-selected finite output gates.
    middleware: Pipeline<E, R>,
    /// Real optional native integration installers; no guessed bridges exist here.
    installers: Vec<ServerInstaller<C, E, R>>,
    /// Static typed configuration failures retained until scoped startup.
    configuration: Vec<WebError>,
    /// Selected immutable finite output definitions; engines stay in scoped sources.
    output_definition: Option<crate::output_cache::OutputCacheDefinition>,
}

/// Exact recipe- and work-frame demand contributed by Web's prepared startup and request hooks.
///
/// Callers sizing a prepared `EffectConstruction` / `RunFrames` pool for [`Web`] or [`PreparedWeb`]
/// combine these compiler-derived counts and layouts with
/// [`effect_server::PreparedServer::host_execution_demand`] rather than guessing frame byte budgets.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[must_use]
pub struct WebHookFrameDemand {
    /// Simultaneous startup recipe frames held during host assembly (`HostScopes` capture +
    /// host scope body + `Web::prepare` + optional root cancellation wait).
    pub startup_recipe_frames: usize,
    /// Sequential per-request recipe frames across Web security, localization, and output-cache
    /// hooks (`before_routing` + auth + localization + output cache + 2 guard stages + `after_response`).
    pub per_request_recipe_frames: usize,
    /// Minimum recipe-frame `Layout` accommodating Web's captured host scopes.
    pub recipe_frame_layout: Layout,
    /// Minimum work-frame `Layout` accommodating Web's synchronous hook steps.
    pub work_frame_layout: Layout,
}

/// Startup recipe frames: `HostScopes` capture (1) + host scope body (1) + `Web::prepare` (1)
/// + root cancellation waiter (1).
const WEB_STARTUP_RECIPE_FRAMES: usize = 4;
/// Worst-case per-request Web hook recipe frames across all optional stages:
/// routing (1) + auth bind/leaf (2) + localization (1) + output cache (1) + 2 guard stages (4)
/// + response security bind/leaf (2) = 11.
const WEB_PER_REQUEST_RECIPE_FRAMES: usize = 11;

/// Compute exact hook frame demand for `Web<_, E, R>` / `PreparedWeb<_, E, R>`.
fn web_hook_frame_demand<E: Send + 'static, R: Send + Sync + 'static>()
-> Result<WebHookFrameDemand, MemoryError> {
    let recipe_frame_layout = Layout::new::<HostScopes<E, R>>();
    let work_frame_layout = crate::layout_envelope(&[
        Effect::<(), E, R>::sync_execution_layout()?,
        Effect::<http::Response<axum::body::Body>, E, R>::sync_execution_layout()?,
    ])?;
    Ok(WebHookFrameDemand {
        startup_recipe_frames: WEB_STARTUP_RECIPE_FRAMES,
        per_request_recipe_frames: WEB_PER_REQUEST_RECIPE_FRAMES,
        recipe_frame_layout,
        work_frame_layout,
    })
}

/// A Web description that prepares the host's physical owners before traffic.
#[must_use]
pub struct PreparedWeb<C: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Complete inert Web description whose startup and request policies are preserved.
    definition: Web<C, E, R>,
    /// Selected transformer preparing the concrete Server before accepting traffic.
    prepare_server: PreparedServerFactory<E, R>,
    /// Optional shared slot-denominated request admission authority (or clone refusal).
    admission: Option<Result<Admission<'static, 1>, MemoryError>>,
    /// Optional request byte destinations admitted before endpoint work.
    byte_pools: Option<Arc<PreparedEndpointBytePools>>,
    /// Optional static response selected for early host capacity refusal.
    overload: Option<StaticOverloadReply>,
}
impl<C: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Clone
    for PreparedWeb<C, E, R>
{
    /// Share the same Web definition, host preparer and immutable admission selections.
    fn clone(&self) -> Self {
        Self {
            definition: self.definition.clone(),
            prepare_server: self.prepare_server.clone(),
            admission: self.admission.as_ref().map(|admission| {
                admission
                    .as_ref()
                    .map_err(|error| *error)
                    .and_then(Admission::try_clone)
            }),
            byte_pools: self.byte_pools.clone(),
            overload: self.overload,
        }
    }
}

/// Configure the prepared Server with optional overload, admission, and byte pools.
fn configure_prepared_server<E: Send + 'static, R>(
    server: Server<E, R>,
    prepare_server: &PreparedServerFactory<E, R>,
    overload: Option<StaticOverloadReply>,
    admission: Option<Result<Admission<'static, 1>, MemoryError>>,
    byte_pools: Option<Arc<PreparedEndpointBytePools>>,
) -> Result<PreparedServer<E, R>, WebError>
where
    R: HasTaskSpawner + HasCancellation + HasTokio + Send + Sync + 'static,
{
    let server = match overload {
        Some(reply) => server! { source: server, overload(reply) },
        None => server,
    };
    let mut prepared = prepare_server(server).map_err(web_server_error)?;
    if !prepared.has_prepared_request_storage() {
        return Err(WebError::Configuration(
            "prepared request storage required".into(),
        ));
    }
    if let Some(admission) = admission {
        let admission = admission.map_err(WebError::Memory)?;
        prepared = server! {
            prepared_configure;
            source: prepared,
            request_control_admission(admission),
        }
        .map_err(WebError::Memory)?;
    }
    if let Some(pools) = byte_pools {
        prepared = server! {
            prepared_configure;
            source: prepared,
            request_byte_pools(pools),
        }
        .map_err(WebError::Memory)?;
    }
    Ok(prepared)
}

/// Prepare and host a `PreparedWeb` inside the active outer scope, framed in `body_storage`.
#[allow(clippy::too_many_arguments)]
fn prepared_host_scope_body<C, A, E, R>(
    body_storage: &EffectConstruction<R, E>,
    scope: Scope<E>,
    host_scopes: Result<effect::memory::SharedFrameValue<HostScopes<E, R>>, MemoryError>,
    definition: Web<C, E, R>,
    prepare_server: PreparedServerFactory<E, R>,
    admission: Option<Result<Admission<'static, 1>, MemoryError>>,
    byte_pools: Option<Arc<PreparedEndpointBytePools>>,
    overload: Option<StaticOverloadReply>,
    use_host: Arc<dyn Fn(ServerHost) -> Effect<A, E, R> + Send + Sync>,
) -> Effect<PreparedHostResult<A, E, R>, E, R>
where
    C: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasRequest + HasClock + HasTaskSpawner + HasCancellation + HasTokio + Send + Sync + 'static,
{
    effect_future! {
        exit_with_context;
        storage: body_storage,
        body: move |env: Arc<R>, context| {
            let scope = scope.try_clone();
            let host_scopes = host_scopes
                .as_ref()
                .map_err(|error| *error)
                .and_then(effect::memory::SharedFrameValue::try_clone);
            let definition = definition.clone();
            let prepare_server = prepare_server.clone();
            let admission = admission.as_ref().map(|entry| {
                entry
                    .as_ref()
                    .map_err(|error| *error)
                    .and_then(Admission::try_clone)
            });
            let byte_pools = byte_pools.clone();
            let use_host = use_host.clone();
            async move {
                let errors = definition.errors.clone();
                let scope = match scope {
                    Ok(scope) => scope,
                    Err(error) => return Exit::Fail(errors(WebError::Memory(error))),
                };
                let host_scopes = match host_scopes {
                    Ok(host_scopes) => host_scopes,
                    Err(error) => return Exit::Fail(errors(WebError::Memory(error))),
                };
                let server_program = crate::web! {
                    prepare;
                    source: definition,
                    storage: &host_scopes.value().storage,
                    scope: scope,
                };
                let server = match effect! {
                    run_in_context;
                    context: context,
                    program: server_program,
                    environment: Arc::clone(&env),
                }
                .await
                .into_failure()
                {
                    Ok(server) => server,
                    Err(failure) => return failure,
                };
                let prepared = match configure_prepared_server(
                    server,
                    &prepare_server,
                    overload,
                    admission,
                    byte_pools,
                ) {
                    Ok(prepared) => prepared,
                    Err(error) => return Exit::Fail(errors(error)),
                };
                let host = match server! {
                    with_host;
                    source: prepared,
                    storage: &host_scopes.value().storage,
                    execution: &host_scopes.value().execution,
                    body: move |host| use_host(host),
                } {
                    Ok(host) => host,
                    Err(error) => return Exit::Fail(errors(WebError::Memory(error))),
                };
                effect! {
                    run_in_context;
                    context: context,
                    program: host,
                    environment: env,
                }
                .await
                .map_error(|never| match never {})
            }
        },
    }
}

impl<C: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> PreparedWeb<C, E, R> {
    /// Exact recipe- and work-frame demand contributed by Web's prepared startup and request hooks.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the hook demand cannot be represented.
    pub fn prepared_hook_demand() -> Result<WebHookFrameDemand, MemoryError> {
        web_hook_frame_demand::<E, R>()
    }

    /// Retain this prepared Web description fallibly without deferring regional admission refusals.
    ///
    /// # Errors
    /// Returns a regional ownership refusal if an attached admission control cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let admission = self
            .admission
            .as_ref()
            .map(|admission| {
                admission
                    .as_ref()
                    .map_err(|error| *error)
                    .and_then(Admission::try_clone)
            })
            .transpose()?
            .map(Ok);
        Ok(Self {
            definition: self.definition.clone(),
            prepare_server: self.prepare_server.clone(),
            admission,
            byte_pools: self.byte_pools.clone(),
            overload: self.overload,
        })
    }

    /// Apply a shared work-unit limit to actual prepared request-control records.
    pub fn with_admission(mut self, admission: Admission<'static, 1>) -> Self {
        self.admission = Some(Ok(admission));
        self
    }
    /// Select physical byte slots for shared request work across middleware and endpoints.
    pub fn with_byte_pools(mut self, pools: Arc<PreparedEndpointBytePools>) -> Self {
        self.byte_pools = Some(pools);
        self
    }

    /// Select the static response for prepared capacity refusal.
    pub const fn with_overload(mut self, reply: StaticOverloadReply) -> Self {
        self.overload = Some(reply);
        self
    }

    /// Use the configured host in the original Web startup scope.
    /// The returned guard retains the host's terminal owners and complete Exit.
    pub fn with_host<A: Send + 'static>(
        &self,
        storage: &EffectConstruction<R, E>,
        execution: &effect::PreparedScopedExecution<E>,
        use_host: impl Fn(ServerHost) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<PreparedHostResult<A, E, R>, E, R>
    where
        R: HasRequest + HasClock + HasTaskSpawner + HasCancellation + HasTokio,
    {
        let host_scopes = match host_scopes(storage, execution) {
            Ok(scopes) => scopes,
            Err(error) => {
                return effect_from_result! {
                    once;
                    storage: storage,
                    result: Err((self.definition.errors)(WebError::Memory(error))),
                };
            }
        };
        let body_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => {
                return effect_from_result! {
                    once;
                    storage: storage,
                    result: Err((self.definition.errors)(WebError::Memory(error))),
                };
            }
        };
        let definition = self.definition.clone();
        let prepare_server = self.prepare_server.clone();
        let admission = self.admission.as_ref().map(|entry| {
            entry
                .as_ref()
                .map_err(|error| *error)
                .and_then(Admission::try_clone)
        });
        let byte_pools = self.byte_pools.clone();
        let overload = self.overload;
        let use_host: Arc<dyn Fn(ServerHost) -> Effect<A, E, R> + Send + Sync> = Arc::new(use_host);
        effect_scope! {
            storage: storage,
            execution: execution,
            body: move |scope: Scope<E>| {
                let admission = admission.as_ref().map(|entry| {
                    entry
                        .as_ref()
                        .map_err(|error| *error)
                        .and_then(Admission::try_clone)
                });
                prepared_host_scope_body(
                    &body_storage,
                    scope,
                    host_scopes.try_clone(),
                    definition.clone(),
                    prepare_server.clone(),
                    admission,
                    byte_pools.clone(),
                    overload,
                    use_host.clone(),
                )
            },
        }
    }

    /// Serve until root cancellation, retaining the complete guarded outcome.
    pub fn run(
        &self,
        storage: &EffectConstruction<R, E>,
        execution: &effect::PreparedScopedExecution<E>,
    ) -> Effect<PreparedHostResult<(), E, R>, E, R>
    where
        R: HasRequest + HasClock + HasTaskSpawner + HasCancellation + HasTokio,
    {
        let wait = wait_for_cancellation(storage, self.definition.errors.clone());
        crate::web! { with_host; source: self, storage: storage, execution: execution, body: wait, }
    }
}

/// Preserve server memory failures directly and map other server errors to Web configuration.
pub(crate) fn web_server_error(error: ServerError) -> WebError {
    if let ServerError::Memory(error) = error {
        WebError::Memory(error)
    } else {
        let message = error.to_string();
        drop(error);
        WebError::Configuration(message)
    }
}
impl<C: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Clone for Web<C, E, R> {
    /// Share inert startup/route/policy descriptions, never active host/request values.
    fn clone(&self) -> Self {
        Self {
            policy: self.policy.clone(),
            errors: self.errors.clone(),
            startup: self.startup.clone(),
            environment: self.environment.clone(),
            listen: self.listen,
            protocols: self.protocols,
            routes: self.routes.clone(),
            security: self.security.clone(),
            features: self.features.clone(),
            builders: self.builders.clone(),
            apps: self.apps.clone(),
            observer: self.observer.clone(),
            availability: self.availability.clone(),
            middleware: self.middleware.clone(),
            installers: self.installers.clone(),
            configuration: self.configuration.clone(),
            output_definition: self.output_definition.clone(),
        }
    }
}
/// Typed route description/function conversion used by D20's inline/extracted forms.
pub trait IntoWebRoutes<C: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Preserve an inert capability-derived registration callback.
    fn into_routes(self) -> Arc<dyn Fn(Arc<C>) -> Router<E, R> + Send + Sync>;
}
impl<C: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> IntoWebRoutes<C, E, R>
    for Router<E, R>
{
    /// Share static registration metadata across fresh hosts, without running endpoints.
    fn into_routes(self) -> Arc<dyn Fn(Arc<C>) -> Self + Send + Sync> {
        Arc::new(move |_| self.clone())
    }
}
impl<C, E, R, F> IntoWebRoutes<C, E, R> for F
where
    C: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(Arc<C>) -> Router<E, R> + Send + Sync + 'static,
{
    /// Extracted route factories select typed startup capabilities once per host.
    fn into_routes(self) -> Arc<dyn Fn(Arc<C>) -> Router<E, R> + Send + Sync> {
        Arc::new(self)
    }
}
/// Prepared/checked nested security descriptions accepted by root assembly.
pub trait IntoWebSecurity<E: Send + 'static, R: Send + Sync + 'static> {
    /// Preserve the dynamic configuration error until scoped startup validation.
    ///
    /// # Errors
    /// Returns the selected security definition or validation failure before host startup.
    fn into_security(self) -> Result<Arc<Security<E, R>>, WebError>;
}
impl<E: Send + 'static, R: Send + Sync + 'static> IntoWebSecurity<E, R> for Security<E, R> {
    /// Revalidate nonce capability selection without invoking callbacks.
    fn into_security(self) -> Result<Arc<Self>, WebError> {
        self.validate().map(Arc::new)
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> IntoWebSecurity<E, R>
    for Result<Security<E, R>, WebError>
{
    /// Nested security macro errors remain typed root startup failures.
    fn into_security(self) -> Result<Arc<Security<E, R>>, WebError> {
        self.and_then(Security::validate).map(Arc::new)
    }
}
impl<C: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Web<C, E, R> {
    /// Exact recipe- and work-frame demand contributed by Web's prepared startup and request hooks.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the hook demand cannot be represented.
    pub fn prepared_hook_demand() -> Result<WebHookFrameDemand, MemoryError> {
        web_hook_frame_demand::<E, R>()
    }

    /// Select all required root fields without running startup/native callbacks.
    pub fn new(
        policy: ServerPolicy<E, R>,
        errors: impl Fn(WebError) -> E + Send + Sync + 'static,
        startup: impl Fn(Scope<E>) -> Effect<C, E, R> + Send + Sync + 'static,
        environment: impl Fn(Arc<C>, Request) -> Effect<Arc<R>, E, R> + Send + Sync + 'static,
        listen: SocketAddr,
        protocols: HttpProtocols,
        routes: impl IntoWebRoutes<C, E, R>,
    ) -> Self {
        Self {
            policy,
            errors: Arc::new(errors),
            startup: Arc::new(startup),
            environment: Arc::new(environment),
            listen,
            protocols,
            routes: routes.into_routes(),
            security: None,
            features: Vec::new(),
            builders: Vec::new(),
            apps: Vec::new(),
            observer: None,
            availability: None,
            middleware: pipeline! {},
            installers: Vec::new(),
            configuration: Vec::new(),
            output_definition: None,
        }
    }
    /// Select a typed startup factory for this definition's prepared Server.
    /// The factory receives the fully configured server before listener creation.
    pub fn with_memory(
        self,
        prepare_server: impl Fn(Server<E, R>) -> Result<PreparedServer<E, R>, ServerError>
        + Send
        + Sync
        + 'static,
    ) -> PreparedWeb<C, E, R> {
        PreparedWeb {
            definition: self,
            prepare_server: Arc::new(prepare_server),
            admission: None,
            byte_pools: None,
            overload: None,
        }
    }
    /// Select one checked reusable browser/security description, validated at startup.
    pub fn security(mut self, security: impl IntoWebSecurity<E, R>) -> Self {
        self.security = Some(security.into_security());
        self
    }
    /// Add a native builder-stage hook with explicit typed startup capabilities.
    pub fn configure_builder(
        mut self,
        configure: impl Fn(Arc<C>, axum::Router) -> Result<axum::Router, ServerError>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        self.builders.push(Arc::new(configure));
        self
    }
    /// Add a native app-stage hook after selected features, before traffic admission.
    /// This explicit native escape retains Server's host/body ownership boundary.
    pub fn configure_app(
        mut self,
        configure: impl Fn(Arc<C>, axum::Router) -> Result<axum::Router, ServerError>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        self.apps.push(Arc::new(configure));
        self
    }
    /// Observe final body/cleanup outcome under the actual selected request environment.
    pub fn observe(
        mut self,
        observe: impl Fn(&R, &Request, &RequestCompletion<E>) -> Effect<(), E, R>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        self.observer = Some(Arc::new(observe));
        self
    }
    /// Add application-selected finite cache/admission middleware. Its output-cache
    /// constructor must execute authorization/preconditions before consulting a hit.
    pub fn output_cache(
        mut self,
        selection: impl crate::output_cache::IntoOutputCache<E, R>,
    ) -> Self {
        match selection.into_output_cache() {
            crate::output_cache::OutputCacheSelection::Definition(Ok(definition)) => {
                self.output_definition = Some(definition);
            }
            crate::output_cache::OutputCacheSelection::Definition(Err(error)) => {
                self.configuration.push(error);
            }
            crate::output_cache::OutputCacheSelection::Pipeline(pipeline) => {
                self.middleware = self.middleware.append(pipeline);
            }
        }
        self
    }
    /// Install one capability-derived complete native Server transform at its
    /// explicit pre-listen stage; optional bridges reuse this existing composition.
    pub fn install_server(
        mut self,
        install: impl Fn(Arc<C>, Server<E, R>) -> Result<Server<E, R>, E> + Send + Sync + 'static,
    ) -> Self {
        self.installers.push(Arc::new(install));
        self
    }
    /// Acquire host-scoped catalogues and pin selected immutable language generations
    /// before request projection. The original startup C remains owned and typed.
    pub fn localization<L: Send + Sync + 'static>(
        mut self,
        definition: impl IntoLocalization<L, R>,
        memory: &LocalizationRuntimeMemory<L>,
        startup: &effect::EffectConstruction<R, E>,
    ) -> Self
    where
        R: HasClock + HasTaskSpawner,
    {
        let definition = match definition.into_localization() {
            Ok(definition) => definition,
            Err(error) => {
                self.configuration.push(WebError::Localization(error));
                return self;
            }
        };
        let memory = match memory.try_clone() {
            Ok(memory) => memory,
            Err(error) => {
                self.configuration.push(WebError::Localization(
                    crate::localization::LocalizationError::Memory(error),
                ));
                return self;
            }
        };
        let startup = match startup.try_clone() {
            Ok(storage) => storage,
            Err(error) => {
                self.configuration.push(WebError::Localization(
                    crate::localization::LocalizationError::Memory(error),
                ));
                return self;
            }
        };
        let errors = self.errors.clone();
        let localization_error = Arc::new(move |error| errors(WebError::Localization(error)));
        self.features.push(Arc::new(move |_, scope| {
            let selected_error = localization_error.clone();
            let hook_storage = startup.try_clone();
            effect_map! {
                storage: &startup,
                program: definition.scoped(scope, {
                    let map_err = localization_error.clone();
                    move |error| map_err(error)
                }, &memory, &startup),
                map: move |runtime| {
                    let hook_storage = hook_storage
                        .as_ref()
                        .map_err(|error| *error)
                        .and_then(EffectConstruction::try_clone);
                    vec![localization_request_hook(runtime, hook_storage, selected_error.clone())]
                },
            }
        }));
        self
    }
    /// Select complete operational policy; route installation reuses the six named
    /// health/ready/live aliases and any explicitly protected diagnostic routes.
    pub fn availability(
        mut self,
        availability: impl crate::availability::IntoAvailability<E, R>,
    ) -> Self {
        match availability.into_availability() {
            Ok(availability) => self.availability = Some(availability),
            Err(error) => self.configuration.push(WebError::Availability(error)),
        }
        self
    }
    /// Install configured security and feature request hooks onto the base Server.
    async fn apply_prepared_features(
        &self,
        prep_storage: &EffectConstruction<R, E>,
        mut server: Server<E, R>,
        capabilities: &Arc<C>,
        scope: &Scope<E>,
        env: &Arc<R>,
        context: effect::NativeContext,
    ) -> Exit<Server<E, R>, E>
    where
        R: HasRequest + HasClock + HasTaskSpawner,
    {
        // First transport/security metadata, then native auth/culture hooks;
        // selected environment precedes scoped authorization/CSRF/cache.
        if let Some(security) = &self.security {
            let security = match security {
                Ok(security) => security.clone(),
                Err(error) => return Exit::Fail((self.errors)(error.clone())),
            };
            server = match install_security(prep_storage, server, &security, &self.errors) {
                Ok(server) => server,
                Err(error) => return Exit::Fail((self.errors)(error)),
            };
        }
        for feature in &self.features {
            let feature_scope = match scope.try_clone() {
                Ok(scope) => scope,
                Err(error) => return Exit::Fail((self.errors)(WebError::Memory(error))),
            };
            let hooks = match effect! {
                run_in_context;
                context: context,
                program: feature(capabilities.clone(), feature_scope),
                environment: Arc::clone(env),
            }
            .await
            .into_failure()
            {
                Ok(hooks) => hooks,
                Err(exit) => return exit,
            };
            for hook in hooks {
                server = server! {
                    source: server,
                    before_environment(move |request| hook(request)),
                };
            }
        }
        match self.finish_server(prep_storage, server, capabilities) {
            Ok(server) => Exit::Success(server),
            Err(error) => Exit::Fail(error),
        }
    }

    /// Prepare one real Server in the supplied outer host scope framed in `storage`.
    /// Startup acquisition and dynamic policy failures remain typed; no listener starts during prepare.
    pub fn prepare(
        &self,
        storage: &EffectConstruction<R, E>,
        scope: Scope<E>,
    ) -> Effect<Server<E, R>, E, R>
    where
        R: HasRequest + HasClock + HasTaskSpawner,
    {
        let definition = self.clone();
        let startup = self.startup.clone();
        let prep_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => {
                return effect_from_result! {
                    once;
                    storage: storage,
                    result: Err((definition.errors)(WebError::Memory(error))),
                };
            }
        };
        effect_future! {
            exit_with_context;
            storage: storage,
            body: move |env: Arc<R>, context| {
                let definition = definition.clone();
                let startup = startup.clone();
                let scope = scope.try_clone();
                let prep_storage = prep_storage.try_clone();
                async move {
                    let scope = match scope {
                        Ok(scope) => scope,
                        Err(error) => return Exit::Fail((definition.errors)(WebError::Memory(error))),
                    };
                    let prep_storage = match prep_storage {
                        Ok(storage) => storage,
                        Err(error) => return Exit::Fail((definition.errors)(WebError::Memory(error))),
                    };
                    let startup_scope = match scope.try_clone() {
                        Ok(scope) => scope,
                        Err(error) => return Exit::Fail((definition.errors)(WebError::Memory(error))),
                    };
                    let capabilities = match effect! {
                        run_in_context;
                        context: context,
                        program: startup(startup_scope),
                        environment: Arc::clone(&env),
                    }
                    .await
                    .into_failure()
                    {
                        Ok(capabilities) => Arc::new(capabilities),
                        Err(failure) => return failure,
                    };
                    if let Some(error) = definition.configuration.first() {
                        return Exit::Fail((definition.errors)(error.clone()));
                    }
                    let server = match definition.base_server(&capabilities) {
                        Ok(server) => server,
                        Err(error) => return Exit::Fail(error),
                    };
                    definition
                        .apply_prepared_features(
                            &prep_storage,
                            server,
                            &capabilities,
                            &scope,
                            &env,
                            context,
                        )
                        .await
                }
            },
        }
    }
    /// Assemble capability-derived routes, operational routes and root observation
    /// before applying the remaining application integrations.
    fn base_server(&self, capabilities: &Arc<C>) -> Result<Server<E, R>, E>
    where
        R: HasRequest + HasClock + HasTaskSpawner,
    {
        let mut policy = self.policy.clone();
        if let Some(observe) = &self.observer {
            let observe = observe.clone();
            policy = server! {
                policy;
                source: policy,
                on_exit(move |env, request, completion| observe(env, request, completion)),
            };
        }
        let mut routes = (self.routes)(capabilities.clone());
        if let Some(availability) = &self.availability {
            let operational = match availability.routes() {
                Ok(routes) => routes,
                Err(error) => {
                    return Err((self.errors)(WebError::Configuration(error.to_string())));
                }
            };
            routes = match router! {
                source: routes,
                include(operational),
            } {
                Ok(routes) => routes,
                Err(error) => {
                    return Err((self.errors)(WebError::Configuration(error.to_string())));
                }
            };
        }
        let resolve = self.environment.clone();
        let request_capabilities = capabilities.clone();
        let server = match server! {
            policy: policy,
            environment: server! {
                request_binding;
                body: move |request| resolve(request_capabilities.clone(), request),
            },
            listen: self.listen,
            protocols: self.protocols,
            routes: routes,
        } {
            Ok(server) => server,
            Err(error) => return Err((self.errors)(WebError::Configuration(error.to_string()))),
        };
        Ok(server)
    }

    /// Install root output-cache selection, feature integrations and configured
    /// native hooks on the assembled server before hosting begins.
    fn finish_server(
        &self,
        storage: &EffectConstruction<R, E>,
        mut server: Server<E, R>,
        capabilities: &Arc<C>,
    ) -> Result<Server<E, R>, E>
    where
        R: HasRequest + HasClock + HasTaskSpawner,
    {
        if let Some(output) = &self.output_definition {
            let definition = output.clone();
            let output_storage = storage
                .try_clone()
                .map_err(|error| (self.errors)(WebError::Memory(error)))?;
            server = server! {
                source: server,
                before_environment(move |request| {
                    let definition = definition.clone();
                    effect_sync! {
                        storage: &output_storage,
                        body: move || {
                            request.insert_extension(crate::output_cache::RootOutputCache {
                                definition: definition.clone(),
                            });
                        },
                    }
                }),
            };
        }
        server = server! {
            source: server,
            middleware(self.middleware.clone()),
        };
        for configure in &self.builders {
            let configure = configure.clone();
            let cap = capabilities.clone();
            server = server! {
                source: server,
                configure_builder(move |router| configure(cap.clone(), router)),
            };
        }
        for configure in &self.apps {
            let configure = configure.clone();
            let cap = capabilities.clone();
            server = server! {
                source: server,
                configure_app(move |router| configure(cap.clone(), router)),
            };
        }
        for install in &self.installers {
            server = install(capabilities.clone(), server)?;
        }
        Ok(server)
    }

    /// Acquire/start/use/drain through the existing Server host; the outer scope
    /// retains startup caches/catalogue workers until native requests finish cleanup.
    pub fn with_host<A: Send + 'static>(
        &self,
        storage: &EffectConstruction<R, E>,
        execution: &effect::PreparedScopedExecution<E>,
        use_host: impl Fn(ServerHost) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<A, E, R>
    where
        R: HasRequest + HasClock + HasTaskSpawner + HasCancellation + HasTokio,
    {
        let host_scopes = match host_scopes(storage, execution) {
            Ok(scopes) => scopes,
            Err(error) => {
                return effect_from_result! {
                    once;
                    storage: storage,
                    result: Err((self.errors)(WebError::Memory(error))),
                };
            }
        };
        let body_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => {
                return effect_from_result! {
                    once;
                    storage: storage,
                    result: Err((self.errors)(WebError::Memory(error))),
                };
            }
        };
        let definition = self.clone();
        let use_host: Arc<dyn Fn(ServerHost) -> Effect<A, E, R> + Send + Sync> = Arc::new(use_host);
        effect_scope! {
            storage: storage,
            execution: execution,
            body: move |scope: Scope<E>| {
                web_host_scope_body(
                    &body_storage,
                    scope,
                    host_scopes.try_clone(),
                    definition.clone(),
                    use_host.clone(),
                )
            },
        }
    }
    /// Serve until the selected root cancellation capability requests shutdown,
    /// then drain and join request/startup cleanup under the same interpreter.
    pub fn run(
        &self,
        storage: &EffectConstruction<R, E>,
        execution: &effect::PreparedScopedExecution<E>,
    ) -> Effect<(), E, R>
    where
        R: HasRequest + HasClock + HasTaskSpawner + HasCancellation + HasTokio,
    {
        let wait = wait_for_cancellation(storage, self.errors.clone());
        crate::web! { with_host; source: self, storage: storage, execution: execution, body: wait, }
    }
}

/// Build the per-request localization pinning hook framed in `hook_storage`.
fn localization_request_hook<L, E, R>(
    runtime: crate::localization::CatalogRuntime<L, R>,
    hook_storage: Result<EffectConstruction<R, E>, MemoryError>,
    errors: Arc<dyn Fn(crate::localization::LocalizationError) -> E + Send + Sync>,
) -> RequestHook<E, R>
where
    L: Send + Sync + 'static,
    E: Send + 'static,
    R: HasClock + HasTaskSpawner + Send + Sync + 'static,
{
    Arc::new(move |request| {
        let hook_storage = match &hook_storage {
            Ok(storage) => storage,
            Err(error) => {
                return effect_from_result! {
                    once;
                    result: Err(errors(crate::localization::LocalizationError::Memory(*error))),
                };
            }
        };
        let response_request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => {
                return effect_from_result! {
                    once;
                    storage: hook_storage,
                    result: Err(errors(crate::localization::LocalizationError::Memory(error))),
                };
            }
        };
        let select = runtime.for_request(request);
        let errors = errors.clone();
        effect_future! {
            exit_with_context;
            storage: hook_storage,
            body: move |env: Arc<R>, context| {
                let select = select.try_clone_recipe();
                let response_request = response_request.try_clone();
                let errors = errors.clone();
                async move {
                    let select = match select {
                        Ok(select) => select,
                        Err(error) => {
                            return Exit::Fail(errors(
                                crate::localization::LocalizationError::Memory(error),
                            ));
                        }
                    };
                    let response_request = match response_request {
                        Ok(request) => request,
                        Err(error) => {
                            return Exit::Fail(errors(
                                crate::localization::LocalizationError::Memory(error),
                            ));
                        }
                    };
                    let catalog = match effect! {
                        run_in_context;
                        context: context,
                        program: select,
                        environment: env,
                    }
                    .await
                    .map_error(&*errors)
                    .into_failure()
                    {
                        Ok(catalog) => catalog,
                        Err(failure) => return failure,
                    };
                    let result = response_request.with_extensions(|extensions| {
                        if let Some(headers) = extensions.get::<effect_server::ResponseHeaders>() {
                            catalog.response_headers(
                                &mut headers
                                    .0
                                    .lock()
                                    .unwrap_or_else(std::sync::PoisonError::into_inner),
                            )?;
                        }
                        Ok::<(), crate::localization::LocalizationError>(())
                    });
                    if let Err(error) = result {
                        return Exit::Fail(errors(error));
                    }
                    response_request.insert_extension::<PinnedCatalog<L>>(catalog);
                    Exit::Success(())
                }
            },
        }
    })
}

/// Prepare and host an ordinary `Web` inside the active outer scope, framed in `body_storage`.
fn web_host_scope_body<C, A, E, R>(
    body_storage: &EffectConstruction<R, E>,
    scope: Scope<E>,
    host_scopes: Result<effect::memory::SharedFrameValue<HostScopes<E, R>>, MemoryError>,
    definition: Web<C, E, R>,
    use_host: Arc<dyn Fn(ServerHost) -> Effect<A, E, R> + Send + Sync>,
) -> Effect<A, E, R>
where
    C: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasRequest + HasClock + HasTaskSpawner + HasCancellation + HasTokio + Send + Sync + 'static,
{
    effect_future! {
        exit_with_context;
        storage: body_storage,
        body: move |env: Arc<R>, context| {
            let scope = scope.try_clone();
            let host_scopes = host_scopes
                .as_ref()
                .map_err(|error| *error)
                .and_then(effect::memory::SharedFrameValue::try_clone);
            let definition = definition.clone();
            let use_host = use_host.clone();
            async move {
                let errors = definition.errors.clone();
                let scope = match scope {
                    Ok(scope) => scope,
                    Err(error) => return Exit::Fail(errors(WebError::Memory(error))),
                };
                let host_scopes = match host_scopes {
                    Ok(host_scopes) => host_scopes,
                    Err(error) => return Exit::Fail(errors(WebError::Memory(error))),
                };
                let server_program = crate::web! {
                    prepare;
                    source: definition,
                    storage: &host_scopes.value().storage,
                    scope: scope,
                };
                let server = match effect! {
                    run_in_context;
                    context: context,
                    program: server_program,
                    environment: Arc::clone(&env),
                }
                .await
                .into_failure()
                {
                    Ok(server) => server,
                    Err(failure) => return failure,
                };
                let host = server! {
                    with_host;
                    source: server,
                    storage: &host_scopes.value().storage,
                    execution: &host_scopes.value().execution,
                    body: move |host| use_host(host),
                };
                effect! {
                    run_in_context;
                    context: context,
                    program: host,
                    environment: env,
                }
                .await
            }
        },
    }
}

/// Describe waiting for the selected environment's cancellation signal framed in `storage`.
fn wait_for_cancellation<E: Send + 'static, R: HasCancellation + Send + Sync + 'static>(
    storage: &EffectConstruction<R, E>,
    errors: Arc<dyn Fn(WebError) -> E + Send + Sync>,
) -> impl Fn(ServerHost) -> Effect<(), E, R> + Send + Sync + 'static {
    let wait_storage = storage.try_clone();
    let wait = effect_try_future! {
        with_env;
        storage: storage,
        body: |environment: Arc<R>, _| async move { environment.cancellation().cancelled().await },
        on_error: move |error| errors(WebError::Memory(error)),
    };
    move |_: ServerHost| match (&wait_storage, wait.try_clone_recipe()) {
        (_, Ok(effect)) => effect,
        (Ok(wait_storage), Err(error)) => Effect::construction_refused(wait_storage, error),
        (Err(error), Err(_)) => effect_die! { defect: effect::Defect::from(*error), },
    }
}
/// Install typed security onto actual Server hooks framed in `storage`. Response metadata is staged
/// before downstream guards so typed short circuits retain the same outer fields.
fn install_security<E: Send + 'static, R: HasRequest + Send + Sync + 'static>(
    storage: &EffectConstruction<R, E>,
    mut server: Server<E, R>,
    security: &Arc<Security<E, R>>,
    errors: &Arc<dyn Fn(WebError) -> E + Send + Sync>,
) -> Result<Server<E, R>, WebError> {
    let static_csp = security
        .csp
        .as_ref()
        .filter(|csp| !csp.needs_nonce())
        .map(|csp| csp.header(None))
        .transpose()?;
    let static_hsts = security
        .hsts
        .map(crate::security::HstsPolicy::header)
        .transpose()?;
    let static_headers = Arc::new((static_csp, static_hsts));
    if security.static_files.is_some()
        || security.compression.is_some()
        || security.cors.is_some()
        || security.body_limit.is_some()
    {
        let native_security = security.clone();
        server = server! {
            source: server,
            configure_builder(move |mut router| {
                if let Some(assets) = &native_security.static_files {
                    router = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                        router.nest_service(&assets.prefix, assets.native())
                    }))
                    .map_err(|_| ServerError::Configuration("native static asset registration conflict".into()))?;
                }
                if let Some(compression) = &native_security.compression {
                    router = router.layer(compression.clone());
                }
                if let Some(cors) = &native_security.cors {
                    router = router.layer(cors.native());
                }
                if let Some(limit) = native_security.body_limit {
                    router = router.layer(tower_http::limit::RequestBodyLimitLayer::new(limit.bytes()));
                }
                Ok(router)
            }),
        };
    }
    server = install_routing_security(storage, server, security, errors)?;
    server = install_response_security(storage, server, security, errors, static_headers)?;
    install_security_guards(storage, server, security, errors)
}

/// Resolve trusted forwarding against the native transport peer and update the
/// routing head and request extension.
fn apply_forwarding(
    forwarding: &crate::security::TrustedForwarding,
    routing: &mut effect_server::RoutingRequest,
    request: &Request,
) -> Result<(), WebError> {
    let peer = request.with_extensions(|extensions| extensions.get::<SocketAddr>().copied());
    let Some(peer) = peer else {
        return Err(WebError::Metadata("native transport peer".into()));
    };
    let transport = forwarding.resolve(peer, request.headers())?;
    forwarded_head(routing, &transport)?;
    request.insert_extension(transport);
    Ok(())
}

/// Pre-rendered static CSP and HSTS header values computed once at install time.
type StaticSecurityHeaders = (Option<http::HeaderValue>, Option<http::HeaderValue>);
/// Terminal outcome returned early when pre-routing method override exits.
type RoutingExit<E> = Exit<Result<effect_server::RoutingRequest, effect::memory::MemoryError>, E>;

/// Resolve method override against the updated routing head and report native
/// capacity refusals separately from metadata errors.
async fn apply_method_override<E: Send + 'static>(
    override_policy: &crate::security::MethodOverride,
    routing: &mut effect_server::RoutingRequest,
    request: Request,
    updated: Option<effect_server::RoutingSnapshotReservation>,
    errors: &Arc<dyn Fn(WebError) -> E + Send + Sync>,
) -> Option<RoutingExit<E>> {
    let request = match updated {
        Some(updated) => match updated.publish(routing) {
            Ok(request) => request,
            Err(error) => return Some(Exit::Success(Err(error))),
        },
        None => request,
    };
    match override_policy.resolve(&request).await {
        Ok(Some(method)) => {
            routing.parts_mut().method = method;
            None
        }
        Ok(None) => None,
        Err(error) => {
            let reported = if let ServerError::SharedInput(shared) = &error {
                shared.as_ref()
            } else {
                &error
            };
            if let ServerError::Memory(reason) = reported {
                return Some(Exit::Success(Err(*reason)));
            }
            Some(Exit::Fail(errors(WebError::Metadata(
                "method override input".into(),
            ))))
        }
    }
}

/// Install checked forwarding and method override before routing framed in `storage`.
/// Native head and encoded body ownership move once through the original request context.
fn install_routing_security<E: Send + 'static, R: HasRequest + Send + Sync + 'static>(
    storage: &EffectConstruction<R, E>,
    server: Server<E, R>,
    security: &Arc<Security<E, R>>,
    errors: &Arc<dyn Fn(WebError) -> E + Send + Sync>,
) -> Result<Server<E, R>, WebError> {
    if security.forwarded_from.is_none()
        && security.nonce.is_none()
        && security.method_override.is_none()
    {
        return Ok(server);
    }
    let route_storage = storage.try_clone().map_err(WebError::Memory)?;
    if security.nonce.is_none() && security.method_override.is_none() {
        let Some(forwarding) = security.forwarded_from.clone() else {
            return Ok(server);
        };
        let routing_errors = errors.clone();
        return Ok(
            server.before_routing_checked(false, move |mut routing, request, _, _| {
                let forwarding = forwarding.clone();
                let errors = routing_errors.clone();
                effect_try_sync! {
                    once;
                    storage: &route_storage,
                    body: move || {
                        apply_forwarding(&forwarding, &mut routing, &request)?;
                        Ok(Ok(routing))
                    },
                    on_error: move |error| errors(error),
                }
            }),
        );
    }
    let routing_security = security.clone();
    let routing_errors = errors.clone();
    let needs_updated_head =
        security.method_override.is_some() && security.forwarded_from.is_some();
    Ok(server.before_routing_checked(needs_updated_head, move |routing, request, updated, _| {
        // Mutable head and encoded body move once into the native stage. The Server
        // supplies the original interpreter, socket peer, cancellation and reactor.
        let inputs = MetadataLock::new(Some((routing, request, updated)));
        let security = routing_security.clone();
        let errors = routing_errors.clone();
        effect_future! {
            exit_with_context;
            storage: &route_storage,
            body: move |env, context| {
                let inputs = inputs.with(Option::take);
                let security = security.clone();
                let errors = errors.clone();
                async move {
                    let Some((mut routing, request, updated)) = inputs else {
                        return Exit::Die(effect::Defect::new("web routing stage already consumed"));
                    };
                    if let Some(forwarding) = &security.forwarded_from
                        && let Err(error) = apply_forwarding(forwarding, &mut routing, &request)
                    {
                        return Exit::Fail(errors(error));
                    }
                    if let Some(nonce) = &security.nonce {
                        let nonce = match effect! {
                            run_in_context;
                            context: context,
                            program: nonce(),
                            environment: env,
                        }
                        .await
                        {
                            Exit::Success(nonce) => nonce,
                            Exit::Fail(error) => return Exit::Fail(error),
                            Exit::Die(defect) => return Exit::Die(defect),
                            Exit::Interrupted => return Exit::Interrupted,
                            Exit::FinalizationFailed(failure) => {
                                return Exit::FinalizationFailed(failure);
                            }
                        };
                        request.insert_extension(nonce);
                    }
                    if let Some(override_policy) = &security.method_override
                        && let Some(exit) = apply_method_override(
                            override_policy,
                            &mut routing,
                            request,
                            updated,
                            &errors,
                        )
                        .await
                    {
                        return exit;
                    }
                    Exit::Success(Ok(routing))
                }
            },
        }
    }))
}

/// Apply configured outer security headers to one response, reading forwarded
/// transport metadata only when HSTS requires a secure-transport check.
fn apply_response_security<E: Send + 'static, R: HasRequest + Send + Sync + 'static>(
    security: &Security<E, R>,
    request: &Request,
    response: &mut http::Response<axum::body::Body>,
    nonce: Option<&crate::csp::ResponseNonce>,
    static_headers: &StaticSecurityHeaders,
) -> Result<(), WebError> {
    let secure = static_headers.1.is_some()
        && (request.uri().scheme_str() == Some("https")
            || request.with_extensions(|extensions| {
                extensions
                    .get::<crate::security::ForwardedTransport>()
                    .is_some_and(|transport| {
                        transport.scheme.as_ref() == Some(&http::uri::Scheme::HTTPS)
                    })
            }));
    security.wrap_headers_with(
        response.headers_mut(),
        secure,
        |csp| {
            if let Some(header) = &static_headers.0 {
                return Ok(header.clone());
            }
            request
                .take_prepared_response_header_buffer()
                .map_err(web_server_error)?
                .map_or_else(
                    || csp.header(nonce),
                    |buffer| csp.header_prepared(nonce, buffer),
                )
        },
        || Ok(static_headers.1.clone()),
    )
}

/// Wrap a response synchronously framed in `storage` without lock or async bind overhead
/// when no fresh nonce needs to be generated.
fn wrap_response_sync<E: Send + 'static, R: HasRequest + Send + Sync + 'static>(
    storage: &EffectConstruction<R, E>,
    security: Arc<Security<E, R>>,
    request: Request,
    mut response: http::Response<axum::body::Body>,
    nonce: Option<crate::csp::ResponseNonce>,
    static_headers: Arc<StaticSecurityHeaders>,
    errors: Arc<dyn Fn(WebError) -> E + Send + Sync>,
) -> Effect<http::Response<axum::body::Body>, E, R> {
    effect_try_sync! {
        once;
        storage: storage,
        body: move || {
            apply_response_security(
                &security,
                &request,
                &mut response,
                nonce.as_ref(),
                &static_headers,
            )?;
            Ok(response)
        },
        on_error: move |error| errors(error),
    }
}

/// Apply outer security fields to every response framed in `storage`, selecting a request nonce
/// when required and preserving prepared header ownership.
fn install_response_security<E: Send + 'static, R: HasRequest + Send + Sync + 'static>(
    storage: &EffectConstruction<R, E>,
    server: Server<E, R>,
    security: &Arc<Security<E, R>>,
    errors: &Arc<dyn Fn(WebError) -> E + Send + Sync>,
    static_headers: Arc<StaticSecurityHeaders>,
) -> Result<Server<E, R>, WebError> {
    if security.headers.is_empty()
        && security.browser_defaults.is_none()
        && security.csp.is_none()
        && security.hsts.is_none()
    {
        return Ok(server);
    }
    let resp_storage = storage.try_clone().map_err(WebError::Memory)?;
    let needs_nonce = security
        .csp
        .as_ref()
        .is_some_and(crate::csp::Csp::needs_nonce);
    let response_security = security.clone();
    let response_errors = errors.clone();
    Ok(server! {
        source: server,
        after_response(move |request, response| {
            let security = response_security.clone();
            let errors = response_errors.clone();
            let static_headers = static_headers.clone();
            if !needs_nonce {
                return wrap_response_sync(
                    &resp_storage,
                    security,
                    request,
                    response,
                    None,
                    static_headers,
                    errors,
                );
            }
            if let Some(nonce) = request.with_extensions(|extensions| {
                extensions.get::<crate::csp::ResponseNonce>().cloned()
            }) {
                return wrap_response_sync(
                    &resp_storage,
                    security,
                    request,
                    response,
                    Some(nonce),
                    static_headers,
                    errors,
                );
            }
            let Some(generate) = security.nonce.as_ref() else {
                return wrap_response_sync(
                    &resp_storage,
                    security,
                    request,
                    response,
                    None,
                    static_headers,
                    errors,
                );
            };
            let inner_storage = match resp_storage.try_clone() {
                Ok(storage) => storage,
                Err(error) => return Effect::construction_refused(&resp_storage, error),
            };
            let response = MetadataLock::new(Some(response));
            effect! {
                bind;
                storage: &resp_storage,
                program: generate(),
                body: move |nonce| {
                    request.insert_extension(nonce.clone());
                    let Some(mut response) = response.with(Option::take) else {
                        return effect_die! {
                            storage: &inner_storage,
                            defect: effect::Defect::new("web response wrapper already consumed"),
                        };
                    };
                    let headers = apply_response_security(
                        &security,
                        &request,
                        &mut response,
                        Some(&nonce),
                        &static_headers,
                    );
                    effect_from_result! {
                        once;
                        storage: &inner_storage,
                        result: headers.map(|()| response).map_err(|error| errors(error)),
                    }
                },
            }
        }),
    })
}

/// Install selected authentication, authorization and antiforgery stages framed in `storage`
/// at their existing request boundaries; native short circuits retain native policy.
fn install_security_guards<E: Send + 'static, R: HasRequest + Send + Sync + 'static>(
    storage: &EffectConstruction<R, E>,
    mut server: Server<E, R>,
    security: &Arc<Security<E, R>>,
    errors: &Arc<dyn Fn(WebError) -> E + Send + Sync>,
) -> Result<Server<E, R>, WebError> {
    if let Some(authenticate) = &security.authentication {
        let authenticate = authenticate.clone();
        let errors = errors.clone();
        let auth_storage = storage.try_clone().map_err(WebError::Memory)?;
        server = server! {
            source: server,
            before_environment(move |request| {
                let errors = errors.clone();
                match request.with_extensions(|extensions| {
                    extensions.get::<effect_server::RouteKind>().copied()
                }) {
                    Some(effect_server::RouteKind::Native) => effect_sync! {
                        storage: &auth_storage,
                        body { () },
                    },
                    Some(effect_server::RouteKind::Endpoint) => {
                        let inner_storage = match auth_storage.try_clone() {
                            Ok(storage) => storage,
                            Err(error) => {
                                return Effect::construction_refused(&auth_storage, error);
                            }
                        };
                        effect! {
                            bind;
                            storage: &auth_storage,
                            program: authenticate(request),
                            body: move |accepted| {
                                if accepted {
                                    effect_sync! { storage: &inner_storage, body { () }, }
                                } else {
                                    let errors = errors.clone();
                                    effect_fail! {
                                        storage: &inner_storage,
                                        error: errors(WebError::Rejected("authentication")),
                                    }
                                }
                            },
                        }
                    }
                    None => effect_fail! {
                        storage: &auth_storage,
                        error: errors(WebError::Metadata("native route classification".into())),
                    },
                }
            }),
        };
    }
    if security.authorization.is_none() && security.antiforgery.is_none() {
        return Ok(server);
    }
    let mut guards = pipeline! {};
    for (name, guard) in [
        ("authorization", security.authorization.clone()),
        ("antiforgery", security.antiforgery.clone()),
    ] {
        if let Some(guard) = guard {
            let errors = errors.clone();
            let guard_storage = storage.try_clone().map_err(WebError::Memory)?;
            guards = pipeline! {
                source: guards,
                stage(move |request, next| {
                    let inner_storage = match guard_storage.try_clone() {
                        Ok(storage) => storage,
                        Err(error) => {
                            return Effect::construction_refused(&guard_storage, error);
                        }
                    };
                    let errors = errors.clone();
                    effect! {
                        bind;
                        storage: &guard_storage,
                        program: guard(request),
                        body: move |allowed| {
                            if allowed {
                                next()
                            } else {
                                let errors = errors.clone();
                                effect_fail! {
                                    storage: &inner_storage,
                                    error: errors(WebError::Rejected(name)),
                                }
                            }
                        },
                    }
                }),
            };
        }
    }
    Ok(server! {
        source: server,
        middleware(guards),
    })
}

/// Apply only verified forwarding to the actual native routing head. Header/URI
/// authorities agree before route restrictions and request projection can inspect them.
fn forwarded_head(
    routing: &mut effect_server::RoutingRequest,
    transport: &crate::security::ForwardedTransport,
) -> Result<(), WebError> {
    if transport.scheme.is_none() && transport.authority.is_none() {
        return Ok(());
    }
    let mut parts = routing.parts().uri.clone().into_parts();
    if let Some(authority) = &transport.authority {
        parts.authority = Some(authority.clone());
        let value = http::HeaderValue::from_str(authority.as_str())
            .map_err(|_| WebError::Metadata("forwarded authority".into()))?;
        routing
            .parts_mut()
            .headers
            .insert(http::header::HOST, value);
    }
    if let Some(scheme) = &transport.scheme {
        parts.scheme = Some(scheme.clone());
    }
    if parts.scheme.is_some() && parts.authority.is_none() {
        let hosts = routing.parts().headers.get_all(http::header::HOST);
        let mut values = hosts.iter();
        let (Some(value), None) = (values.next(), values.next()) else {
            return Err(WebError::Metadata("forwarded native Host".into()));
        };
        parts.authority = Some(
            value
                .to_str()
                .map_err(|_| WebError::Metadata("forwarded native Host".into()))?
                .parse()
                .map_err(|_| WebError::Metadata("forwarded native Host".into()))?,
        );
    }
    if parts.authority.is_some() && parts.scheme.is_none() {
        parts.scheme = Some(http::uri::Scheme::HTTP);
    }
    routing.parts_mut().uri =
        http::Uri::from_parts(parts).map_err(|_| WebError::Metadata("forwarded URI".into()))?;
    Ok(())
}

#[cfg(feature = "otel")]
impl<C: Send + Sync + 'static, E: Send + 'static, R: effect_otel::HasOtel + Send + Sync + 'static>
    Web<C, E, R>
{
    /// Compose the actual optional `OTel` Server bridge at the pre-listen stage.
    /// Existing provider ownership and final-body observation remain with `OTel`/Server.
    pub fn otel(self, observability: crate::observability::Observability<E, R>) -> Self {
        self.install_server(move |_, server| observability.install(server))
    }

    /// Compose prepared regional `OTel` Server hooks at the pre-listen stage, rejecting
    /// ordinary heap-backed [`crate::observability::Observability::new`] hooks.
    pub fn otel_prepared(self, observability: crate::observability::Observability<E, R>) -> Self {
        self.install_server(move |_, server| observability.install_prepared(server))
    }
}
