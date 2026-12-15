//! D19 semantic groups with selected typed inputs, native workflows and Effect renderers.
//!
//! Group factories build inert Server registration descriptions. Request decoding,
//! native Identity operations and renderer Effects execute only under Server's
//! existing request scope and body lifetime. Custom routes retain the same rules.
//! Native HTTP groups with compatible contracts may use `IdentityDefinition::native_http`
//! to retain their public protocol handlers and private codecs under scoped diagnostics;
//! selected callbacks provide their actual native state and native router/service.
//! Paths, decoding policies, permitted modes and public response fields stay explicit.

use crate::IdentityError;
use crate::capabilities::{NativeBackend, StoreSelection};
use crate::definition::{IdentityComponents, IdentityDefinition, PreparedIdentityInvocation};
use crate::demand::{
    ContextFutureFactory, IdentityOperationDemand, IdentityRecipeDemand, composition_recipe_layout,
    context_future_recipe_layout, layout_envelope,
};
use effect::memory::{BufferLease, BufferView, ErasedSharedFrame, MemoryError, MetadataLock};
use effect::{
    Defect, Effect, EffectConstruction, Exit, NativeContext, effect, effect_die, effect_future,
    effect_map, service,
};
use effect_server::{BodyLimit, HasRequest, HttpMethodSet, Reply, Request, Router, ServerError};
use effect_server::{endpoint, registered, reply, route, router};
use std::alloc::Layout;
use std::mem::MaybeUninit;
use std::sync::Arc;

/// One-shot inert registration factory sharing the installed definition and construction storage.
type RouteFactory<D, E, R> = dyn FnOnce(&EffectConstruction<R, E>, Arc<D>) -> Result<Router<E, R>, EndpointError>
    + Send
    + 'static;

/// Captured route-local guard callback.
type GuardCallback<D, E, R> = CapturedCallback<(Arc<D>, Request), Effect<(), E, R>>;

/// Captured prepared-workflow input decoder callback.
type PreparedInputCallback<I, E, R> = CapturedCallback<PreparedIdentityInput, Effect<I, E, R>>;

/// Captured prepared-workflow domain callback.
type PreparedWorkflowCallback<D, B, I, O, E, R> =
    CapturedCallback<(Arc<D>, PreparedIdentityInvocation<B>, I), Effect<O, E, R>>;

/// Captured prepared-workflow domain callback specialized for [`IdentityDefinition`].
type DefinitionPreparedWorkflowCallback<S, C, P, M, I, O, E, R> = PreparedWorkflowCallback<
    IdentityDefinition<S, C, P, M>,
    <S as StoreSelection>::Backend,
    I,
    O,
    E,
    R,
>;

/// Captured prepared-workflow renderer callback.
type PreparedRenderCallback<O, E, R> =
    CapturedCallback<(O, BufferLease<'static>), Effect<Reply<E, R>, E, R>>;

/// Captured native HTTP protocol callback.
type NativeHttpCallback<D, E, R> =
    CapturedCallback<(Arc<D>, Request), Effect<http::Response<axum::body::Body>, E, R>>;

/// Type-erased callback stored in a caller-supplied regional `EffectConstruction` frame,
/// avoiding global-heap `Arc<dyn Fn(...)>` allocations.
struct CapturedCallback<Arg, Out> {
    /// Regional frame retaining the concrete callback value.
    owner: ErasedSharedFrame,
    /// Checked downcast-and-invoke thunk paired with the initialized callback type.
    invoke: fn(&ErasedSharedFrame, Arg) -> Result<Out, MemoryError>,
}

impl<Arg, Out> CapturedCallback<Arg, Out> {
    /// Capture a concrete callback into `storage`'s regional recipe pool.
    fn capture<R, E, F>(
        storage: &EffectConstruction<R, E>,
        callback: F,
    ) -> Result<Self, MemoryError>
    where
        F: Fn(Arg) -> Out + Send + Sync + 'static,
    {
        let owner = storage.capture(callback)?.into_erased();
        Ok(Self {
            owner,
            invoke: |owner, arg| {
                let Some(callback) = owner.downcast_ref::<F>() else {
                    return Err(MemoryError::InvalidLayout);
                };
                Ok(callback(arg))
            },
        })
    }

    /// Fallibly retain the same regional callback frame without allocating.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            invoke: self.invoke,
        })
    }

    /// Invoke the captured callback with `arg`.
    fn call(&self, arg: Arg) -> Result<Out, MemoryError> {
        (self.invoke)(&self.owner, arg)
    }
}

/// Extract a cloned request capability from the execution environment.
fn extract_request<R: HasRequest>(env: &R) -> Result<Request, MemoryError> {
    env.request().try_clone()
}

