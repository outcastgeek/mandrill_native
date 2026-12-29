//! Provider-neutral access to an existing Effect execution from native adapters.

use crate::internal::runtime::{self, Context};
use crate::{Cancellation, Defect, Effect, Exit, HasCancellation, TraceContext};
use futures_util::FutureExt;
use std::future::Future;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;

/// Opaque context of one running Effect, retaining its cancellation and trace state.
///
/// Only a running Effect can supply this handle. It grants no SQL, request, grant,
/// or resource authority and cannot manufacture a new runtime. Native adapters
/// retain their own owners while awaiting nested programs through [`Self::run`].
pub struct NativeContext {
    /// Interpreter state shared with the enclosing native operation.
    pub(crate) context: Result<Context, crate::memory::MemoryError>,
}

impl Clone for NativeContext {
    fn clone(&self) -> Self {
        Self {
            context: self.admitted().and_then(Context::try_capture),
        }
    }
}
impl NativeContext {
    pub(crate) const fn from_context(context: Context) -> Self {
        Self {
            context: Ok(context),
        }
    }
    pub(crate) fn admitted(&self) -> Result<&Context, crate::memory::MemoryError> {
        self.context.as_ref().map_err(|error| *error)
    }
    pub(crate) fn into_admitted(self) -> Result<Context, crate::memory::MemoryError> {
        self.context
    }
    /// Retain a fully admitted native handle before a provider accepts work.
    ///
    /// # Errors
    /// Returns the stored admission refusal, or a memory error if capturing cancellation, trace, instrumentation or origin ownership fails.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        self.admitted()?.try_capture().map(Self::from_context)
    }
}

/// Explicit scope rows and interpreter frames retained from caller storage.
pub struct PreparedScopedExecution<E: Send + 'static> {
    pub(crate) scopes: crate::PreparedScopePool<E>,
    pub(crate) frames: crate::memory::RunFrames,
}
impl<E: Send + 'static> PreparedScopedExecution<E> {
    pub(crate) fn reserve_panic(
        &self,
    ) -> Result<Option<crate::PreparedPanicReservation>, crate::memory::MemoryError> {
        self.scopes.reserve_panic()
    }

    pub(crate) fn cleanup_config(
        &self,
    ) -> Result<&crate::PreparedCleanupConfig<E>, crate::memory::MemoryError> {
        self.scopes.cleanup_config()
    }
    ///
    /// # Errors
    /// Returns a memory error if retaining the supplied scope or interpreter-frame storage fails.
    pub fn try_new(
        scopes: &crate::PreparedScopePool<E>,
        frames: &crate::memory::RunFrames,
    ) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            scopes: scopes.try_clone()?,
            frames: frames.try_clone()?,
        })
    }
    ///
    /// # Errors
    /// Returns a memory error if retaining the scope or interpreter-frame storage fails.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            scopes: self.scopes.try_clone()?,
            frames: self.frames.try_clone()?,
        })
    }
}

/// Affine ownership of the future, output, entry and instrumentation frames
/// for one contextual nested future. Dropping it unused returns the frames.
#[must_use = "dropping the reservation returns its unused frames"]
pub struct PreparedContextualFutureReservation<I, R, F, A, E>
where
    I: Send + 'static,
    R: Send + Sync + 'static,
    F: Future<Output = Exit<A, E>> + Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
{
    origin: Context,
    frames: crate::internal::runtime_storage::FutureReservation<F, A, E>,
    nested: runtime::PreparedNestedReservation<A, E>,
    instrumentation: crate::internal::runtime_storage::InstrumentationReservation<A, E>,
    entry: crate::memory::FrameReservation<'static, PreparedContextualEntry<I, R, F, A, E>>,
}

/// Exact physical frame layouts retained by a contextual future reservation.
#[derive(Clone, Copy, Debug)]
pub struct PreparedContextualFutureLayouts {
    /// Pinned future frame.
    pub pending: std::alloc::Layout,
    /// Future completion transition frame.
    pub completion: std::alloc::Layout,
    /// Nested interpreter outcome frame.
    pub output: std::alloc::Layout,
    /// Nested interpreter terminal store frame.
    pub store: std::alloc::Layout,
    /// Typed operation entry frame.
    pub entry: std::alloc::Layout,
    /// Entry and restore instrumentation frame layouts.
    pub instrumentation: crate::memory::PreparedContextualDemand,
}

