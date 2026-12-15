//! Endpoint descriptions, registration metadata and owned middleware continuations.

use crate::prepared_request_storage::{Loan, Vacancy};
use crate::{BodyOutcome, HasRequest, Reply, Request, ResourceValidators, ServerError};
use crate::{
    effect_die, effect_fail, effect_from_result, effect_future, effect_resource, effect_sync,
};
use effect::memory::MemoryError;
use effect::{Effect, Exit, PrimaryOutcomeRef, Release, Scope, effect, service};
use std::future::Future;
use std::sync::{Arc, Mutex};

/// One-shot native callback, evaluated by the original interpreter/context without Clone payload bounds.
pub fn native_once<A, E, R, F>(
    factory: impl FnOnce(Arc<R>, effect::NativeContext) -> F + Send + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Future<Output = Exit<A, E>> + Send + 'static,
{
    let factory = Mutex::new(Some(factory));
    effect_future! {
        exit_with_context; body: move |env, context| {
        let factory = factory
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        async move {
            match factory {
                Some(factory) => factory(env, context).await,
                None => Exit::Die(effect::Defect::new(
                    "native HTTP operation already consumed",
                )),
            }
        }
    }, }
}
/// One-shot result effect framed in `storage` when present, or ordinary construction otherwise.
pub fn from_result_in<A, E, R>(
    storage: Option<&effect::EffectConstruction<R, E>>,
    result: Result<A, E>,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    if let Some(storage) = storage {
        crate::effect_from_result! { once; storage: storage, result: result, }
    } else {
        crate::effect_from_result! { once; result: result, }
    }
}
/// Internal invoker adapter shared by [`native_once_in`] and [`native_once_in_args`] so
/// layout measurement observes the exact `Future` and recipe types executed at runtime.
trait NativeOnceInvoke<R, F>: Send + 'static {
    fn invoke(self, env: Arc<R>, context: effect::NativeContext) -> F;
}

struct OnceFn<Factory>(Factory);

impl<R, F, Factory> NativeOnceInvoke<R, F> for OnceFn<Factory>
where
    Factory: FnOnce(Arc<R>, effect::NativeContext) -> F + Send + 'static,
{
    fn invoke(self, env: Arc<R>, context: effect::NativeContext) -> F {
        (self.0)(env, context)
    }
}

struct OnceArgs<Arg, F, R> {
    args: Arg,
    call: fn(Arg, Arc<R>, effect::NativeContext) -> F,
}

impl<Arg, F, R> NativeOnceInvoke<R, F> for OnceArgs<Arg, F, R>
where
    Arg: Send + 'static,
    F: 'static,
    R: 'static,
{
    fn invoke(self, env: Arc<R>, context: effect::NativeContext) -> F {
        (self.call)(self.args, env, context)
    }
}

/// Concrete state machine for one-shot native futures so `Start` captures and `Running(F)`
/// share enum storage rather than doubling stack/frame size across an `async move` block.
#[allow(clippy::large_enum_variant)]
enum NativeOnceFuture<I, F, R> {
    Start {
        invoker: I,
        env: Arc<R>,
        context: effect::NativeContext,
    },
    Running(F),
    Consumed,
}

impl<A, E, R, I, F> Future for NativeOnceFuture<I, F, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    I: NativeOnceInvoke<R, F>,
    F: Future<Output = Exit<A, E>> + Send + 'static,
{
    type Output = Exit<A, E>;

    fn poll(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        // SAFETY: `Running(F)` is structurally pinned and never moved once entered;
        // `Start` and `Consumed` contain no pinned state.
        let this = unsafe { self.get_unchecked_mut() };
        loop {
            match this {
                Self::Start { .. } => {
                    if let Self::Start {
                        invoker,
                        env,
                        context,
                    } = std::mem::replace(this, Self::Consumed)
                    {
                        *this = Self::Running(invoker.invoke(env, context));
                    }
                }
                Self::Running(future) => {
                    // SAFETY: `future` stays pinned in place inside `Self::Running` until ready.
                    let pinned = unsafe { std::pin::Pin::new_unchecked(future) };
                    let ready = std::task::ready!(pinned.poll(cx));
                    *this = Self::Consumed;
                    return std::task::Poll::Ready(ready);
                }
                Self::Consumed => {
                    return std::task::Poll::Ready(Exit::Die(effect::Defect::new(
                        "native HTTP operation already consumed",
                    )));
                }
            }
        }
    }
}