/// Compose an endpoint policy before its resource guard without invoking a denied guard.
#[doc(hidden)]
pub fn authorized_guard<D: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    storage: &EffectConstruction<R, E>,
    authorize: impl Fn(Request) -> Effect<(), E, R> + Send + Sync + 'static,
    guard: impl Fn(Arc<D>, Request) -> Effect<(), E, R> + Send + Sync + 'static,
) -> impl Fn(Arc<D>, Request) -> Effect<(), E, R> + Send + Sync + 'static {
    let state = (|| {
        let stage_storage = storage.try_clone()?;
        let guard = stage_storage.capture(guard)?;
        Ok((stage_storage, guard))
    })()
    .map_err(|error| Effect::construction_refused(storage, error));
    move |identity, request| {
        let (stage_storage, guard) = match &state {
            Ok(ready) => ready,
            Err(refused) => return refused.clone(),
        };
        let guard = match guard.try_clone() {
            Ok(guard) => guard,
            Err(error) => return Effect::construction_refused(stage_storage, error),
        };
        let authorization_request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => {
                return effect_die! {
                    storage: stage_storage,
                    defect: Defect::from(error),
                };
            }
        };
        let authorized = authorize(authorization_request);
        let guard_storage = match stage_storage.try_clone() {
            Ok(cloned) => cloned,
            Err(error) => return Effect::construction_refused(stage_storage, error),
        };
        let pending = MetadataLock::new(Some((identity, request)));
        effect! {
            bind;
            storage: stage_storage,
            program: authorized,
            body: move |()| pending.with(Option::take).map_or_else(
                || effect_die! {
                    storage: &guard_storage,
                    defect: Defect::from(effect::LibraryDefect::WorkflowConsumed),
                },
                |(identity, request)| (guard.value())(identity, request),
            ),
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
impl From<MemoryError> for EndpointError {
    /// Preserve regional storage/capture refusals through `ServerError::Memory`.
    fn from(error: MemoryError) -> Self {
        Self::Server(ServerError::Memory(error))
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
/// Typed inert group factory receiving regional construction storage and the installed Identity definition.
pub trait IdentityGroup<D, E: Send + 'static, R: Send + Sync + 'static> {
    /// Build registrations without evaluating input, workflow or renderer Effects.
    ///
    /// # Errors
    ///
    /// Returns the selected group registration or route-validation error.
    fn build(
        self,
        storage: &EffectConstruction<R, E>,
        identity: Arc<D>,
    ) -> Result<Router<E, R>, EndpointError>;
}
impl<D, E: Send + 'static, R: Send + Sync + 'static, F> IdentityGroup<D, E, R> for F
where
    F: FnOnce(&EffectConstruction<R, E>, Arc<D>) -> Result<Router<E, R>, EndpointError>,
{
    /// Evaluate only the selected pure group configuration callback.
    fn build(
        self,
        storage: &EffectConstruction<R, E>,
        identity: Arc<D>,
    ) -> Result<Router<E, R>, EndpointError> {
        self(storage, identity)
    }
}

/// Shared regional callback bundle for [`WorkflowGroup`].
struct WorkflowCallbacks<
    D,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// Selected typed input policy under the same native request/body owner.
    input: CapturedCallback<Request, Effect<I, E, R>>,
    /// Actual selected Identity workflow, consuming its typed input without Clone.
    workflow: CapturedCallback<(Arc<D>, I), Effect<O, E, R>>,
    /// Safe selected renderer; HTML safety/native codecs remain its concrete return type.
    render: CapturedCallback<O, Effect<Reply<E, R>, E, R>>,
    /// Optional route-local authorization runs before decoding or executing this request.
    guard: Option<GuardCallback<D, E, R>>,
}

impl<D, I: Send + 'static, O: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>
    WorkflowCallbacks<D, I, O, E, R>
{
    /// Fallibly retain all callback frames without allocating.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            input: self.input.try_clone()?,
            workflow: self.workflow.try_clone()?,
            render: self.render.try_clone()?,
            guard: self
                .guard
                .as_ref()
                .map(CapturedCallback::try_clone)
                .transpose()?,
        })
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
    /// Regionally captured route callbacks.
    callbacks: WorkflowCallbacks<D, I, O, E, R>,
}
impl<D, I: Send + 'static, O: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>
    WorkflowGroup<D, I, O, E, R>
{
    /// Select one complete typed route and capture its input/workflow/renderer callbacks
    /// in `storage` without executing I/O or allocating global-heap callback `Arc`s.
    ///
    /// # Errors
    /// Returns a regional storage refusal if the callbacks cannot be captured in `storage`.
    pub fn new(
        storage: &EffectConstruction<R, E>,
        method: http::Method,
        path: String,
        input: impl Fn(Request) -> Effect<I, E, R> + Send + Sync + 'static,
        workflow: impl Fn(Arc<D>, I) -> Effect<O, E, R> + Send + Sync + 'static,
        render: impl Fn(O) -> Effect<Reply<E, R>, E, R> + Send + Sync + 'static,
    ) -> Result<Self, EndpointError>
    where
        D: Send + Sync + 'static,
    {
        Ok(Self {
            method,
            path,
            callbacks: WorkflowCallbacks {
                input: CapturedCallback::capture(storage, input)?,
                workflow: CapturedCallback::capture(storage, move |(identity, value)| {
                    workflow(identity, value)
                })?,
                render: CapturedCallback::capture(storage, render)?,
                guard: None,
            },
        })
    }
    /// Select exact endpoint/resource authorization in the same request scope.
    /// Guard failures retain their full Effect outcome and skip input/workflow/rendering.
    ///
    /// # Errors
    /// Returns a regional storage refusal if the guard callback cannot be captured in `storage`.
    pub fn with_guard(
        mut self,
        storage: &EffectConstruction<R, E>,
        guard: impl Fn(Arc<D>, Request) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Result<Self, EndpointError>
    where
        D: Send + Sync + 'static,
    {
        self.callbacks.guard = Some(CapturedCallback::capture(
            storage,
            move |(identity, request)| guard(identity, request),
        )?);
        Ok(self)
    }
}

/// Continue a [`WorkflowGroup`] request after optional guard completion.
fn run_workflow_after_guard<D, I, O, E, R>(
    step_storage: &EffectConstruction<R, E>,
    identity: Arc<D>,
    request: Request,
    input: &CapturedCallback<Request, Effect<I, E, R>>,
    workflow: CapturedCallback<(Arc<D>, I), Effect<O, E, R>>,
    render: CapturedCallback<O, Effect<Reply<E, R>, E, R>>,
) -> Effect<Reply<E, R>, E, R>
where
    D: Send + Sync + 'static,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let decoded = match input.call(request) {
        Ok(effect) => effect,
        Err(error) => return Effect::construction_refused(step_storage, error),
    };
    let workflow_storage = match step_storage.try_clone() {
        Ok(storage) => storage,
        Err(error) => return Effect::construction_refused(step_storage, error),
    };
    let pending = MetadataLock::new(Some((identity, workflow, render)));
    effect! {
        bind;
        storage: step_storage,
        program: decoded,
        body: move |value| {
            let Some((identity, workflow, render)) = pending.with(Option::take) else {
                return effect_die! {
                    storage: &workflow_storage,
                    defect: Defect::from(effect::LibraryDefect::WorkflowConsumed),
                };
            };
            let executed = match workflow.call((identity, value)) {
                Ok(effect) => effect,
                Err(error) => return Effect::construction_refused(&workflow_storage, error),
            };
            let render_storage = match workflow_storage.try_clone() {
                Ok(storage) => storage,
                Err(error) => return Effect::construction_refused(&workflow_storage, error),
            };
            let pending_render = MetadataLock::new(Some(render));
            effect! {
                bind;
                storage: &workflow_storage,
                program: executed,
                body: move |output| pending_render.with(Option::take).map_or_else(
                    || effect_die! {
                        storage: &render_storage,
                        defect: Defect::from(effect::LibraryDefect::WorkflowConsumed),
                    },
                    |render| match render.call(output) {
                        Ok(effect) => effect,
                        Err(error) => Effect::construction_refused(&render_storage, error),
                    },
                ),
            }
        },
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
    fn build(
        self,
        storage: &EffectConstruction<R, E>,
        identity: Arc<D>,
    ) -> Result<Router<E, R>, EndpointError> {
        let callbacks = self.callbacks;
        let step_storage = storage.try_clone()?;
        let request_effect = service! {
            storage: storage,
            env: extract_request::<R>,
        };
        let program = effect! {
            bind;
            storage: storage,
            program: request_effect,
            body: move |request: Result<Request, MemoryError>| {
                let request = match request {
                    Ok(request) => request,
                    Err(error) => {
                        return effect_die! {
                            storage: &step_storage,
                            defect: Defect::from(error),
                        };
                    }
                };
                let callbacks = match callbacks.try_clone() {
                    Ok(callbacks) => callbacks,
                    Err(error) => return Effect::construction_refused(&step_storage, error),
                };
                let identity = Arc::clone(&identity);
                if let Some(guard) = callbacks.guard {
                    let guarded = match request.try_clone() {
                        Ok(request) => request,
                        Err(error) => {
                            return effect_die! {
                                storage: &step_storage,
                                defect: Defect::from(error),
                            };
                        }
                    };
                    let guard_effect = match guard.call((Arc::clone(&identity), guarded)) {
                        Ok(effect) => effect,
                        Err(error) => return Effect::construction_refused(&step_storage, error),
                    };
                    let after_storage = match step_storage.try_clone() {
                        Ok(storage) => storage,
                        Err(error) => return Effect::construction_refused(&step_storage, error),
                    };
                    let pending = MetadataLock::new(Some((
                        identity,
                        request,
                        callbacks.input,
                        callbacks.workflow,
                        callbacks.render,
                    )));
                    effect! {
                        bind;
                        storage: &step_storage,
                        program: guard_effect,
                        body: move |()| pending.with(Option::take).map_or_else(
                            || effect_die! {
                                storage: &after_storage,
                                defect: Defect::from(effect::LibraryDefect::WorkflowConsumed),
                            },
                            |(identity, request, input, workflow, render)| {
                                run_workflow_after_guard(
                                    &after_storage,
                                    identity,
                                    request,
                                    &input,
                                    workflow,
                                    render,
                                )
                            },
                        ),
                    }
                } else {
                    run_workflow_after_guard(
                        &step_storage,
                        identity,
                        request,
                        &callbacks.input,
                        callbacks.workflow,
                        callbacks.render,
                    )
                }
            },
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

/// Regionally captured callbacks for [`PreparedWorkflowGroup`].
struct PreparedWorkflowCallbacks<
    D,
    B: NativeBackend,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// Selected decoder consuming the preadmitted request input.
    input: PreparedInputCallback<I, E, R>,
    /// Selected workflow consuming the definition-bound native invocation token.
    workflow: PreparedWorkflowCallback<D, B, I, O, E, R>,
    /// Selected renderer consuming the model and admitted output backing.
    render: PreparedRenderCallback<O, E, R>,
    /// Optional resource policy checked before input decoding.
    guard: Option<GuardCallback<D, E, R>>,
}

impl<
    D,
    B: NativeBackend,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> PreparedWorkflowCallbacks<D, B, I, O, E, R>
{
    /// Fallibly retain all callback frames without allocating.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            input: self.input.try_clone()?,
            workflow: self.workflow.try_clone()?,
            render: self.render.try_clone()?,
            guard: self
                .guard
                .as_ref()
                .map(CapturedCallback::try_clone)
                .transpose()?,
        })
    }
}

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
    /// Regionally captured input/workflow/renderer/guard callbacks.
    callbacks: PreparedWorkflowCallbacks<D, B, I, O, E, R>,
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
    /// decoded and output byte pools. Captures all callbacks regionally in `storage`
    /// without allocating global-heap `Arc`s. The typed callbacks are inert at startup.
    ///
    /// # Errors
    /// Returns a regional storage refusal if the callbacks cannot be captured in `storage`.
    pub fn new(
        storage: &EffectConstruction<R, E>,
        route: (http::Method, String),
        limit: BodyLimit,
        input: impl Fn(PreparedIdentityInput) -> Effect<I, E, R> + Send + Sync + 'static,
        workflow: impl Fn(Arc<D>, PreparedIdentityInvocation<B>, I) -> Effect<O, E, R>
        + Send
        + Sync
        + 'static,
        render: impl Fn(O, BufferLease<'static>) -> Effect<Reply<E, R>, E, R> + Send + Sync + 'static,
    ) -> Result<Self, EndpointError>
    where
        D: Send + Sync + 'static,
    {
        Ok(Self {
            route,
            limit,
            callbacks: PreparedWorkflowCallbacks {
                input: CapturedCallback::capture(storage, input)?,
                workflow: CapturedCallback::capture(
                    storage,
                    move |(identity, invocation, value)| workflow(identity, invocation, value),
                )?,
                render: CapturedCallback::capture(storage, move |(value, output)| {
                    render(value, output)
                })?,
                guard: None,
            },
        })
    }

    /// Preserve a caller-selected resource authorization check before reading input.
    ///
    /// # Errors
    /// Returns a regional storage refusal if the guard callback cannot be captured in `storage`.
    pub fn with_guard(
        mut self,
        storage: &EffectConstruction<R, E>,
        guard: impl Fn(Arc<D>, Request) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Result<Self, EndpointError>
    where
        D: Send + Sync + 'static,
    {
        self.callbacks.guard = Some(CapturedCallback::capture(
            storage,
            move |(identity, request)| guard(identity, request),
        )?);
        Ok(self)
    }
}

/// Type alias for the admitted body-read result tuple passed between prepared workflow steps.
type PreparedReadOutput<B> = (Request, PreparedIdentityInvocation<B>, BufferView<'static>);

/// State moved into the prepared request-body future factory.
type PreparedReadState<S, C, P, M> = (
    Arc<IdentityDefinition<S, C, P, M>>,
    MetadataLock<Option<Request>>,
    BodyLimit,
);

/// Retained one-shot state passed across the guard -> body-read -> input -> workflow -> render chain.
struct PreparedStepState<S, C, P, M, I, O, E, R>
where
    S: StoreSelection,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Definition handle retained for invocation reservation and workflow execution.
    identity: Arc<IdentityDefinition<S, C, P, M>>,
    /// Admitted request handle whose body will be read after guard approval.
    request: Request,
    /// Pre-claimed decoded request byte buffer.
    decoded: BufferLease<'static>,
    /// Pre-claimed rendered response byte buffer.
    output: BufferLease<'static>,
    /// Configured body byte ceiling.
    limit: BodyLimit,
    /// Captured decoder callback.
    input: PreparedInputCallback<I, E, R>,
    /// Captured workflow callback.
    workflow: DefinitionPreparedWorkflowCallback<S, C, P, M, I, O, E, R>,
    /// Captured renderer callback.
    render: PreparedRenderCallback<O, E, R>,
}

/// Retained state for the workflow + render tail of a [`PreparedWorkflowGroup`].
struct PreparedWorkflowTail<S, C, P, M, I, O, E, R>
where
    S: StoreSelection,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Definition handle passed into the workflow callback.
    identity: Arc<IdentityDefinition<S, C, P, M>>,
    /// Admitted invocation token moved once into the workflow callback.
    invocation: PreparedIdentityInvocation<S::Backend>,
    /// Pre-claimed output buffer moved once into the renderer callback.
    output: BufferLease<'static>,
    /// Captured workflow callback.
    workflow: DefinitionPreparedWorkflowCallback<S, C, P, M, I, O, E, R>,
    /// Captured renderer callback.
    render: PreparedRenderCallback<O, E, R>,
}