struct PreparedContextualEntry<I, R, F, A: Send + 'static, E: Send + 'static>
where
    I: Send + 'static,
    R: Send + Sync + 'static,
    F: Future<Output = Exit<A, E>> + Send + 'static,
{
    input: I,
    environment: Arc<R>,
    context: Context,
    finish: runtime::Finish<A, E>,
    frames: crate::internal::runtime_storage::FutureReservation<F, A, E>,
    factory: fn(I, Arc<R>, NativeContext) -> F,
}

impl<I, R, F, A, E> crate::internal::runtime_storage::Consume<(), runtime::Step>
    for PreparedContextualEntry<I, R, F, A, E>
where
    I: Send + 'static,
    R: Send + Sync + 'static,
    F: Future<Output = Exit<A, E>> + Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
{
    fn consume(self, (): ()) -> runtime::Step {
        let Self {
            input,
            environment,
            context,
            finish,
            frames,
            factory,
        } = self;
        if !runtime::begin_operation(&context) {
            return frames.complete(Exit::Interrupted, finish);
        }
        frames.start(
            || factory(input, environment, NativeContext::from_context(context)),
            finish,
        )
    }
}

impl<I, R, F, A, E> PreparedContextualFutureReservation<I, R, F, A, E>
where
    I: Send + 'static,
    R: Send + Sync + 'static,
    F: Future<Output = Exit<A, E>> + Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
{
    /// Exact layouts of the reserved frames; transitive pointees and the
    /// surrounding interpreter remain separate.
    #[must_use]
    pub const fn layouts() -> PreparedContextualFutureLayouts {
        let (pending, completion) =
            crate::internal::runtime_storage::FutureReservation::<F, A, E>::layouts();
        let (output, store) = runtime::PreparedNestedReservation::<A, E>::layouts();
        PreparedContextualFutureLayouts {
            pending,
            completion,
            output,
            store,
            entry: std::alloc::Layout::new::<PreparedContextualEntry<I, R, F, A, E>>(),
            instrumentation:
                crate::internal::runtime_storage::InstrumentationReservation::<A, E>::layouts(),
        }
    }

    /// Consume the reservation on its original context using the existing
    /// nested interpreter, preserving its full Exit and publication behavior.
    pub async fn run(
        self,
        input: I,
        env: Arc<R>,
        factory: fn(I, Arc<R>, NativeContext) -> F,
    ) -> Exit<A, E> {
        let context = self.origin;
        let captures = (|| {
            Ok::<_, crate::memory::MemoryError>((
                context.try_capture()?,
                context.try_capture()?,
                context.try_capture()?,
            ))
        })();
        let (finish_context, entry_context, tag_context) = match captures {
            Ok(captures) => captures,
            Err(error) => return Exit::Die(Defect::from(error)),
        };
        let frames = self.frames;
        let instrumentation = self.instrumentation;
        let entry = self.entry;
        runtime::evaluate_context_reserved(&context, self.nested, move |finish| {
            let (finish, tag) = instrumentation.finish(finish, finish_context);
            let step = runtime::Step::More(crate::internal::runtime_storage::Once::prepared(
                entry,
                PreparedContextualEntry {
                    input,
                    environment: env,
                    context: entry_context,
                    finish,
                    frames,
                    factory,
                },
            ));
            runtime::instrument_step_reserved(step, tag_context, tag)
        })
        .await
    }
}