/// One-shot native callback framed in `storage` when present, or ordinary construction otherwise.
pub fn native_once_in<A, E, R, F>(
    storage: Option<&effect::EffectConstruction<R, E>>,
    factory: impl FnOnce(Arc<R>, effect::NativeContext) -> F + Send + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Future<Output = Exit<A, E>> + Send + 'static,
{
    let Some(storage) = storage else {
        return native_once(factory);
    };
    let factory = Mutex::new(Some(OnceFn(factory)));
    effect_future! {
        exit_with_context;
        storage: storage,
        body: move |env, context| {
            let invoker = factory
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            invoker.map_or_else(
                || NativeOnceFuture::Consumed,
                |invoker| NativeOnceFuture::Start {
                    invoker,
                    env,
                    context,
                },
            )
        },
    }
}

/// One-shot native callback accepting an explicit `args` bundle and concrete function pointer,
/// matching [`native_once_in_args_layouts`] bit-for-bit in both recipe and work-frame storage.
pub fn native_once_in_args<A, E, R, Arg, F>(
    storage: Option<&effect::EffectConstruction<R, E>>,
    args: Arg,
    call: fn(Arg, Arc<R>, effect::NativeContext) -> F,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    Arg: Send + 'static,
    F: Future<Output = Exit<A, E>> + Send + 'static,
{
    let Some(storage) = storage else {
        return native_once(move |env, context| call(args, env, context));
    };
    let slot = Mutex::new(Some(OnceArgs { args, call }));
    effect_future! {
        exit_with_context;
        storage: storage,
        body: move |env, context| {
            let invoker = slot
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            invoker.map_or_else(
                || NativeOnceFuture::Consumed,
                |invoker| NativeOnceFuture::Start {
                    invoker,
                    env,
                    context,
                },
            )
        },
    }
}

/// Exact `(recipe_layout, [pending_work_layout, completion_work_layout])` required by
/// [`native_once_in_args`] for `call`.
#[must_use]
pub fn native_once_in_args_layouts<A, E, R, Arg, F>(
    _: fn(Arg, Arc<R>, effect::NativeContext) -> F,
) -> (std::alloc::Layout, [std::alloc::Layout; 2])
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    Arg: Send + 'static,
    F: Future<Output = Exit<A, E>> + Send + 'static,
{
    #[allow(clippy::empty_loop)]
    const fn witness<A, E, R, Arg, F>(
        _: Arc<R>,
        _: effect::NativeContext,
    ) -> NativeOnceFuture<OnceArgs<Arg, F, R>, F, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        Arg: Send + 'static,
        F: Future<Output = Exit<A, E>> + Send + 'static,
    {
        loop {}
    }
    let recipe = std::alloc::Layout::new::<(
        Mutex<Option<OnceArgs<Arg, F, R>>>,
        fn(effect::memory::MemoryError) -> E,
    )>();
    let work: [std::alloc::Layout; 2] = Effect::<A, E, R>::stored_exit_future_with_context_layouts(
        &(witness::<A, E, R, Arg, F>
            as fn(Arc<R>, effect::NativeContext) -> NativeOnceFuture<OnceArgs<Arg, F, R>, F, R>),
    )
    .into();
    (recipe, work)
}
/// The awaited middleware continuation owns its reply/body delivery and scope lifetime.
pub type Continuation<E, R> = Arc<dyn Fn() -> Effect<(), E, R> + Send + Sync>;
/// Request execution middleware over one owned continuation, not a detached native callback.
pub type Middleware<E, R> =
    Arc<dyn Fn(Request, Continuation<E, R>) -> Effect<(), E, R> + Send + Sync>;

type PreparedMiddleware<E, R> =
    Arc<dyn Fn(Request, PreparedNext<E, R>) -> Effect<(), E, R> + Send + Sync>;

enum PipelineStage<E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(Middleware<E, R>),
    Prepared(PreparedMiddleware<E, R>),
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for PipelineStage<E, R> {
    fn clone(&self) -> Self {
        match self {
            Self::Ordinary(stage) => Self::Ordinary(stage.clone()),
            Self::Prepared(stage) => Self::Prepared(stage.clone()),
        }
    }
}

/// Prepared pipeline invocation state retaining stage descriptions and request ownership.
pub struct PipelineRun<E: Send + 'static, R: Send + Sync + 'static> {
    request: Request,
    reply: Effect<(), E, R>,
    outer: Pipeline<E, R>,
    inner: Pipeline<E, R>,
}

/// Awaited continuation over one admitted middleware run.
/// A cloned cursor keeps the request and terminal Effect alive until its last owner drops.
#[must_use]
pub struct PreparedNext<E: Send + 'static, R: Send + Sync + 'static> {
    run: Loan<PipelineRun<E, R>>,
    index: usize,
}
impl<E: Send + 'static, R: Send + Sync + 'static> PreparedNext<E, R> {
    /// Retain the admitted request and continuation before another invocation.
    ///
    /// # Errors
    ///
    /// Returns the checked admitted-run ownership refusal. The original request,
    /// continuation and terminal effect remain owned by the existing cursor.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            run: self.run.try_clone()?,
            index: self.index,
        })
    }
    /// Invoke the next stage or clone the terminal Effect at the end.
    /// Repeating this call starts at the same stage.
    pub fn invoke(&self) -> Effect<(), E, R> {
        let outer = self.run.outer.stages();
        let stage = if self.index < outer.len() {
            outer.get(self.index)
        } else {
            self.run.inner.stages().get(self.index - outer.len())
        };
        let Some(stage) = stage else {
            return self.run.reply.clone();
        };
        let next = Self {
            run: match self.run.try_clone() {
                Ok(run) => run,
                Err(error) => return effect_die! { defect: effect::Defect::from(error), },
            },
            index: self.index + 1,
        };
        let request = match self.run.request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect_die! { defect: effect::Defect::from(error), },
        };
        match stage {
            PipelineStage::Prepared(stage) => stage(request, next),
            PipelineStage::Ordinary(stage) => stage(request, Arc::new(move || next.invoke())),
        }
    }
}