/// Shared contextual future factory reserving the prepared invocation BEFORE reading the
/// limited prepared request body. Shared by [`PreparedWorkflowGroup::build`] and
/// [`PreparedWorkflowGroup::frame_demand_with`] so demand math matches the exact future layout.
fn build_prepared_read_factory<S, C, P, M, E, R>(
    state: Option<PreparedReadState<S, C, P, M>>,
) -> impl ContextFutureFactory<PreparedReadOutput<S::Backend>, E, R>
where
    S: StoreSelection,
    C: IdentityComponents<S::Backend, P>,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    move |_: Arc<R>, _: NativeContext| {
        let prepared = state.as_ref().map(|(identity, request, limit)| {
            (Arc::clone(identity), request.with(Option::take), *limit)
        });
        async move {
            let Some((identity, Some(request), limit)) = prepared else {
                return Exit::Die(Defect::from(effect::LibraryDefect::FutureFactoryConsumed));
            };
            let invocation = match crate::identity! { identity: identity, reserve_prepared_invocation() }
            {
                Ok(token) => token,
                Err(error) => return identity.map_error_exit(error),
            };
            let body = match request.try_clone() {
                Ok(body) => body,
                Err(error) => {
                    return identity
                        .map_error_exit(IdentityError::Input(ServerError::Memory(error)));
                }
            };
            let encoded = match body.read_prepared_bytes_limited(limit).await {
                Ok(encoded) => encoded,
                Err(error) => return identity.map_error_exit(IdentityError::Input(error)),
            };
            Exit::Success((request, invocation, encoded))
        }
    }
}

