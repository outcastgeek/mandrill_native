//! D19 semantic groups with selected typed inputs, native workflows and Effect renderers.
//!
//! Group factories build inert Server registration descriptions. Request decoding,
//! native Identity operations and renderer Effects execute only under Server's
//! existing request scope and body lifetime. Custom routes retain the same rules.
//! Native HTTP groups with compatible contracts may use `IdentityDefinition::native_http`
//! to retain their public protocol handlers and private codecs under scoped diagnostics;
//! selected callbacks provide their actual native state and native router/service.
//! Paths, decoding policies, permitted modes and public response fields stay explicit.

use crate::capabilities::{NativeBackend, StoreSelection};
use crate::definition::{IdentityComponents, IdentityDefinition, PreparedIdentityInvocation};
use crate::{IdentityError, identity};
use effect::memory::{BufferLease, BufferView};
use effect::{Effect, Exit, effect, effect_future, effect_try_future, effect_try_sync};
use effect_server::{BodyLimit, HasRequest, HttpMethodSet, Reply, Request, Router, ServerError};
use effect_server::{endpoint, registered, reply, route, router};
use std::sync::Arc;

/// Selected Identity workflow consuming one typed input under the request owner.
type Workflow<D, I, O, E, R> = dyn Fn(Arc<D>, I) -> Effect<O, E, R> + Send + Sync;
/// Safe response renderer consuming the workflow's owned result.
type RequestGuard<D, E, R> = dyn Fn(Arc<D>, Request) -> Effect<(), E, R> + Send + Sync;
/// Safe response renderer consuming the workflow's owned result.
type Renderer<O, E, R> = dyn Fn(O) -> Effect<Reply<E, R>, E, R> + Send + Sync;
/// Native protocol workflow retaining its original response body.
type NativeHttpWorkflow<D, E, R> =
    dyn Fn(Arc<D>, Request) -> Effect<http::Response<axum::body::Body>, E, R> + Send + Sync;
/// One-shot inert registration factory sharing the installed definition.
type RouteFactory<D, E, R> =
    dyn FnOnce(Arc<D>) -> Result<Router<E, R>, EndpointError> + Send + 'static;

/// Compose an endpoint policy before its resource guard without invoking a denied guard.
#[doc(hidden)]
pub fn authorized_guard<D: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    authorize: impl Fn(Request) -> Effect<(), E, R> + Send + Sync + 'static,
    guard: impl Fn(Arc<D>, Request) -> Effect<(), E, R> + Send + Sync + 'static,
) -> impl Fn(Arc<D>, Request) -> Effect<(), E, R> + Send + Sync + 'static {
    let guard = Arc::new(guard);
    move |identity, request| {
        let guard = guard.clone();
        let authorization_request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        let authorized = authorize(authorization_request);
        effect! {
            let guard = guard.clone();
            let identity = identity.clone();
            let request = request.try_clone();
            let authorized = authorized.clone();
            let request = effect! { from_exit_once; exit: match request {
                Ok(request) => Exit::Success(request),
                Err(error) => Exit::Die(effect::Defect::from(error)),
            }, }?;
            authorized.clone()?;
            guard(identity, request)?
        }
    }
}