/// Typed endpoint ending in one completed reply. Construction is inert and reusable.
pub struct Endpoint<E: Send + 'static, R: Send + Sync + 'static> {
    /// Callback binds endpoint resources directly into the enclosing request scope.
    pub(crate) body: Arc<EndpointBody<E, R>>,
    /// Direct unscoped effect preserved for `Endpoint::from_effect` fast dispatch.
    pub(crate) direct_effect: Option<Effect<Reply<E, R>, E, R>>,
    /// Outer-to-inner stages applied around full body delivery, not Reply construction.
    pub(crate) pipeline: Pipeline<E, R>,
    /// Scoped expected-error handler; failure never recursively invokes itself.
    pub(crate) on_error: Option<Arc<ErrorRenderer<E, R>>>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for Endpoint<E, R> {
    /// Share reusable descriptions without cloning request values or errors.
    fn clone(&self) -> Self {
        Self {
            body: self.body.clone(),
            direct_effect: self.direct_effect.clone(),
            pipeline: self.pipeline.clone(),
            on_error: self.on_error.clone(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Endpoint<E, R> {
    /// Lift an extracted typed Effect; ownership inside that Effect remains explicit.
    #[must_use]
    pub fn from_effect(effect: Effect<Reply<E, R>, E, R>) -> Self {
        let direct = effect.clone();
        Self {
            body: Arc::new(move |_| effect.clone()),
            direct_effect: Some(direct),
            pipeline: Pipeline::new(),
            on_error: None,
        }
    }
    /// Generated inline body retains Effect/resource binds under the request's scope.
    #[doc(hidden)]
    pub fn from_body<F>(
        factory: impl Fn(effect::__private::MacroContext<E, R>) -> F + Send + Sync + 'static,
    ) -> Self
    where
        F: Future<Output = Result<Reply<E, R>, Exit<Reply<E, R>, E>>> + Send + 'static,
    {
        let body = effect::__private::ScopedBody::from_body(factory);
        Self {
            body: Arc::new(move |scope| body.evaluate(scope)),
            direct_effect: None,
            pipeline: Pipeline::new(),
            on_error: None,
        }
    }
    /// Report whether this endpoint is an unscoped direct `Effect` with no endpoint middleware.
    pub(crate) fn is_direct_unpiped(&self) -> bool {
        self.direct_effect.is_some() && self.pipeline.is_empty()
    }
    /// Install middleware around this endpoint's complete awaited body lifecycle.
    #[must_use]
    pub fn pipe_through(mut self, pipeline: Pipeline<E, R>) -> Self {
        self.pipeline = pipeline.append(self.pipeline);
        self
    }
    /// Scope one expected-error renderer. Defects, interruption and cleanup remain distinct.
    #[must_use]
    pub fn on_error(
        mut self,
        handler: impl Fn(E) -> Effect<Reply<E, R>, E, R> + Send + Sync + 'static,
    ) -> Self {
        self.on_error = Some(Arc::new(handler));
        self
    }
    /// Await current validators and check mutation preconditions before application writes.
    /// Short-circuit replies retain validators; only Proceed evaluates the original scoped body.
    #[must_use]
    pub fn preconditions(
        self,
        validators: impl Fn(Request) -> Effect<ResourceValidators, E, R> + Send + Sync + 'static,
        map: impl Fn(ServerError) -> E + Send + Sync + 'static,
    ) -> Self
    where
        R: HasRequest,
    {
        let body = self.body.clone();
        let validators = Arc::new(validators);
        let map = Arc::new(map);
        let checked = Arc::new(move |scope: Scope<E>| {
            let body = body.clone();
            let validators = validators.clone();
            let map = map.clone();
            effect! {
                let body = body.clone();
                let scope = scope.try_clone();
                let map = map.clone();
                let validators = validators.clone();
                let scope = effect_from_result! { once; result: scope.map_err(|error| map(ServerError::Memory(error))), }?;
                let request = service! { env |env: &R| { env.request().try_clone() }, }?;
                let request = effect_from_result! {once; result: request.map_err(|error| map(ServerError::Memory(error))),}?;
                let validator_request = effect_from_result! {once; result: request.try_clone().map_err(|error| map(ServerError::Memory(error))),}?;
                let current = validators(validator_request)?;
                let decision = effect_from_result! { once; result: current.evaluate(&request).map_err(|error| map(error)), }?;
                let reply = match decision {
                    crate::ConditionalOutcome::Proceed => body(scope),
                    crate::ConditionalOutcome::NotModified => effect_sync! { once; body: move || {
                        let mut reply = Reply::empty();
                        reply.status = http::StatusCode::NOT_MODIFIED;
                        current.write(&mut reply.headers);
                        reply
                    }, },
                    crate::ConditionalOutcome::PreconditionFailed => effect_sync! { once; body: move || {
                        let mut reply = Reply::empty();
                        reply.status = http::StatusCode::PRECONDITION_FAILED;
                        current.write(&mut reply.headers);
                        reply
                    }, },
                }?;
                reply
            }
        });
        Self {
            body: checked,
            direct_effect: None,
            pipeline: self.pipeline,
            on_error: self.on_error,
        }
    }
}
/// Ordered full-request middleware descriptions. Fn callbacks preserve reusable construction.
pub struct Pipeline<E: Send + 'static, R: Send + Sync + 'static> {
    /// Declaration order is preserved and later stages are awaited continuations.
    stages: Option<Arc<Vec<PipelineStage<E, R>>>>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for Pipeline<E, R> {
    /// Share stage descriptions, never active request scopes.
    fn clone(&self) -> Self {
        Self {
            stages: self.stages.clone(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Default for Pipeline<E, R> {
    /// Empty middleware preserves the continuation exactly.
    fn default() -> Self {
        Self::new()
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Pipeline<E, R> {
    /// Create an inert ordered pipeline.
    #[must_use]
    pub const fn new() -> Self {
        Self { stages: None }
    }
    /// Report whether no middleware stages are installed in this pipeline.
    pub(crate) fn is_empty(&self) -> bool {
        self.stages.as_deref().is_none_or(Vec::is_empty)
    }
    /// Append extracted middleware whose continuation must remain owned and awaited.
    #[must_use]
    pub fn stage(
        mut self,
        stage: impl Fn(Request, Continuation<E, R>) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Self {
        let stages = self.stages.get_or_insert_with(|| Arc::new(Vec::new()));
        Arc::make_mut(stages).push(PipelineStage::Ordinary(Arc::new(stage)));
        self
    }
    /// Add middleware that uses the request's prepared continuation storage.
    /// Run it on a prepared host with inner request controls.
    #[must_use]
    pub fn prepared_stage(
        mut self,
        stage: impl Fn(Request, PreparedNext<E, R>) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Self {
        let stages = self.stages.get_or_insert_with(|| Arc::new(Vec::new()));
        Arc::make_mut(stages).push(PipelineStage::Prepared(Arc::new(stage)));
        self
    }
    /// Run an Effect before the entire downstream body program.
    #[must_use]
    pub fn before(
        self,
        action: impl Fn(Request) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Self {
        let action = Arc::new(action);
        self.stage(move |request, next| {
            let before = action(request);
            effect! {
                let next = next.clone();
                before.clone()?;
                next()?
            }
        })
    }
    /// Run an Effect after downstream delivery succeeds, before the enclosing scope finalizes.
    #[must_use]
    pub fn after(
        self,
        action: impl Fn(Request) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Self {
        let action = Arc::new(action);
        self.stage(move |request, next| {
            let action = action.clone();
            let delivery = next();
            effect! {
                let action = action.clone();
                let delivery = delivery.clone();
                let request = request.try_clone();
                let request = match request {
                    Ok(request) => effect_sync! {once;body:move || request,},
                    Err(error) => effect_die! {defect:effect::Defect::from(error),},
                }?;
                delivery?;
                action(request)?
            }
        })
    }
    /// Short-circuit with a typed expected failure before awaiting downstream work.
    #[must_use]
    pub fn guard(
        self,
        predicate: impl Fn(Request) -> Effect<bool, E, R> + Send + Sync + 'static,
        rejected: impl Fn() -> E + Send + Sync + 'static,
    ) -> Self {
        let predicate = Arc::new(predicate);
        let rejected = Arc::new(rejected);
        self.stage(move |request, next| {
            let test = predicate(request);
            let rejected = Arc::clone(&rejected);
            effect! {
                let rejected = rejected.clone();
                let next = next.clone();
                let allowed = test.clone()?;
                if allowed {
                    next()?
                } else {
                    effect_fail! { error: rejected(), }?
                }
            }
        })
    }
    /// Observe the original full-delivery outcome, retaining release failures in core order.
    #[must_use]
    pub fn on_exit(
        self,
        release: impl for<'a> Fn(Request, PrimaryOutcomeRef<'a, E>) -> Release<E, R>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        let release = Arc::new(release);
        self.stage(move |request, next| {
            let release = release.clone();
            effect! {
                let release = release.clone();
                let next = next.clone();
                let request = request.try_clone();
                let request = match request {
                    Ok(request) => effect_sync! {once;body:move || request,},
                    Err(error) => effect_die! {defect:effect::Defect::from(error),},
                }?;
                let request = effect::memory::MetadataLock::new(Some(request));
                effect_resource! {
                    ensuring_release;
                    program: next(),
                    release: move |outcome| request.with(Option::take).map_or_else(
                        || Release::from_effect(effect_die! { defect: effect::Defect::from(effect::LibraryDefect::ResourceReleasedTwice), }),
                        |request| release(request, outcome),
                    ),
                }?
            }
        })
    }
    /// Deliberate early response invokes the native reply continuation installed by the request boundary.
    #[must_use]
    pub fn respond(
        self,
        reply: impl Fn(Request) -> Effect<Reply<E, R>, E, R> + Send + Sync + 'static,
    ) -> Self
    where
        R: HasRequest,
    {
        let reply = Arc::new(reply);
        self.stage(move |request, _| {
            let reply = reply.clone();
            let request_for_reply = match request.try_clone() { Ok(request) => request, Err(error) => return effect_die! { defect: effect::Defect::from(error), } };
            effect! {
                bind;
                program: service! { env: move |_: &R| {
                    request.with_extensions(|extensions| {
                        extensions.get::<WeakReplyContinuation<E, R>>().and_then(WeakReplyContinuation::upgrade)
                    })
                }, },
                body: move |continuation| if let Some(continuation) = continuation {
                    let request = match request_for_reply.try_clone() {
                        Ok(request) => request,
                        Err(error) => return effect_die! { defect: effect::Defect::from(error), },
                    };
                    effect! {
                        bind;
                        program: reply(request),
                        body: move |reply| continuation.invoke(reply),
                    }
                } else { effect_die! { defect: effect::Defect::new(
                    "response continuation unavailable outside request boundary",
                ), } },
            }
        })
    }
    /// Add staged response metadata through the request's explicit response-field owner.
    #[must_use]
    pub fn set_header(self, name: http::HeaderName, value: http::HeaderValue) -> Self {
        let applied: Effect<(), E, R> = effect_sync! { body: || (), };
        let refused: Effect<(), E, R> = effect_die! {
            defect: effect::Defect::static_message("response header fields capacity exhausted"),
        };
        self.before(move |request| {
            let name = name.clone();
            let value = value.clone();
            let applied = applied.clone();
            let refused = refused.clone();
            effect! { defer; body: move || {
                let refused_header = request.with_extensions(|extensions| {
                    extensions.get::<ResponseHeaders>().is_some_and(|headers| {
                        headers
                            .0
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .try_insert(name.clone(), value.clone())
                            .is_err()
                    })
                });
                if refused_header {
                    refused.clone()
                } else {
                    applied.clone()
                }
            }, }
        })
    }
    /// Compose child stages inside these stages, preserving declaration/nesting order.
    #[must_use]
    pub fn append(mut self, child: Self) -> Self {
        if let Some(child) = child.stages {
            if let Some(stages) = &mut self.stages {
                Arc::make_mut(stages).extend(child.iter().cloned());
            } else {
                self.stages = Some(child);
            }
        }
        self
    }
    fn stages(&self) -> &[PipelineStage<E, R>] {
        self.stages.as_deref().map_or_default(Vec::as_slice)
    }
    /// Apply the middleware nesting exactly once around an owned awaited continuation.
    pub(crate) fn apply(
        &self,
        inner: &Self,
        request: Request,
        reply: Effect<(), E, R>,
        prepared: Option<Vacancy<PipelineRun<E, R>>>,
    ) -> Result<Effect<(), E, R>, MemoryError> {
        let outer = self.stages();
        let inner_stages = inner.stages();
        if outer.is_empty() && inner_stages.is_empty() {
            return Ok(reply);
        }
        let stages = outer.iter().chain(inner_stages.iter());
        if stages
            .clone()
            .any(|stage| matches!(stage, PipelineStage::Prepared(_)))
        {
            let prepared = prepared.ok_or(MemoryError::UnsupportedRunContract)?;
            let run = prepared
                .publish(PipelineRun {
                    request,
                    reply,
                    outer: self.clone(),
                    inner: inner.clone(),
                })
                .map_err(|_| MemoryError::ConstructionUnbound)?;
            return Ok(PreparedNext { run, index: 0 }.invoke());
        }
        drop(prepared);
        let mut next: Continuation<E, R> = Arc::new(move || reply.clone());
        for stage in stages.rev() {
            let PipelineStage::Ordinary(stage) = stage else {
                return Err(MemoryError::UnsupportedRunContract);
            };
            let stage = stage.clone();
            let request = request.try_clone()?;
            let inner = next;
            next = Arc::new(move || match request.try_clone() {
                Ok(request) => stage(request, inner.clone()),
                Err(error) => effect_die! { defect: effect::Defect::from(error), },
            });
        }
        Ok(next())
    }
}
/// Native response-field owner shared by outer wrappers and short circuits.
#[derive(Clone, Default)]
pub struct ResponseHeaders(
    /// Shared mutable native header map applied at the response boundary.
    pub Arc<Mutex<http::HeaderMap>>,
);
/// A request-local continuation consuming one reply. It grants no authority beyond response ownership.
pub enum ReplyContinuation<E: Send + 'static, R: Send + Sync + 'static> {
    /// Ordinary shared callback ownership.
    Ordinary(
        /// Shared consumer invoked with the owned reply.
        Arc<ReplyConsumer<E, R>>,
    ),
    /// Prepared inner-run continuation ownership.
    Prepared(
        /// Prepared continuation retaining its request-local reply consumer.
        crate::prepared_request_control::PreparedReplyContinuation<E, R>,
    ),
}
/// The request may outlive its boundary; this handle must not retain the
/// callback that itself owns a clone of that request.
pub enum WeakReplyContinuation<E: Send + 'static, R: Send + Sync + 'static> {
    /// Ordinary shared callback ownership.
    Ordinary(
        /// Weak callback reference that does not reserve another strong owner.
        std::sync::Weak<ReplyConsumer<E, R>>,
    ),
    /// Prepared inner-run continuation ownership.
    Prepared(
        /// Weak reference to the prepared request continuation.
        crate::prepared_request_control::WeakPreparedReplyContinuation<E, R>,
    ),
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for WeakReplyContinuation<E, R> {
    fn clone(&self) -> Self {
        match self {
            Self::Ordinary(value) => Self::Ordinary(value.clone()),
            Self::Prepared(value) => Self::Prepared(value.clone()),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for ReplyContinuation<E, R> {
    /// Share native continuation without copying its reply payload.
    fn clone(&self) -> Self {
        match self {
            Self::Ordinary(value) => Self::Ordinary(value.clone()),
            Self::Prepared(value) => Self::Prepared(value.clone()),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> ReplyContinuation<E, R> {
    pub(crate) fn downgrade(&self) -> WeakReplyContinuation<E, R> {
        match self {
            Self::Ordinary(value) => WeakReplyContinuation::Ordinary(Arc::downgrade(value)),
            Self::Prepared(value) => WeakReplyContinuation::Prepared(value.downgrade()),
        }
    }
    pub(crate) fn invoke(&self, reply: Reply<E, R>) -> Effect<(), E, R> {
        match self {
            Self::Ordinary(value) => value(reply),
            Self::Prepared(value) => match value.delivery() {
                Ok(Some(delivery)) => delivery.invoke(reply),
                Err(error) => effect_die! { defect: effect::Defect::from(error), },
                Ok(None) => native_once(move |_, _| async move {
                    effect::Exit::Die(effect::Defect::new(
                        "response continuation unavailable outside request boundary",
                    ))
                }),
            },
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> WeakReplyContinuation<E, R> {
    fn upgrade(&self) -> Option<ReplyContinuation<E, R>> {
        match self {
            Self::Ordinary(value) => value.upgrade().map(ReplyContinuation::Ordinary),
            Self::Prepared(value) => value.upgrade().map(ReplyContinuation::Prepared),
        }
    }
}
/// Registration-time metadata remains distinct from an endpoint's per-request execution.
#[derive(Clone, Default)]
pub struct Registration {
    /// Stable optional endpoint name used by native metadata and reverse links.
    pub name: Option<Arc<str>>,
    /// Safe classification tags selected by the application.
    pub tags: Vec<Arc<str>>,
    /// Human-readable endpoint summary.
    pub summary: Option<Arc<str>>,
    /// Human-readable endpoint description.
    pub description: Option<Arc<str>>,
    /// Native structured request content types accepted by the endpoint.
    pub accepts: Vec<http::HeaderValue>,
    /// Native response representation types advertised at registration time.
    pub produces: Vec<http::HeaderValue>,
    /// Native allowed hosts; actual matching uses the request host policy.
    pub hosts: Vec<http::HeaderValue>,
    /// Explicit application-owned authorization metadata, interpreted by selected policy.
    pub authorization: Option<Arc<str>>,
    /// Explicit anonymous selection, never a substitute for trusted authentication.
    pub allow_anonymous: bool,
    /// Native application metadata hooks retained by the registration description.
    pub extensions: http::Extensions,
}
/// A completed endpoint with registration-time metadata/policy/filter configuration.
pub struct Registered<E: Send + 'static, R: Send + Sync + 'static> {
    /// Request program never evaluates while registration metadata is constructed.
    pub endpoint: Endpoint<E, R>,
    /// Native registration metadata applied before serving.
    pub metadata: Registration,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Registered<E, R> {
    /// Pair an inert endpoint and checked registration metadata.
    #[must_use]
    pub const fn new(endpoint: Endpoint<E, R>, metadata: Registration) -> Self {
        Self { endpoint, metadata }
    }
    /// Apply an extracted native metadata configuration callback before mounting.
    #[must_use]
    pub fn configure(mut self, configure: impl FnOnce(&mut Registration)) -> Self {
        configure(&mut self.metadata);
        self
    }
    /// Add a scoped pipeline/filter before request execution.
    #[must_use]
    pub fn pipe_through(mut self, pipeline: Pipeline<E, R>) -> Self {
        self.endpoint = self.endpoint.pipe_through(pipeline);
        self
    }
}
/// Completion observation retains native commitment state and the final typed request exit.
pub struct RequestCompletion<E> {
    /// Full application and cleanup outcome, moved once into the host's terminal observer.
    pub exit: Exit<(), E>,
    /// Native delivery outcome recorded before the scope's finalizers were joined.
    pub body: BodyOutcome,
    /// Whether response headers were committed to the native service.
    pub committed: bool,
}

/// Deferred endpoint body under the existing request scope.
pub type EndpointBody<E, R> = dyn Fn(Scope<E>) -> Effect<Reply<E, R>, E, R> + Send + Sync;

/// Typed endpoint failure renderer.
type ErrorRenderer<E, R> = dyn Fn(E) -> Effect<Reply<E, R>, E, R> + Send + Sync;

/// Continuation consuming an owned reply once per invocation.
type ReplyConsumer<E, R> = dyn Fn(Reply<E, R>) -> Effect<(), E, R> + Send + Sync;