/// Execute the workflow and renderer stages of [`PreparedWorkflowGroup`] once input is decoded.
fn run_prepared_workflow_tail<S, C, P, M, I, O, E, R>(
    workflow_storage: &EffectConstruction<R, E>,
    tail: PreparedWorkflowTail<S, C, P, M, I, O, E, R>,
    value: I,
) -> Effect<Reply<E, R>, E, R>
where
    S: StoreSelection,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let PreparedWorkflowTail {
        identity,
        invocation,
        output,
        workflow,
        render,
    } = tail;
    let executed = match workflow.call((identity, invocation, value)) {
        Ok(effect) => effect,
        Err(error) => return Effect::construction_refused(workflow_storage, error),
    };
    let render_storage = match workflow_storage.try_clone() {
        Ok(storage) => storage,
        Err(error) => return Effect::construction_refused(workflow_storage, error),
    };
    let pending_render = MetadataLock::new(Some((output, render)));
    effect! {
        bind;
        storage: workflow_storage,
        program: executed,
        body: move |result| pending_render.with(Option::take).map_or_else(
            || effect_die! {
                storage: &render_storage,
                defect: Defect::from(effect::LibraryDefect::WorkflowConsumed),
            },
            |(output, render)| match render.call((result, output)) {
                Ok(effect) => effect,
                Err(error) => Effect::construction_refused(&render_storage, error),
            },
        ),
    }
}