impl NativeContext {
    /// Claim the actual frames from this context before constructing the
    /// future. Missing or insufficient selected storage returns its typed cause.
    ///
    /// # Errors
    /// Returns a memory error if the context capture is refused, selected runtime storage is missing, or the required future/entry/instrumentation frames cannot be reserved.
    pub fn reserve_prepared_exit_future<I, R, F, A, E>(
        &self,
    ) -> Result<PreparedContextualFutureReservation<I, R, F, A, E>, crate::memory::MemoryError>
    where
        I: Send + 'static,
        R: Send + Sync + 'static,
        F: Future<Output = Exit<A, E>> + Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
    {
        let origin = self.admitted()?.try_capture()?;
        let pool = origin
            .frames()
            .ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
        let frames = crate::internal::runtime_storage::FutureReservation::reserve(pool)?;
        let nested = runtime::PreparedNestedReservation::reserve(pool)?;
        let instrumentation =
            crate::internal::runtime_storage::InstrumentationReservation::reserve(pool)?;
        let entry = pool.reserve()?;
        Ok(PreparedContextualFutureReservation {
            origin,
            frames,
            nested,
            instrumentation,
            entry,
        })
    }
    /// Borrow the cooperative cancellation token of this execution.
    /// Dropping a future does not acknowledge native rollback or resource release.
    ///
    /// # Errors
    /// Returns the context's stored admission refusal instead of exposing a cancellation token from a rejected capture.
    pub fn cancellation(&self) -> Result<&Cancellation, crate::memory::MemoryError> {
        Ok(&self.admitted()?.cancellation)
    }

    /// Bind caller-provisioned native child storage to this execution's token.
    /// No storage selection returns None; refusal of selected storage is typed.
    ///
    /// # Errors
    /// Returns the context's stored admission refusal or the selected child-storage retention/admission error.
    pub fn cancellation_children(
        &self,
    ) -> Result<Option<crate::PreparedCancellationTree>, crate::memory::MemoryError> {
        self.admitted()?.cancellation_children()
    }

    /// Protected finalization does not observe cooperative parent cancellation.
    pub(crate) fn cancellation_is_masked(&self) -> Result<bool, crate::memory::MemoryError> {
        Ok(self.admitted()?.cancellation_is_masked())
    }