/// Typed Identity endpoint configuration failure before serving begins.
#[derive(Debug)]
pub enum EndpointError {
    /// Native Server route/prefix/registration configuration was invalid.
    Server(#[doc = "Original checked Server registration failure."] ServerError),
    /// A selected native Identity group rejected its component/mode configuration.
    Native(#[doc = "Selected native group rejection status."] http::StatusCode),
    /// The same semantic group was selected more than once.
    DuplicateGroup(#[doc = "Semantic group selected more than once."] EndpointGroup),
}
impl From<ServerError> for EndpointError {
    /// Preserve the actual typed route configuration failure.
    fn from(error: ServerError) -> Self {
        Self::Server(error)
    }
}
impl std::fmt::Display for EndpointError {
    /// Render safe configuration categories without request or credential bytes.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Server(_) => "invalid identity endpoint configuration",
            Self::Native(_) => "native identity group configuration rejected",
            Self::DuplicateGroup(_) => "duplicate identity endpoint group",
        })
    }
}
impl std::error::Error for EndpointError {
    /// Retain native Server diagnostics for explicit configuration inspection.
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Server(error) => Some(error),
            Self::Native(_) | Self::DuplicateGroup(_) => None,
        }
    }
}
/// Required semantic groups remain explicit; selecting one does not select others.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EndpointGroup {
    /// Account registration and selected confirmation policy/views.
    Registration,
    /// Verified password/pending/completed sign-in.
    Login,
    /// Native password reset/recovery proof handling.
    Recovery,
    /// Native MFA/authenticator management and recovery hashes.
    Authenticator,
    /// Current trusted RP/origin/verification and native one-use ceremonies.
    Passkeys,
    /// Selected external verifier/admission and factor completion.
    External,
    /// Authorized self/admin account/role/preferences views and mutations.
    Management,
    /// Acknowledged selected session/cookie/browser invalidation.
    Logout,
    /// Native exact-value refresh rotation before credentials are returned.
    Refresh,
    /// Native server-backed same-origin browser context/CSRF issuance.
    Antiforgery,
}
/// Typed inert group factory receiving the exact installed Identity definition.
pub trait IdentityGroup<D, E: Send + 'static, R: Send + Sync + 'static> {
    /// Build registrations without evaluating input, workflow or renderer Effects.
    ///
    /// # Errors
    ///
    /// Returns the selected group registration or route-validation error.
    fn build(self, identity: Arc<D>) -> Result<Router<E, R>, EndpointError>;
}
impl<D, E: Send + 'static, R: Send + Sync + 'static, F> IdentityGroup<D, E, R> for F
where
    F: FnOnce(Arc<D>) -> Result<Router<E, R>, EndpointError>,
{
    /// Evaluate only the selected pure group configuration callback.
    fn build(self, identity: Arc<D>) -> Result<Router<E, R>, EndpointError> {
        self(identity)
    }
}
/// One selected route whose typed decoding/workflow/rendering all compose as Effects.
pub struct WorkflowGroup<
    D,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// Explicit method and path; no hidden route or unsafe mutation method defaults.
    method: http::Method,
    /// Checked native path is validated during group registration.
    path: String,
    /// Selected typed input policy under the same native request/body owner.
    input: Arc<dyn Fn(Request) -> Effect<I, E, R> + Send + Sync>,
    /// Actual selected Identity workflow, consuming its typed input without Clone.
    workflow: Arc<Workflow<D, I, O, E, R>>,
    /// Safe selected renderer; HTML safety/native codecs remain its concrete return type.
    render: Arc<Renderer<O, E, R>>,
    /// Optional route-local authorization runs before decoding or executing this request.
    guard: Option<Arc<RequestGuard<D, E, R>>>,
}
impl<D, I: Send + 'static, O: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>
    WorkflowGroup<D, I, O, E, R>
{
    /// Select one complete typed route and its input/workflow/renderer callbacks without I/O.
    pub fn new(
        method: http::Method,
        path: String,
        input: impl Fn(Request) -> Effect<I, E, R> + Send + Sync + 'static,
        workflow: impl Fn(Arc<D>, I) -> Effect<O, E, R> + Send + Sync + 'static,
        render: impl Fn(O) -> Effect<Reply<E, R>, E, R> + Send + Sync + 'static,
    ) -> Self {
        Self {
            method,
            path,
            input: Arc::new(input),
            workflow: Arc::new(workflow),
            render: Arc::new(render),
            guard: None,
        }
    }
    /// Select exact endpoint/resource authorization in the same request scope.
    /// Guard failures retain their full Effect outcome and skip input/workflow/rendering.
    #[must_use]
    pub fn with_guard(
        mut self,
        guard: impl Fn(Arc<D>, Request) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Self {
        self.guard = Some(Arc::new(guard));
        self
    }
}
impl<
    D: Send + Sync + 'static,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: HasRequest + Send + Sync + 'static,
> IdentityGroup<D, E, R> for WorkflowGroup<D, I, O, E, R>
{
    /// Await request input, workflow and rendering in order under the request owner.
    /// Building retains reusable callbacks without evaluating them or cloning I/O payloads.
    fn build(self, identity: Arc<D>) -> Result<Router<E, R>, EndpointError> {
        let input = self.input;
        let workflow = self.workflow;
        let render = self.render;
        let guard = self.guard;
        let program = effect! {
            let input = Arc::clone(&input);
            let workflow = Arc::clone(&workflow);
            let render = Arc::clone(&render);
            let guard = guard.clone();
            let identity = Arc::clone(&identity);
            let request = effect_server::server! { request; }?;
            let guard_identity = identity.clone();
            if let Some(guard) = guard {
                let guarded = effect! { from_exit_once; exit: match request.try_clone() {
                    Ok(request) => Exit::Success(request),
                    Err(error) => Exit::Die(effect::Defect::from(error)),
                }, }?;
                guard(guard_identity, guarded)?;
            }
            let value = input(request)?;
            let value = workflow(identity, value)?;
            render(value)?
        };
        Ok(router! {
            methods(HttpMethodSet::new(vec![self.method])?, self.path.as_str(),
                registered! {
                    endpoint: endpoint! {
                        effect(program),
                    },
                });
        }?)
    }
}
/// Actual encoded and decoded owners given to an admitted Identity decoder.
pub struct PreparedIdentityInput {
    /// The original request's metadata and extension authority.
    pub request: Request,
    /// The encoded body in the Server's selected physical buffer.
    pub encoded: BufferView<'static>,
    /// The selected destination for decoded bytes, moved into decoder output
    /// when the workflow still needs to borrow them.
    pub decoded: BufferLease<'static>,
}

/// Typed decoder consuming the route's already admitted request and byte destinations.
type PreparedInput<I, E, R> = dyn Fn(PreparedIdentityInput) -> Effect<I, E, R> + Send + Sync;
/// Workflow consuming the definition-bound invocation token and decoded input once.
type PreparedWorkflow<D, B, I, O, E, R> =
    dyn Fn(Arc<D>, PreparedIdentityInvocation<B>, I) -> Effect<O, E, R> + Send + Sync;
/// Renderer consuming workflow output and the route's admitted output buffer.
type PreparedRenderer<O, E, R> =
    dyn Fn(O, BufferLease<'static>) -> Effect<Reply<E, R>, E, R> + Send + Sync;

/// A typed Identity route using the host's already-admitted request byte pools
/// and the definition's prepared invocation.
///
/// The route takes the admitted
/// decoded and output buffers before its optional guard. Authorization
/// precedes the route's own invocation reservation and input decoder. The
/// workflow passes its affine invocation to
/// `IdentityDefinition::invoke_prepared_once` and the renderer can transfer its
/// selected output buffer into the response.
pub struct PreparedWorkflowGroup<
    D,
    B: NativeBackend,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// Native method and path selected at inert group construction.
    route: (http::Method, String),
    /// Explicit encoded request-body ceiling applied before input decoding.
    limit: BodyLimit,
    /// Selected decoder consuming the preadmitted request input.
    input: Arc<PreparedInput<I, E, R>>,
    /// Selected workflow consuming the definition-bound native invocation token.
    workflow: Arc<PreparedWorkflow<D, B, I, O, E, R>>,
    /// Selected renderer consuming the model and admitted output backing.
    render: Arc<PreparedRenderer<O, E, R>>,
    /// Optional resource policy checked before input decoding.
    guard: Option<Arc<RequestGuard<D, E, R>>>,
}

impl<
    D,
    B: NativeBackend,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> PreparedWorkflowGroup<D, B, I, O, E, R>
{
    /// Register the route against a prepared Server/Web host selecting encoded,
    /// decoded and output byte pools. The typed callbacks are inert at startup.
    pub fn new(
        route: (http::Method, String),
        limit: BodyLimit,
        input: impl Fn(PreparedIdentityInput) -> Effect<I, E, R> + Send + Sync + 'static,
        workflow: impl Fn(Arc<D>, PreparedIdentityInvocation<B>, I) -> Effect<O, E, R>
        + Send
        + Sync
        + 'static,
        render: impl Fn(O, BufferLease<'static>) -> Effect<Reply<E, R>, E, R> + Send + Sync + 'static,
    ) -> Self {
        Self {
            route,
            limit,
            input: Arc::new(input),
            workflow: Arc::new(workflow),
            render: Arc::new(render),
            guard: None,
        }
    }

    /// Preserve a caller-selected resource authorization check before reading input.
    #[must_use]
    pub fn with_guard(
        mut self,
        guard: impl Fn(Arc<D>, Request) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Self {
        self.guard = Some(Arc::new(guard));
        self
    }
}

impl<S, C, P, M, I, O, E, R> IdentityGroup<IdentityDefinition<S, C, P, M>, E, R>
    for PreparedWorkflowGroup<IdentityDefinition<S, C, P, M>, S::Backend, I, O, E, R>
where
    S: StoreSelection,
    C: IdentityComponents<S::Backend, P>,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: HasRequest + Send + Sync + 'static,
{
    /// Register the prepared workflow route with its guard, byte admission and native invocation boundary.
    fn build(
        self,
        identity: Arc<IdentityDefinition<S, C, P, M>>,
    ) -> Result<Router<E, R>, EndpointError> {
        let Self {
            route: (method, path),
            limit,
            input,
            workflow,
            render,
            guard,
        } = self;
        let program = effect! {
            let input = input.clone();
            let workflow = workflow.clone();
            let render = render.clone();
            let guard = guard.clone();
            let identity = identity.clone();
            let request = effect_server::server! { request; }?;
            let errors = identity.clone();
            let buffers = effect::effect_from_result! { once; result: request.try_clone().map_err(move |error| errors.map_error(IdentityError::Input(ServerError::Memory(error)))), }?;
            let errors = identity.clone();
            let (decoded, output) = effect_try_sync! {
                once;
                body { Ok::<_, ServerError>((buffers.take_prepared_decoded_buffer()?, buffers.take_prepared_output_buffer()?)) },
                on_error: move |error| errors.map_error(IdentityError::Input(error)),
            }?;
            let guard_identity = identity.clone();
            if let Some(guard) = guard {
                let errors = guard_identity.clone();
                let guarded = effect::effect_from_result! { once; result: request.try_clone().map_err(move |error| errors.map_error(IdentityError::Input(ServerError::Memory(error)))), }?;
                guard(guard_identity, guarded)?;
            }
            let errors = identity.clone();
            let body = effect::effect_from_result! { once; result: request.try_clone().map_err(move |error| errors.map_error(IdentityError::Input(ServerError::Memory(error)))), }?;
            let admit = identity.clone();
            let invocation = effect_future! {
                exit_with_context;
                body: move |_: Arc<R>, _| {
                    let admit = admit.clone();
                    async move {
                        match identity! { identity: &admit, reserve_prepared_invocation(), } {
                            Ok(token) => Exit::Success(token),
                            Err(error) => error.into_exit().map_error(|error| admit.map_error(error)),
                        }
                    }
                },
            }?;
            let errors = identity.clone();
            let encoded = effect_try_future! {
                once;
                body |_cancel| {
                    async move { body.read_prepared_bytes_limited(limit).await }
                },
                on_error: move |error| errors.map_error(IdentityError::Input(error)),
            }?;
            let value = input(PreparedIdentityInput { request, encoded, decoded })?;
            let value = workflow(identity, invocation, value)?;
            render(value, output)?
        };
        Ok(router! {
            methods(HttpMethodSet::new(vec![method])?, path.as_str(),
                registered! {
                    endpoint: endpoint! {
                        effect(program),
                    },
                });
        }?)
    }
}

/// One public native HTTP handler composed as an actual scoped Effect route.
///
/// The selected callback uses `IdentityDefinition::native_http` to bind its native
/// state/service to the invocation backend. Native protocol decoding and response
/// codecs remain native, and the original response body moves directly into Reply.
pub struct NativeHttpGroup<D, E: Send + 'static, R: Send + Sync + 'static> {
    /// Explicit native HTTP method selected by the application group.
    method: http::Method,
    /// Actual checked path; native groups do not invent a second mount prefix.
    path: String,
    /// Selected whole-operation adapter over the exact installed definition.
    workflow: Arc<NativeHttpWorkflow<D, E, R>>,
}
impl<D, E: Send + 'static, R: Send + Sync + 'static> NativeHttpGroup<D, E, R> {
    /// Retain the native protocol workflow without executing I/O or decoding a request.
    pub fn new(
        method: http::Method,
        path: String,
        workflow: impl Fn(Arc<D>, Request) -> Effect<http::Response<axum::body::Body>, E, R>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        Self {
            method,
            path,
            workflow: Arc::new(workflow),
        }
    }
}
impl<D: Send + Sync + 'static, E: Send + 'static, R: HasRequest + Send + Sync + 'static>
    IdentityGroup<D, E, R> for NativeHttpGroup<D, E, R>
{
    /// Validate registration, then await the native handler under the selected request.
    /// The original response body transfers directly into Reply without buffering or copying.
    fn build(self, identity: Arc<D>) -> Result<Router<E, R>, EndpointError> {
        let workflow = self.workflow;
        let program = effect! {
            let workflow = Arc::clone(&workflow);
            let identity = Arc::clone(&identity);
            let request = effect_server::server! { request; }?;
            let response = workflow(identity, request)?;
            reply! { native(response) }
        };
        Ok(router! {
            methods(HttpMethodSet::new(vec![self.method])?, self.path.as_str(),
                registered! {
                    endpoint: endpoint! {
                        effect(program),
                    },
                });
        }?)
    }
}
/// One nonempty semantic group containing heterogeneous typed workflow routes.
///
/// Each route retains its own input/output types and composes through Server's
/// request scope. Construction retains callbacks; building performs route validation only.
pub struct WorkflowRoutes<D, E: Send + 'static, R: Send + Sync + 'static> {
    /// Ordered pure registration callbacks, never request execution callbacks.
    routes: Vec<Box<RouteFactory<D, E, R>>>,
}
impl<D: 'static, E: Send + 'static, R: Send + Sync + 'static> WorkflowRoutes<D, E, R> {
    /// Start with a real route/group so an empty semantic success cannot be selected.
    pub fn new<G: IdentityGroup<D, E, R> + Send + 'static>(first: G) -> Self {
        Self {
            routes: vec![Box::new(move |identity| first.build(identity))],
        }
    }
    /// Add another typed workflow or native group in declaration order without I/O.
    #[must_use]
    pub fn route<G: IdentityGroup<D, E, R> + Send + 'static>(mut self, route: G) -> Self {
        self.routes
            .push(Box::new(move |identity| route.build(identity)));
        self
    }
}
impl<D: 'static, E: Send + 'static, R: Send + Sync + 'static> IdentityGroup<D, E, R>
    for WorkflowRoutes<D, E, R>
{
    /// Build each checked registration once while retaining the exact definition generation.
    fn build(self, identity: Arc<D>) -> Result<Router<E, R>, EndpointError> {
        let mut router = router! {}?;
        for route in self.routes {
            let child = route(identity.clone())?;
            router = router! {
                source: router,
                include(child);
            }?;
        }
        Ok(router)
    }
}
/// Inert D19 assembly retaining selected Identity and semantic-group order.
pub struct IdentityEndpoints<D, E: Send + 'static, R: Send + Sync + 'static> {
    /// Exact selected definition supplied to all native/workflow group factories.
    identity: Arc<D>,
    /// Explicit checked mount prefix.
    prefix: String,
    /// Ordered native Server registration description.
    router: Router<E, R>,
    /// Duplicate semantic groups reject instead of silently shadowing handlers.
    groups: Vec<EndpointGroup>,
}
impl<D: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>
    IdentityEndpoints<D, E, R>
{
    /// Retain the definition and validate prefix without executing request work.
    ///
    /// # Errors
    ///
    /// Returns prefix validation or router construction errors.
    pub fn new(identity: D, prefix: &str) -> Result<Self, EndpointError> {
        route! { literal: prefix }?;
        Ok(Self {
            identity: Arc::new(identity),
            prefix: prefix.to_owned(),
            router: router! {}?,
            groups: Vec::new(),
        })
    }
    /// Share the installed definition for policy lowering without cloning its native payload.
    #[doc(hidden)]
    #[must_use]
    pub fn definition(&self) -> Arc<D> {
        self.identity.clone()
    }
    /// Build one actual native/Effect route group using the installed definition.
    ///
    /// # Errors
    ///
    /// Rejects a duplicate group and propagates its route-construction errors.
    pub fn group(
        mut self,
        kind: EndpointGroup,
        group: impl IdentityGroup<D, E, R>,
    ) -> Result<Self, EndpointError> {
        if self.groups.contains(&kind) {
            return Err(EndpointError::DuplicateGroup(kind));
        }
        let router = group.build(self.identity.clone())?;
        self.groups.push(kind);
        self.router = router! { configure; source: self.router, include(router), };
        Ok(self)
    }
    /// Contextually type an inline group at the installed definition's native boundary.
    /// The callback builds only inert routes and executes exactly once, as group does.
    ///
    /// # Errors
    ///
    /// Rejects a duplicate group and propagates the supplied group factory error.
    pub fn group_with(
        self,
        kind: EndpointGroup,
        build: impl FnOnce(Arc<D>) -> Result<Router<E, R>, EndpointError>,
    ) -> Result<Self, EndpointError> {
        self.group(kind, build)
    }
    /// Contextually type route input, authorization, workflow and renderer from this definition.
    /// Only inert registration is built now. Each request runs its guard first, then
    /// moves decoded input and workflow output once through the existing Server owner.
    ///
    /// # Errors
    ///
    /// Propagates group registration and route-construction errors.
    pub fn workflow_route<I: Send + 'static, O: Send + 'static>(
        self,
        kind: Option<EndpointGroup>,
        route: (http::Method, String),
        guard: impl Fn(Arc<D>, Request) -> Effect<(), E, R> + Send + Sync + 'static,
        input: impl Fn(Request) -> Effect<I, E, R> + Send + Sync + 'static,
        workflow: impl Fn(Arc<D>, I) -> Effect<O, E, R> + Send + Sync + 'static,
        render: impl Fn(O) -> Effect<Reply<E, R>, E, R> + Send + Sync + 'static,
    ) -> Result<Self, EndpointError>
    where
        R: HasRequest,
    {
        let group = WorkflowGroup::new(route.0, route.1, input, workflow, render).with_guard(guard);
        if let Some(kind) = kind {
            self.group(kind, group)
        } else {
            let router = group.build(self.identity.clone())?;
            Ok(self.include(router))
        }
    }
    /// Include an explicit custom typed route module under the same Identity prefix.
    #[must_use]
    pub fn include(mut self, router: Router<E, R>) -> Self {
        self.router = router! { configure; source: self.router, include(router), };
        self
    }
    /// Apply a selected scoped request pipeline to every Identity group and custom route.
    #[must_use]
    pub fn pipe_through(mut self, pipeline: effect_server::Pipeline<E, R>) -> Self {
        self.router = router! { configure; source: self.router, pipe_through(pipeline), };
        self
    }
    /// Retain selected expected-error Effect rendering without recursively rendering renderer errors.
    #[must_use]
    pub fn on_error(
        mut self,
        render: impl Fn(E) -> Effect<Reply<E, R>, E, R> + Send + Sync + 'static,
    ) -> Self {
        self.router = router! { configure; source: self.router, on_error(render), };
        self
    }
    /// Finish the actual scoped native Server group; the root prefix includes directly.
    ///
    /// # Errors
    ///
    /// Returns the completed router validation error.
    pub fn finish(self) -> Result<Router<E, R>, EndpointError> {
        if self.prefix == "/" {
            Ok(self.router)
        } else {
            Ok(router! { group(&self.prefix, self.router), }?)
        }
    }
}