/// Execute the invocation reservation, body read, decoder, workflow, and renderer stages
/// of [`PreparedWorkflowGroup`] after any optional guard has succeeded.
fn run_prepared_workflow_after_guard<S, C, P, M, I, O, E, R>(
    step_storage: &EffectConstruction<R, E>,
    state: PreparedStepState<S, C, P, M, I, O, E, R>,
) -> Effect<Reply<E, R>, E, R>
where
    S: StoreSelection,
    C: IdentityComponents<S::Backend, P>,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let PreparedStepState {
        identity,
        request,
        decoded,
        output,
        limit,
        input,
        workflow,
        render,
    } = state;
    let read_factory = build_prepared_read_factory(Some((
        Arc::clone(&identity),
        MetadataLock::new(Some(request)),
        limit,
    )));
    let read_effect = effect_future! {
        exit_with_context;
        storage: step_storage,
        body: read_factory,
    };
    let decode_storage = match step_storage.try_clone() {
        Ok(storage) => storage,
        Err(error) => return Effect::construction_refused(step_storage, error),
    };
    let pending_decode =
        MetadataLock::new(Some((identity, decoded, output, input, workflow, render)));
    effect! {
        bind;
        storage: step_storage,
        program: read_effect,
        body: move |(request, invocation, encoded)| {
            let Some((identity, decoded, output, input, workflow, render)) =
                pending_decode.with(Option::take)
            else {
                return effect_die! {
                    storage: &decode_storage,
                    defect: Defect::from(effect::LibraryDefect::WorkflowConsumed),
                };
            };
            let decoded_effect = match input.call(PreparedIdentityInput {
                request,
                encoded,
                decoded,
            }) {
                Ok(effect) => effect,
                Err(error) => return Effect::construction_refused(&decode_storage, error),
            };
            let workflow_storage = match decode_storage.try_clone() {
                Ok(storage) => storage,
                Err(error) => return Effect::construction_refused(&decode_storage, error),
            };
            let pending_tail = MetadataLock::new(Some(PreparedWorkflowTail {
                identity,
                invocation,
                output,
                workflow,
                render,
            }));
            effect! {
                bind;
                storage: &decode_storage,
                program: decoded_effect,
                body: move |value| pending_tail.with(Option::take).map_or_else(
                    || effect_die! {
                        storage: &workflow_storage,
                        defect: Defect::from(effect::LibraryDefect::WorkflowConsumed),
                    },
                    |tail| run_prepared_workflow_tail(&workflow_storage, tail, value),
                ),
            }
        },
    }
}

/// Retained pending state inside [`PreparedWorkflowGroup`]'s decode bind closure.
type PreparedDecodePending<S, C, P, M, I, O, E, R> = MetadataLock<
    Option<(
        Arc<IdentityDefinition<S, C, P, M>>,
        BufferLease<'static>,
        BufferLease<'static>,
        PreparedInputCallback<I, E, R>,
        PreparedWorkflowCallback<
            IdentityDefinition<S, C, P, M>,
            <S as StoreSelection>::Backend,
            I,
            O,
            E,
            R,
        >,
        PreparedRenderCallback<O, E, R>,
    )>,
>;

/// Retained pending state inside [`PreparedWorkflowGroup`]'s render bind closure.
type PreparedRenderPending<O, E, R> =
    MetadataLock<Option<(BufferLease<'static>, PreparedRenderCallback<O, E, R>)>>;

/// Compute the recipe-layout envelope and read-future pending/completion layouts for a
/// [`PreparedWorkflowGroup`] route.
fn prepared_workflow_layouts<S, C, P, M, I, O, E, R>(
    callback_layouts: &[Layout],
    guard_recipe: IdentityRecipeDemand,
    input_recipe: IdentityRecipeDemand,
    workflow_recipe: IdentityRecipeDemand,
    render_recipe: IdentityRecipeDemand,
) -> Result<(Layout, Layout, Layout), MemoryError>
where
    S: StoreSelection,
    C: IdentityComponents<S::Backend, P>,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let read_factory = build_prepared_read_factory::<S, C, P, M, E, R>(None);
    let (read_pending, read_completion) =
        Effect::<PreparedReadOutput<S::Backend>, E, R>::stored_exit_future_with_context_layouts(
            &read_factory,
        );
    let read_recipe = context_future_recipe_layout::<_, E>(&read_factory);

    let service_recipe = Layout::new::<(fn(MemoryError) -> E,)>();
    let outer_bind_recipe = composition_recipe_layout::<
        Result<Request, MemoryError>,
        E,
        R,
        (
            EffectConstruction<R, E>,
            PreparedWorkflowCallbacks<
                IdentityDefinition<S, C, P, M>,
                <S as StoreSelection>::Backend,
                I,
                O,
                E,
                R,
            >,
            Arc<IdentityDefinition<S, C, P, M>>,
        ),
    >();
    let guard_bind_recipe = composition_recipe_layout::<
        (),
        E,
        R,
        (
            EffectConstruction<R, E>,
            MetadataLock<Option<PreparedStepState<S, C, P, M, I, O, E, R>>>,
        ),
    >();
    let decode_bind_recipe = composition_recipe_layout::<
        PreparedReadOutput<S::Backend>,
        E,
        R,
        (
            EffectConstruction<R, E>,
            PreparedDecodePending<S, C, P, M, I, O, E, R>,
        ),
    >();
    let workflow_bind_recipe = composition_recipe_layout::<
        I,
        E,
        R,
        (
            EffectConstruction<R, E>,
            MetadataLock<Option<PreparedWorkflowTail<S, C, P, M, I, O, E, R>>>,
        ),
    >();
    let render_bind_recipe = composition_recipe_layout::<
        O,
        E,
        R,
        (EffectConstruction<R, E>, PreparedRenderPending<O, E, R>),
    >();
    let error_exit_recipe = Layout::new::<(
        MetadataLock<MaybeUninit<Exit<Reply<E, R>, E>>>,
        fn(MemoryError) -> E,
    )>();
    let die_recipe = Layout::new::<(Defect, fn(MemoryError) -> E)>();

    let callback_envelope = layout_envelope(callback_layouts)?;
    let recipe_layout = layout_envelope(&[
        callback_envelope,
        service_recipe,
        outer_bind_recipe,
        guard_bind_recipe,
        read_recipe,
        decode_bind_recipe,
        workflow_bind_recipe,
        render_bind_recipe,
        error_exit_recipe,
        die_recipe,
        guard_recipe.frame_layout,
        input_recipe.frame_layout,
        workflow_recipe.frame_layout,
        render_recipe.frame_layout,
    ])?;
    Ok((recipe_layout, read_pending, read_completion))
}