    /// Reserve the checked cancellation registration before polling admitted native work.
    ///
    /// # Errors
    /// Returns the context's stored admission refusal or a cancellation-listener reservation error before the future is returned.
    pub fn try_cancelled(
        &self,
    ) -> Result<impl Future<Output = ()> + '_, crate::memory::MemoryError> {
        self.admitted()?.cancellation.try_cancelled()
    }

    /// Borrow the current Effect trace, whose IDs are distinct from native `OTel` IDs.
    ///
    /// # Errors
    /// Returns the context's stored admission refusal instead of exposing trace state from a rejected capture.
    pub fn trace(&self) -> Result<&TraceContext, crate::memory::MemoryError> {
        Ok(&self.admitted()?.trace)
    }

    /// Run a borrowed native projection at the current operation boundary.
    /// The caller controls laziness by invoking this from its polled future.
    pub fn run_sync<A, E>(&self, callback: impl FnOnce() -> Result<A, E>) -> Exit<A, E>
    where
        A: Send + 'static,
        E: Send + 'static,
    {
        self.run_sync_exit(|| match callback() {
            Ok(value) => Exit::Success(value),
            Err(error) => Exit::Fail(error),
        })
    }

    /// Publish a complete borrowed native outcome at the current operation boundary.
    /// Operation admission, instrumentation, cancellation and panic handling are
    /// identical to `Self::run_sync`; existing failure channels move unchanged.
    pub fn run_sync_exit<A, E>(&self, callback: impl FnOnce() -> Exit<A, E>) -> Exit<A, E>
    where
        A: Send + 'static,
        E: Send + 'static,
    {
        let context = match self.admitted() {
            Ok(context) => context,
            Err(error) => return Exit::Die(Defect::from(error)),
        };
        catch_unwind(AssertUnwindSafe(|| {
            let run = || {
                if !runtime::begin_operation(context) {
                    return Exit::Interrupted;
                }
                let outcome = callback();
                runtime::publish(outcome, context)
            };
            match &context.instrumentation {
                Some(hook) => hook
                    .with_scope(&context.trace, run)
                    .unwrap_or_else(Exit::Die),
                None => run(),
            }
        }))
        .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)))
    }

    /// Evaluate one native scoped body without constructing an Effect recipe.
    pub async fn run_scoped<A, E, F, P>(
        &self,
        execution: &PreparedScopedExecution<E>,
        on_capacity: fn(crate::memory::MemoryError) -> E,
        factory: F,
    ) -> Exit<A, E>
    where
        A: Send + 'static,
        E: Send + 'static,
        F: FnOnce(crate::PreparedScope<E>, Self) -> P + Send + 'static,
        P: Future<Output = Exit<A, E>> + Send + 'static,
    {
        self.run_scoped_mode(execution, on_capacity, factory, false)
            .await
    }
    /// Lexical resources own their real body exit separately, matching the
    /// prepared graph resource protocol. Neutral scope closure must not turn
    /// parent cancellation into an additional cleanup interruption.
    pub(crate) async fn run_scoped_neutral<A, E, F, P>(
        &self,
        execution: &PreparedScopedExecution<E>,
        on_capacity: fn(crate::memory::MemoryError) -> E,
        factory: F,
    ) -> Exit<A, E>
    where
        A: Send + 'static,
        E: Send + 'static,
        F: FnOnce(crate::PreparedScope<E>, Self) -> P + Send + 'static,
        P: Future<Output = Exit<A, E>> + Send + 'static,
    {
        self.run_scoped_mode(execution, on_capacity, factory, true)
            .await
    }
    async fn run_scoped_mode<A, E, F, P>(
        &self,
        execution: &PreparedScopedExecution<E>,
        on_capacity: fn(crate::memory::MemoryError) -> E,
        factory: F,
        neutral_close: bool,
    ) -> Exit<A, E>
    where
        A: Send + 'static,
        E: Send + 'static,
        F: FnOnce(crate::PreparedScope<E>, Self) -> P + Send + 'static,
        P: Future<Output = Exit<A, E>> + Send + 'static,
    {
        use crate::internal::runtime_storage::{InstrumentationReservation, Once};
        let prepare = || {
            let context = self
                .admitted()?
                .with_run_frames(execution.frames.try_clone()?)?;
            let owner = execution.scopes.checkout()?;
            let scope = owner.handle()?;
            let pool = context
                .frames()
                .ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
            let terminal = runtime::PreparedNestedReservation::<A, E>::reserve(pool)?;
            let closing_context = if neutral_close {
                context.try_protected()?
            } else {
                context.try_capture()?
            };
            let closing = owner.reserve_close_ordinary::<A>(pool, &closing_context)?;
            let after = pool.reserve()?;
            let entry = pool.reserve()?;
            let instrumentation = InstrumentationReservation::reserve(pool)?;
            let finish_context = context.try_capture()?;
            let entry_context = context.try_capture()?;
            let tag_context = context.try_capture()?;
            let native = Self::from_context(context.try_capture()?);
            Ok::<_, crate::memory::MemoryError>((
                context,
                scope,
                terminal,
                closing,
                after,
                entry,
                instrumentation,
                finish_context,
                entry_context,
                tag_context,
                native,
            ))
        };
        let (
            context,
            scope,
            terminal,
            closing,
            after,
            entry,
            instrumentation,
            finish_context,
            entry_context,
            tag_context,
            native,
        ) = match prepare() {
            Ok(prepared) => prepared,
            Err(error) => return runtime::capacity_failure(on_capacity, error),
        };
        let operation_entry = |finish| {
            let after = Once::prepared(after, move |outcome| {
                closing
                    .dispatch(outcome, runtime::prepared_graph::Continuation(finish))
                    .0
            });
            let (finish, tag) = instrumentation.finish(after, finish_context);
            let operation = move |()| {
                if !runtime::begin_operation(&entry_context) {
                    return finish
                        .call(Exit::Interrupted)
                        .unwrap_or(runtime::Step::Done);
                }
                let Some(pool) = entry_context.frames() else {
                    return finish
                        .call(runtime::capacity_failure(
                            on_capacity,
                            crate::memory::MemoryError::MissingRuntimeStorage,
                        ))
                        .unwrap_or(runtime::Step::Done);
                };
                match crate::internal::runtime_storage::prepare_composed_future(
                    pool,
                    move || async move { factory(scope, native).await },
                    finish,
                ) {
                    Ok(step) => step,
                    Err((error, finish)) => finish
                        .call(runtime::capacity_failure(on_capacity, error))
                        .unwrap_or(runtime::Step::Done),
                }
            };
            runtime::instrument_step_reserved(
                runtime::Step::More(Once::prepared(entry, operation)),
                tag_context,
                tag,
            )
        };
        // The original lexical body exit is published by the owner after
        // awaited close. Publishing a neutral close result here would
        // manufacture a second cleanup interruption on parent cancellation.
        runtime::evaluate_reserved_mode(&context, terminal, operation_entry, neutral_close).await
    }

    /// Evaluate a nested typed program through the existing interpreter and context.
    /// The caller supplies the original environment or its explicit projection;
    /// values and errors move into the returned exit without `Clone` bounds.
    /// An enclosing frame-backed run supplies the nested outcome storage.
    /// Admission refusal uses the recipe's capacity mapper when it has one.
    /// This does not retain an abandoned native owner: the enclosing adapter must
    /// continue driving cancellation and asynchronous cleanup through settlement.
    pub async fn run<A, E, R>(&self, program: Effect<A, E, R>, env: Arc<R>) -> Exit<A, E>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
    {
        let mapper = program.capacity_mapper();
        let context = match self.admitted() {
            Ok(context) => context,
            Err(error) => return runtime::frame_capacity_failure(mapper, error),
        };
        if mapper.is_some() || context.frames().is_some() {
            return match self.try_run(program, env).await {
                Ok(outcome) => outcome,
                Err(error) => runtime::frame_capacity_failure(mapper, error),
            };
        }
        runtime::evaluate_context(program, env, context).await
    }

    /// Reserve the nested interpreter result in this context's selected frames.
    /// Admission refusal precedes program entry and is returned separately
    /// from the program's application exit.
    pub(crate) async fn try_run<A, E, R>(
        &self,
        program: Effect<A, E, R>,
        env: Arc<R>,
    ) -> Result<Exit<A, E>, crate::memory::MemoryError>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
    {
        let context = self.admitted()?;
        if let (Some(mapper), Some(error)) =
            (program.capacity_mapper(), program.construction_error())
        {
            return Ok(runtime::capacity_failure(mapper, error));
        }
        let entry_context = context.try_capture()?;
        let pool = context
            .frames()
            .ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
        let terminal = runtime::PreparedNestedReservation::reserve(pool)?;
        Ok(
            runtime::evaluate_context_reserved(context, terminal, |finish| {
                program.execute(env, entry_context, finish)
            })
            .await,
        )
    }

    /// Evaluate native request work with the cancellation source selected by `R`.
    ///
    /// The current trace and poll instrumentation are retained, while the supplied
    /// environment's token replaces this handle's cancellation source. A request
    /// disconnect can therefore interrupt that request without cancelling its host
    /// or siblings. Host-to-request cancellation links, when needed, belong to the
    /// request environment's token ownership. Request work receives an independent
    /// failure/clock frontier through the existing context rebasing operation.
    ///
    /// Selection is lazy when this future is polled; an accessor panic becomes a
    /// defect. The adapter must keep awaiting through ordered finalization after
    /// requesting cancellation. This method creates no new runtime or executor.
    pub async fn run_cancellable<A, E, R>(
        &self,
        program: Effect<A, E, R>,
        env: Arc<R>,
    ) -> Exit<A, E>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: HasCancellation + Send + Sync + 'static,
    {
        let mapper = program.capacity_mapper();
        let origin_context = match self.admitted() {
            Ok(context) => context,
            Err(error) => return runtime::frame_capacity_failure(mapper, error),
        };
        if let (Some(mapper), Some(error)) = (mapper, program.construction_error()) {
            return runtime::capacity_failure(mapper, error);
        }
        if let Some(pool) = origin_context.frames() {
            let origin = match runtime::ParallelContextReservation::reserve(pool) {
                Ok(origin) => origin,
                Err(error) => return runtime::frame_capacity_failure(mapper, error),
            };
            let terminal = match runtime::PreparedNestedReservation::<A, E>::reserve(pool) {
                Ok(terminal) => terminal,
                Err(error) => return runtime::frame_capacity_failure(mapper, error),
            };
            let cancellation =
                match catch_unwind(AssertUnwindSafe(|| env.cancellation().try_clone())) {
                    Ok(Ok(cancellation)) => cancellation,
                    Ok(Err(error)) => return runtime::frame_capacity_failure(mapper, error),
                    Err(panic) => return Exit::Die(Defect::from_panic(panic)),
                };
            let context = match origin_context.parallel_prepared(cancellation, origin) {
                Ok(context) => context,
                Err(error) => return runtime::frame_capacity_failure(mapper, error),
            };
            let entry_context = match context.try_capture() {
                Ok(context) => context,
                Err(error) => return runtime::frame_capacity_failure(mapper, error),
            };
            return runtime::evaluate_context_reserved(&context, terminal, |finish| {
                program.execute(env, entry_context, finish)
            })
            .await;
        }
        if let Some(mapper) = mapper {
            return runtime::capacity_failure(
                mapper,
                crate::memory::MemoryError::MissingRuntimeStorage,
            );
        }
        let cancellation = match catch_unwind(AssertUnwindSafe(|| env.cancellation().try_clone())) {
            Ok(Ok(cancellation)) => cancellation,
            Ok(Err(error)) => return runtime::frame_capacity_failure(mapper, error),
            Err(panic) => return Exit::Die(Defect::from_panic(panic)),
        };
        let context = match origin_context.parallel(cancellation) {
            Ok(context) => context,
            Err(error) => return runtime::frame_capacity_failure(mapper, error),
        };
        runtime::evaluate_context(program, env, &context).await
    }
}