/// Exact simultaneous recipe-frame peak across static router retention and dynamic handoffs.
fn prepared_workflow_peak_recipes(
    has_guard: bool,
    guard_frames: usize,
    input_frames: usize,
    workflow_frames: usize,
    render_frames: usize,
) -> Result<usize, MemoryError> {
    // Static retained by Router: 3 callbacks (+ 1 if guard) + service (1) + outer bind (1) = 5 (or 6).
    let static_frames = 5usize + usize::from(has_guard);
    let peak_guard_to_read = static_frames
        .checked_add(guard_frames)
        .and_then(|n| n.checked_add(usize::from(has_guard) + 2))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let peak_read_to_input = static_frames
        .checked_add(3)
        .and_then(|n| n.checked_add(input_frames))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let peak_input_to_workflow = static_frames
        .checked_add(2)
        .and_then(|n| n.checked_add(input_frames))
        .and_then(|n| n.checked_add(workflow_frames))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let peak_workflow_to_render = static_frames
        .checked_add(1)
        .and_then(|n| n.checked_add(workflow_frames))
        .and_then(|n| n.checked_add(render_frames))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(peak_guard_to_read
        .max(peak_read_to_input)
        .max(peak_input_to_workflow)
        .max(peak_workflow_to_render))
}

/// Exact peak work-frame count across all sequential phases of a [`PreparedWorkflowGroup`] route.
fn prepared_workflow_peak_work(
    guard: Option<IdentityOperationDemand>,
    input_work: usize,
    workflow_work: usize,
    render_work: usize,
) -> usize {
    let retained = IdentityOperationDemand::COMPOSE_RETAINED_WORK_FRAMES;
    let guard_depth = usize::from(guard.is_some());
    let phase_service = IdentityOperationDemand::COMPOSE_HANDOFF_WORK_FRAMES
        + IdentityOperationDemand::NATIVE_LEAF_WORK_FRAMES;
    let phase_guard = guard.map_or(0, |g| {
        retained + IdentityOperationDemand::COMPOSE_ACTIVE_WORK_FRAMES + g.work_frames
    });
    let phase_read = (1 + guard_depth) * retained
        + IdentityOperationDemand::COMPOSE_ACTIVE_WORK_FRAMES
        + IdentityOperationDemand::CONTEXT_FUTURE_WORK_FRAMES;
    let phase_input = (2 + guard_depth) * retained
        + IdentityOperationDemand::COMPOSE_ACTIVE_WORK_FRAMES
        + input_work;
    let phase_workflow = (3 + guard_depth) * retained
        + IdentityOperationDemand::COMPOSE_ACTIVE_WORK_FRAMES
        + workflow_work;
    let handoff_render = (3 + guard_depth) * retained
        + IdentityOperationDemand::COMPOSE_HANDOFF_WORK_FRAMES
        + IdentityOperationDemand::NATIVE_LEAF_WORK_FRAMES;
    let phase_render = (4 + guard_depth) * retained + render_work;
    phase_service
        .max(phase_guard)
        .max(phase_read)
        .max(phase_input)
        .max(phase_workflow)
        .max(handoff_render)
        .max(phase_render)
}