/// A native instrumentation guard dropped before a poll returns or a callback ends.
///
/// Guards deliberately need not be `Send`: an ambient span/dispatcher/context
/// guard stays on the polling thread and is never retained across an await.
pub trait PollScope {}

/// Native context selected through the application's environment for an Effect.
/// Core knows no tracing subscriber, SDK provider, exporter or global singleton.
pub trait PollInstrumentation: Send + Sync + 'static {
    /// Enter native context on the current thread, invoke `poll` exactly once,
    /// and restore the prior context on return or unwind. An entry refusal
    /// returns its defect without invoking `poll`.
    ///
    /// # Errors
    /// Returns a defect if entering the selected native context is refused; the implementation must then leave `poll` uninvoked.
    fn with_scope(&self, trace: &TraceContext, poll: &mut dyn FnMut()) -> Result<(), Defect>;
}

impl<A, E, R> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Return the actual pending and completion frame layouts for a contextual
    /// prepared future factory, without invoking that factory. The layouts
    /// cover these frames only, not captured pointees or interpreter storage.
    #[must_use]
    pub const fn prepared_exit_future_with_context_layouts<F>(
        _factory: &impl Fn(Arc<R>, NativeContext) -> F,
    ) -> (std::alloc::Layout, std::alloc::Layout)
    where
        F: Future<Output = Exit<A, E>> + Send + 'static,
    {
        crate::internal::runtime_storage::FutureReservation::<F, A, E>::layouts()
    }

    /// Run a contextual, full-Exit future in the current run's selected work
    /// or cleanup frames. Both frames are reserved before the factory runs;
    /// missing or exhausted storage is mapped by `on_capacity` without fallback.
    /// The surrounding Effect interpreter and native allocations remain separate.
    pub fn from_prepared_exit_future_with_context<F>(
        factory: impl Fn(Arc<R>, NativeContext) -> F + Send + Sync + 'static,
        on_capacity: impl Fn(crate::memory::MemoryError) -> E + Send + Sync + 'static,
    ) -> Self
    where
        F: Future<Output = Exit<A, E>> + Send + 'static,
    {
        Self::future_exit(move |env, context, finish| {
            let failed = |finish, error| {
                let outcome = catch_unwind(AssertUnwindSafe(|| on_capacity(error)))
                    .map_or_else(|panic| Exit::Die(Defect::from_panic(panic)), Exit::Fail);
                runtime::finish(finish, outcome)
            };
            let Some(pool) = context.frames() else {
                return failed(finish, crate::memory::MemoryError::MissingRuntimeStorage);
            };
            let native_context = match context.try_capture() {
                Ok(context) => NativeContext::from_context(context),
                Err(error) => return failed(finish, error),
            };
            match crate::internal::runtime_storage::prepare_future(
                pool,
                || factory(env, native_context),
                finish,
            ) {
                Ok(step) => step,
                Err((error, finish)) => failed(finish, error),
            }
        })
    }

    /// Run this program with an explicitly selected Effect trace context.
    ///
    /// Selection is scoped to this lazy program and its nested work; the caller's
    /// trace is restored before its continuation resumes, including on failure or
    /// interruption. The environment, cancellation source, execution ownership
    /// and selected poll instrumentation are retained. Shared annotations and
    /// span identities are shared without copying application payloads.
    ///
    /// A context with no span detaches this work from an inherited local Effect
    /// span. Effect IDs remain distinct from native `OTel` IDs: native propagation
    /// adapters supply and validate their own remote context through `R`. This
    /// method neither creates a span nor installs a native provider or runtime.
    pub fn with_trace_context(self, trace: TraceContext) -> Self {
        Self::new(move |env, mut context, finish| {
            context.trace = match trace.try_clone() {
                Ok(trace) => trace,
                Err(error) => return runtime::finish(finish, Exit::Die(Defect::from(error))),
            };
            self.clone().execute(env, context, finish)
        })
    }

    /// Construct a fresh native future with the current interpreter context each run.
    ///
    /// The future returns the complete typed exit, retaining defects, interruption,
    /// finalization failure and durable uncertainty represented by `E`. Panics
    /// become defects. Native futures keep their reactor requirements; this method
    /// creates no runtime and performs no native operation during construction.
    /// Shared configuration belongs in the factory; fresh payloads move inside it.
    pub fn from_exit_future_with_context<F>(
        factory: impl Fn(Arc<R>, NativeContext) -> F + Send + Sync + 'static,
    ) -> Self
    where
        F: Future<Output = Exit<A, E>> + Send + 'static,
    {
        let factory = Arc::new(factory);
        Self::new(move |env, context, finish| {
            let factory = Arc::clone(&factory);
            runtime::Step::suspended(Box::pin(async move {
                let outcome = AssertUnwindSafe(async move {
                    factory(env, NativeContext::from_context(context)).await
                })
                .catch_unwind()
                .await
                .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                runtime::finish(finish, outcome)
            }))
        })
    }

    /// Install a concrete, caller-funded hook for this ordinary lexical boundary.
    pub fn with_prepared_poll_instrumentation<H: crate::PreparedPollHook>(
        self,
        storage: &crate::EffectConstruction<R, E>,
        select: impl Fn(&R) -> Result<H, crate::memory::MemoryError> + Send + Sync + 'static,
    ) -> Self {
        let frames = match storage.recipes.try_clone() {
            Ok(frames) => frames,
            Err(error) => return Self::construction_refused(storage, error),
        };
        let on_capacity = storage.on_capacity;
        let bound = self.cleanup_bound();
        Self::new_in(storage, move |env, mut context, finish| {
            let frame = match frames.reserve::<H>() {
                Ok(frame) => frame,
                Err(error) => {
                    return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
                }
            };
            let source = match self.try_clone_recipe() {
                Ok(source) => source,
                Err(error) => {
                    return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
                }
            };
            let hook = match select(&env) {
                Ok(hook) => hook,
                Err(error) => {
                    return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
                }
            };
            context.instrumentation = Some(runtime::OwnedPollInstrumentation::Prepared(
                crate::PreparedPollInstrumentation::install(frame, hook),
            ));
            source.execute(env, context, finish)
        })
        .with_cleanup_bound(bound)
    }

    /// Replace the execution trace context using the supplied recipe storage.
    /// Retention refusal follows the storage capacity mapper before running the source.
    pub fn with_trace_context_with_storage(
        self,
        storage: &crate::EffectConstruction<R, E>,
        trace: TraceContext,
    ) -> Self {
        let on_capacity = storage.on_capacity;
        let bound = self.cleanup_bound();
        Self::new_in(storage, move |env, mut context, finish| {
            let source = match self.try_clone_recipe() {
                Ok(source) => source,
                Err(error) => {
                    return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
                }
            };
            context.trace = match trace.try_clone() {
                Ok(trace) => trace,
                Err(error) => {
                    return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
                }
            };
            source.execute(env, context, finish)
        })
        .with_cleanup_bound(bound)
    }

    /// Select poll-scoped native instrumentation from `R` for this program.
    ///
    /// The selected hook follows nested Effects and scoped children. Its guard
    /// surrounds synchronous transitions and each native future poll separately;
    /// it is dropped before returning `Pending`. Selection happens lazily per run.
    /// Native hooks must isolate best-effort telemetry failures themselves.
    pub fn with_poll_instrumentation(
        self,
        select: impl Fn(&R) -> Arc<dyn PollInstrumentation> + Send + Sync + 'static,
    ) -> Self {
        Self::new(move |env, mut context, finish| {
            context.instrumentation = Some(runtime::OwnedPollInstrumentation::Native(select(&env)));
            self.clone().execute(env, context, finish)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
    use crate::{DefectKind, LibraryDefect};
    use std::alloc::Layout;
    use std::pin::pin;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::task::{Context as TaskContext, Poll, Waker};

    #[test]
    fn ordinary_nested_recipe_refunds_partial_admission_from_inherited_frames()
    -> Result<(), MemoryError> {
        let region = RegionId::named("native-nested-terminal-test");
        let capacity = Bytes::new(128 * 1024);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
        let frames = RunFrames::new(
            memory.frames(region, 16, layout)?,
            memory.frames(region, 4, layout)?,
        )?
        .with_cancellation(&memory, region, 1, 0)?;
        let _memory = memory.seal();
        let entered = Arc::new(AtomicUsize::new(0));
        let witness = Arc::clone(&entered);
        let nested: Effect<usize, MemoryError> = crate::effect_sync! {
            body: move || witness.fetch_add(1, Ordering::SeqCst),
        };
        let outer: Effect<usize, MemoryError> = crate::effect_future! {
            exit_with_context;
            body: move |env: Arc<()>, native: NativeContext| {
                let nested = nested.clone();
                async move {
                    let context = match native.admitted() {
                        Ok(context) => context, Err(error) => return Exit::Fail(error),
                    };
                    let Some(pool) = context.frames() else {
                        return Exit::Fail(MemoryError::MissingRuntimeStorage);
                    };
                    let mut retained = Vec::new();
                    while pool.capacity() - pool.active() > 1 {
                        match pool.reserve::<()>() {
                            Ok(frame) => retained.push(frame),
                            Err(error) => return Exit::Fail(error),
                        }
                    }
                    let occupied = pool.active();
                    let (refusal, allocations) = crate::telemetry::counted_test_allocations(|| {
                        let mut run = pin!(native.run(nested.clone(), Arc::clone(&env)));
                        run.as_mut().poll(&mut TaskContext::from_waker(Waker::noop()))
                    });
                    assert!(matches!(refusal, Poll::Ready(Exit::Die(defect))
                        if defect.kind() == DefectKind::Library(LibraryDefect::RuntimeStorageRefused)));
                    assert_eq!(allocations, 0);
                    assert_eq!(pool.active(), occupied);
                    drop(retained);
                    native.run(nested, env).await
                }
            },
        };
        assert_eq!(
            futures_executor::block_on(outer.run_with_frames(Arc::new(()), frames)),
            Exit::Success(0)
        );
        assert_eq!(entered.load(Ordering::SeqCst), 1);
        Ok(())
    }
}