impl<S, C, P, M, I, O, E, R>
    PreparedWorkflowGroup<IdentityDefinition<S, C, P, M>, S::Backend, I, O, E, R>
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
    /// Exact upfront framework demand for building and executing one [`PreparedWorkflowGroup`]
    /// route with synchronous leaf callbacks (no probing or heap fallback).
    ///
    /// For routes with async or effectful `guard`/`input`/`workflow`/`render` callbacks or
    /// capturing callback closures, use [`Self::frame_demand_with`].
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn frame_demand() -> Result<IdentityOperationDemand, MemoryError> {
        let sync_leaf_i = IdentityOperationDemand {
            recipe: IdentityRecipeDemand::new(1, Layout::new::<()>()),
            work_frames: IdentityOperationDemand::SYNC_LEAF_WORK_FRAMES,
            work_layout: Effect::<I, E, R>::sync_execution_layout()?,
            cleanup_frames: 0,
            cleanup_layout: Layout::new::<()>(),
            detached_cancellations: 0,
        };
        let sync_leaf_o = IdentityOperationDemand {
            recipe: IdentityRecipeDemand::new(1, Layout::new::<()>()),
            work_frames: IdentityOperationDemand::SYNC_LEAF_WORK_FRAMES,
            work_layout: Effect::<O, E, R>::sync_execution_layout()?,
            cleanup_frames: 0,
            cleanup_layout: Layout::new::<()>(),
            detached_cancellations: 0,
        };
        let sync_leaf_reply = IdentityOperationDemand {
            recipe: IdentityRecipeDemand::new(1, Layout::new::<()>()),
            work_frames: IdentityOperationDemand::SYNC_LEAF_WORK_FRAMES,
            work_layout: Effect::<Reply<E, R>, E, R>::sync_execution_layout()?,
            cleanup_frames: 0,
            cleanup_layout: Layout::new::<()>(),
            detached_cancellations: 0,
        };
        Self::frame_demand_with(&[], None, sync_leaf_i, sync_leaf_o, sync_leaf_reply)
    }

    /// Exact upfront recipe, work, cleanup, and detached-cancellation demand for building and
    /// executing one [`PreparedWorkflowGroup`] route given the concrete callback closure layouts
    /// (from `Layout::new::<F>()`) and inner demands of `guard`, `input`, `workflow`, and `render`.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn frame_demand_with(
        callback_layouts: &[Layout],
        guard: Option<IdentityOperationDemand>,
        input: IdentityOperationDemand,
        workflow: IdentityOperationDemand,
        render: IdentityOperationDemand,
    ) -> Result<IdentityOperationDemand, MemoryError> {
        let guard_recipe = guard.map_or(IdentityRecipeDemand::ZERO, |demand| demand.recipe);
        let (recipe_layout, read_pending, read_completion) =
            prepared_workflow_layouts::<S, C, P, M, I, O, E, R>(
                callback_layouts,
                guard_recipe,
                input.recipe,
                workflow.recipe,
                render.recipe,
            )?;
        let recipe_frames = prepared_workflow_peak_recipes(
            guard.is_some(),
            guard_recipe.frame_count,
            input.recipe.frame_count,
            workflow.recipe.frame_count,
            render.recipe.frame_count,
        )?;
        let work_frames = prepared_workflow_peak_work(
            guard,
            input.work_frames,
            workflow.work_frames,
            render.work_frames,
        );
        let work_layout = layout_envelope(&[
            Effect::<Result<Request, MemoryError>, E, R>::sync_execution_layout()?,
            Effect::<(), E, R>::sync_execution_layout()?,
            Effect::<PreparedReadOutput<S::Backend>, E, R>::sync_execution_layout()?,
            Effect::<I, E, R>::sync_execution_layout()?,
            Effect::<O, E, R>::sync_execution_layout()?,
            Effect::<Reply<E, R>, E, R>::sync_execution_layout()?,
            read_pending,
            read_completion,
            guard.map_or(Layout::new::<()>(), |g| g.work_layout),
            input.work_layout,
            workflow.work_layout,
            render.work_layout,
        ])?;
        let cleanup_frames = guard
            .map_or(0, |g| g.cleanup_frames)
            .max(input.cleanup_frames)
            .max(workflow.cleanup_frames)
            .max(render.cleanup_frames);
        let cleanup_layout = layout_envelope(&[
            guard.map_or(Layout::new::<()>(), |g| g.cleanup_layout),
            input.cleanup_layout,
            workflow.cleanup_layout,
            render.cleanup_layout,
        ])?;
        let detached_cancellations = guard
            .map_or(0, |g| g.detached_cancellations)
            .max(input.detached_cancellations)
            .max(workflow.detached_cancellations)
            .max(render.detached_cancellations);

        Ok(IdentityOperationDemand {
            recipe: IdentityRecipeDemand::new(recipe_frames, recipe_layout),
            work_frames,
            work_layout,
            cleanup_frames,
            cleanup_layout,
            detached_cancellations,
        })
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
        storage: &EffectConstruction<R, E>,
        identity: Arc<IdentityDefinition<S, C, P, M>>,
    ) -> Result<Router<E, R>, EndpointError> {
        let Self {
            route: (method, path),
            limit,
            callbacks,
        } = self;
        let step_storage = storage.try_clone()?;
        let request_effect = service! {
            storage: storage,
            env: extract_request::<R>,
        };
        let program = effect! {
            bind;
            storage: storage,
            program: request_effect,
            body: move |request: Result<Request, MemoryError>| {
                let request = match request {
                    Ok(request) => request,
                    Err(error) => {
                        let exit = identity.map_error_exit(IdentityError::Input(
                            ServerError::Memory(error),
                        ));
                        return effect! { from_exit_once; storage: &step_storage, exit: exit, };
                    }
                };
                let (decoded, output) = match (
                    request.take_prepared_decoded_buffer(),
                    request.take_prepared_output_buffer(),
                ) {
                    (Ok(decoded), Ok(output)) => (decoded, output),
                    (Err(error), _) | (_, Err(error)) => {
                        let exit = identity.map_error_exit(IdentityError::Input(error));
                        return effect! { from_exit_once; storage: &step_storage, exit: exit, };
                    }
                };
                let callbacks = match callbacks.try_clone() {
                    Ok(callbacks) => callbacks,
                    Err(error) => return Effect::construction_refused(&step_storage, error),
                };
                let step_state = PreparedStepState {
                    identity: Arc::clone(&identity),
                    request,
                    decoded,
                    output,
                    limit,
                    input: callbacks.input,
                    workflow: callbacks.workflow,
                    render: callbacks.render,
                };
                if let Some(guard) = callbacks.guard {
                    let guarded = match step_state.request.try_clone() {
                        Ok(request) => request,
                        Err(error) => {
                            let exit = identity.map_error_exit(IdentityError::Input(
                                ServerError::Memory(error),
                            ));
                            return effect! { from_exit_once; storage: &step_storage, exit: exit, };
                        }
                    };
                    let guard_effect = match guard.call((Arc::clone(&identity), guarded)) {
                        Ok(effect) => effect,
                        Err(error) => return Effect::construction_refused(&step_storage, error),
                    };
                    let after_storage = match step_storage.try_clone() {
                        Ok(storage) => storage,
                        Err(error) => return Effect::construction_refused(&step_storage, error),
                    };
                    let pending = MetadataLock::new(Some(step_state));
                    effect! {
                        bind;
                        storage: &step_storage,
                        program: guard_effect,
                        body: move |()| pending.with(Option::take).map_or_else(
                            || effect_die! {
                                storage: &after_storage,
                                defect: Defect::from(effect::LibraryDefect::WorkflowConsumed),
                            },
                            |state| run_prepared_workflow_after_guard(&after_storage, state),
                        ),
                    }
                } else {
                    run_prepared_workflow_after_guard(&step_storage, step_state)
                }
            },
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
    /// Selected whole-operation adapter captured regionally in `storage`.
    workflow: NativeHttpCallback<D, E, R>,
}
impl<D, E: Send + 'static, R: Send + Sync + 'static> NativeHttpGroup<D, E, R> {
    /// Retain the native protocol workflow in `storage` without executing I/O or decoding a request.
    ///
    /// # Errors
    /// Returns a regional storage refusal if the workflow callback cannot be captured in `storage`.
    pub fn new(
        storage: &EffectConstruction<R, E>,
        method: http::Method,
        path: String,
        workflow: impl Fn(Arc<D>, Request) -> Effect<http::Response<axum::body::Body>, E, R>
        + Send
        + Sync
        + 'static,
    ) -> Result<Self, EndpointError>
    where
        D: Send + Sync + 'static,
    {
        Ok(Self {
            method,
            path,
            workflow: CapturedCallback::capture(storage, move |(identity, request)| {
                workflow(identity, request)
            })?,
        })
    }
}
impl<D: Send + Sync + 'static, E: Send + 'static, R: HasRequest + Send + Sync + 'static>
    IdentityGroup<D, E, R> for NativeHttpGroup<D, E, R>
{
    /// Validate registration, then await the native handler under the selected request.
    /// The original response body transfers directly into Reply without buffering or copying.
    fn build(
        self,
        storage: &EffectConstruction<R, E>,
        identity: Arc<D>,
    ) -> Result<Router<E, R>, EndpointError> {
        let workflow = self.workflow;
        let step_storage = storage.try_clone()?;
        let request_effect = service! {
            storage: storage,
            env: extract_request::<R>,
        };
        let program = effect! {
            bind;
            storage: storage,
            program: request_effect,
            body: move |request: Result<Request, MemoryError>| {
                let request = match request {
                    Ok(request) => request,
                    Err(error) => {
                        return effect_die! {
                            storage: &step_storage,
                            defect: Defect::from(error),
                        };
                    }
                };
                let response = match workflow.call((Arc::clone(&identity), request)) {
                    Ok(effect) => effect,
                    Err(error) => return Effect::construction_refused(&step_storage, error),
                };
                effect_map! {
                    storage: &step_storage,
                    program: response,
                    map: |response| reply! { native(response) },
                }
            },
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
            routes: vec![Box::new(move |storage, identity| {
                first.build(storage, identity)
            })],
        }
    }
    /// Add another typed workflow or native group in declaration order without I/O.
    #[must_use]
    pub fn route<G: IdentityGroup<D, E, R> + Send + 'static>(mut self, route: G) -> Self {
        self.routes.push(Box::new(move |storage, identity| {
            route.build(storage, identity)
        }));
        self
    }
}
impl<D: 'static, E: Send + 'static, R: Send + Sync + 'static> IdentityGroup<D, E, R>
    for WorkflowRoutes<D, E, R>
{
    /// Build each checked registration once while retaining the exact definition generation.
    fn build(
        self,
        storage: &EffectConstruction<R, E>,
        identity: Arc<D>,
    ) -> Result<Router<E, R>, EndpointError> {
        let mut router = router! {}?;
        for route in self.routes {
            let child = route(storage, identity.clone())?;
            router = router! {
                source: router,
                include(child);
            }?;
        }
        Ok(router)
    }
}
/// Inert D19 assembly retaining selected Identity, regional construction storage, and semantic-group order.
pub struct IdentityEndpoints<D, E: Send + 'static, R: Send + Sync + 'static> {
    /// Regional recipe construction authority shared across all assembled groups.
    storage: EffectConstruction<R, E>,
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
    /// Retain the regional construction storage, definition, and validated prefix without executing request work.
    ///
    /// # Errors
    ///
    /// Returns prefix validation or router construction errors.
    pub fn new(
        storage: EffectConstruction<R, E>,
        identity: D,
        prefix: &str,
    ) -> Result<Self, EndpointError> {
        route! { literal: prefix }?;
        Ok(Self {
            storage,
            identity: Arc::new(identity),
            prefix: prefix.to_owned(),
            router: router! {}?,
            groups: Vec::new(),
        })
    }
    /// Borrow the retained regional construction storage for macro lowering and route builders.
    #[must_use]
    pub const fn storage(&self) -> &EffectConstruction<R, E> {
        &self.storage
    }
    /// Share the installed definition for policy lowering without cloning its native payload.
    #[doc(hidden)]
    #[must_use]
    pub fn definition(&self) -> Arc<D> {
        self.identity.clone()
    }
    /// Build one actual native/Effect route group using the installed definition and regional storage.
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
        let router = group.build(&self.storage, self.identity.clone())?;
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
        build: impl FnOnce(&EffectConstruction<R, E>, Arc<D>) -> Result<Router<E, R>, EndpointError>,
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
        let group = WorkflowGroup::new(&self.storage, route.0, route.1, input, workflow, render)?
            .with_guard(&self.storage, guard)?;
        if let Some(kind) = kind {
            self.group(kind, group)
        } else {
            let router = group.build(&self.storage, self.identity.clone())?;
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
