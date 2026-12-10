//! Typed binding bridge for the effect macro.

use super::runtime::{self, Context, Finish, Step};
use super::runtime_storage::{Consume, InstrumentationReservation, Once};
use crate::LibraryDefect;
use crate::memory::MemoryError;
use crate::{Defect, Effect, EffectConstruction, Exit, ResourceBinding, ResourceValue};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;

/// Type alias for operation in internal workflow.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `R`: Environment type.
type Operation<A, E, R> = Once<(Arc<R>, Context, Finish<A, E>), Step>;
/// Ordinary or prepared representation of the executable description.
enum Recipe<A: Send + 'static, E: Send + 'static, R: 'static> {
    /// Run the operation with the current ordinary context.
    Ordinary(#[doc = "Operation retained until execution begins."] Operation<A, E, R>),
    /// Run the operation using checked regional backing.
    Region(
        /// Operation whose invocation needs regional backing.
        Operation<A, E, R>,
        /// Maps a refusal to the workflow's expected error.
        fn(MemoryError) -> E,
    ),
    /// Publish a storage refusal without invoking an application callback.
    Refused(
        /// Storage error captured before dispatch.
        MemoryError,
        /// Maps the stored refusal to the workflow's expected error.
        fn(MemoryError) -> E,
    ),
    /// Publish an already-computed exit.
    Exit(#[doc = "Owned terminal outcome awaiting delivery."] Exit<A, E>),
}
/// Execution state retained while starting a region-backed operation.
struct RegionStart<A: Send + 'static, E: Send + 'static, R: 'static> {
    /// Concrete operation to execute or retain through settlement.
    operation: Operation<A, E, R>,
    /// Environment retained for the duration of this operation.
    environment: Arc<R>,
    /// Execution context retained across this operation.
    context: Context,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<A, E>,
    /// Whether cancellation must be checked before invocation.
    check_cancellation: bool,
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Consume<(), Step>
    for RegionStart<A, E, R>
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        if self.check_cancellation && self.context.cancelled() {
            return self.finish.call(Exit::Interrupted).unwrap_or(Step::Done);
        }
        self.operation
            .call((self.environment, self.context, self.finish))
            .unwrap_or(Step::Done)
    }
}

/// Single-run typed construction used by `effect!`; contains no public runtime access.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
/// - `R`: Environment type. Bound or type: `Send + Sync + 'static`.
pub struct Workflow<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Concrete operation to execute or retain through settlement.
    operation: Recipe<A, E, R>,
    /// Whether cancellation must be checked before invocation.
    check_cancellation: bool,
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Workflow<A, E, R> {
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `operation` (`impl FnOnce(Arc<R>, Context, Finish<A, E>) -> Step + Send + 'static`): Typed operation definition or callback selected for execution.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) fn new(
        operation: impl FnOnce(Arc<R>, Context, Finish<A, E>) -> Step + Send + 'static,
    ) -> Self {
        Self {
            operation: Recipe::Ordinary(Once::system(move |(env, context, finish)| {
                operation(env, context, finish)
            })),
            check_cancellation: true,
        }
    }

    /// Construct a one-shot operation using the selected regional storage.
    fn new_in<F>(storage: &EffectConstruction<R, E>, operation: F) -> Self
    where
        F: FnOnce(Arc<R>, Context, Finish<A, E>) -> Step + Send + 'static,
    {
        let callback =
            move |(environment, context, finish)| operation(environment, context, finish);
        let operation = match storage.recipes.reserve() {
            Ok(frame) => Recipe::Region(Once::prepared(frame, callback), storage.on_capacity),
            Err(error) => Recipe::Refused(error, storage.on_capacity),
        };
        Self {
            operation,
            check_cancellation: true,
        }
    }
    /// Construct a workflow refusal using the selected construction storage and memory error.
    #[must_use]
    pub fn refused_in(storage: &EffectConstruction<R, E>, error: MemoryError) -> Self {
        Self {
            operation: Recipe::Refused(error, storage.on_capacity),
            check_cancellation: false,
        }
    }

    /// # Type parameters
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `outcome` (`Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) const fn from_exit(outcome: Exit<A, E>) -> Self {
        Self {
            operation: Recipe::Exit(outcome),
            check_cancellation: false,
        }
    }

    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
    /// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
    /// - `finish` (`Finish<A, E>`): Continuation receiving the complete terminal outcome.
    ///
    /// # Returns
    /// Type: `Step`.
    /// Preserve native instrumentation across this one-shot transition and restore
    /// its entry context before continuing through the shared trampoline.
    pub(crate) fn execute(self, env: Arc<R>, context: Context, finish: Finish<A, E>) -> Step {
        let (operation, mapper) = match self.operation {
            Recipe::Refused(error, mapper) => {
                return finish
                    .call(runtime::capacity_failure(mapper, error))
                    .unwrap_or(Step::Done);
            }
            Recipe::Region(operation, mapper) => (operation, Some(mapper)),
            Recipe::Ordinary(operation) => (operation, None),
            Recipe::Exit(outcome) => return complete_exit(outcome, env, context, finish),
        };
        let refuse = |finish: Finish<A, E>, error| {
            finish
                .call(runtime::frame_capacity_failure(mapper, error))
                .unwrap_or(Step::Done)
        };
        let admitted =
            (|| Ok::<_, MemoryError>((context.try_capture()?, context.try_capture()?)))();
        let (finish_context, operation_context) = match admitted {
            Ok(contexts) => contexts,
            Err(error) => return refuse(finish, error),
        };
        if let Some(pool) = context.frames() {
            let start = match pool.reserve() {
                Ok(frame) => frame,
                Err(error) => return refuse(finish, error),
            };
            let instrumentation = match InstrumentationReservation::reserve(pool) {
                Ok(reservation) => reservation,
                Err(error) => return refuse(finish, error),
            };
            let (finish, tag) = instrumentation.finish(finish, finish_context);
            let step = Step::More(Once::prepared(
                start,
                RegionStart {
                    operation,
                    environment: env,
                    context: operation_context,
                    finish,
                    check_cancellation: self.check_cancellation,
                },
            ));
            return runtime::instrument_step_reserved(step, context, tag);
        }
        if mapper.is_some() {
            return refuse(finish, MemoryError::MissingRuntimeStorage);
        }
        let instrumentation_context = operation_context;
        let finish = runtime::instrument_finish(finish, finish_context);
        let step = runtime::more(move || {
            if self.check_cancellation && context.cancelled() {
                return runtime::finish(finish, Exit::Interrupted);
            }
            operation.call((env, context, finish)).unwrap_or(Step::Done)
        });
        runtime::instrument_step(step, instrumentation_context)
    }
}

/// Deliver the exit with the context and retention needed for publication.
fn complete_exit<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    outcome: Exit<A, E>,
    environment: Arc<R>,
    context: Context,
    finish: Finish<A, E>,
) -> Step {
    let finish_context = match context.try_capture() {
        Ok(context) => context,
        Err(error) => {
            return runtime::finish(
                finish,
                crate::internal::outcome::append_cleanup(outcome, Exit::Die(error.into())),
            );
        }
    };
    let complete = move |finish| {
        drop(environment);
        runtime::finish(finish, outcome)
    };
    let Some(pool) = context.frames() else {
        let finish = runtime::instrument_finish(finish, finish_context);
        let step = runtime::more(move || complete(finish));
        return runtime::instrument_step(step, context);
    };
    let reservation = pool.reserve().and_then(|step| {
        InstrumentationReservation::reserve(pool).map(|instrumentation| (step, instrumentation))
    });
    let (step, instrumentation) = match reservation {
        Ok(reservation) => reservation,
        Err(error) => {
            return finish
                .call(runtime::frame_capacity_failure(None, error))
                .unwrap_or(Step::Done);
        }
    };
    let (finish, tag) = instrumentation.finish(finish, finish_context);
    runtime::instrument_step_reserved(
        Step::More(Once::prepared(step, move |()| complete(finish))),
        context,
        tag,
    )
}

/// Move this run's value into its success channel without requiring Clone.
#[must_use]
/// # Type parameters
/// - `A`: Application value type. Bounds: `Send + 'static`.
/// - `E`: Domain-error type. Bounds: `Send + 'static`.
/// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
///
/// # Parameters
/// - `value` (`A`): Value read, transformed, encoded, or stored by this operation.
///
/// # Returns
/// Type: `Workflow<A, E, R>`.
pub const fn success<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    value: A,
) -> Workflow<A, E, R> {
    Workflow::from_exit(Exit::Success(value))
}

/// Single-use lazy block for control-flow expansion.
///
/// # Type parameters
/// - `A`: Application value type. Additional bound: `Send + 'static`.
/// - `E`: Domain-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type. Additional bound: `Send + Sync + 'static`.
///
/// # Parameters
/// - `factory` (`impl FnOnce() -> Workflow<A, E, R> + Send + 'static`): Factory invoked to create fresh data for an execution.
///
/// # Returns
/// Type: `Workflow<A, E, R>`.
pub fn defer<A, E, R>(
    factory: impl FnOnce() -> Workflow<A, E, R> + Send + 'static,
) -> Workflow<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    Workflow::new(
        move |env, context, finish| match catch_unwind(AssertUnwindSafe(factory)) {
            Ok(workflow) => workflow.execute(env, context, finish),
            Err(panic) => runtime::finish(finish, Exit::Die(Defect::from_panic(panic))),
        },
    )
}

/// Typed binding; the continuation is invoked once for this run and only on success.
#[must_use]
/// # Type parameters
/// - `P`: Payload type. Additional bound: `Bindable<E, R>`.
/// - `B`: Transformed value type. Additional bound: `Send + 'static`.
/// - `E`: Domain-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type. Additional bound: `Send + Sync + 'static`.
///
/// # Parameters
/// - `program` (`P`): Lazy Effect description executed or transformed here.
/// - `next` (`impl FnOnce(P::Value) -> Workflow<B, E, R> + Send + 'static`): Next value or state produced by the transition.
///
/// # Returns
/// Type: `Workflow<B, E, R>`.
pub fn bind<P, B, E, R>(
    program: P,
    next: impl FnOnce(P::Value) -> Workflow<B, E, R> + Send + 'static,
) -> Workflow<B, E, R>
where
    P: Bindable<E, R>,
    B: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    program.bind_workflow(next)
}

/// Sealing traits for the concrete descriptions accepted by this module.
mod sealed {
    /// Seals the Effect binding bridge to supported workflow operations.
    pub trait Sealed {}
    impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Sealed
        for crate::Effect<A, E, R>
    {
    }
    impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Sealed
        for crate::ResourceBinding<T, E, R>
    {
    }
    impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Sealed
        for super::Workflow<A, E, R>
    {
    }
}

/// Safe macro dispatch for ordinary effects and typed ownership declarations.
pub trait Bindable<E: Send + 'static, R: Send + Sync + 'static>: sealed::Sealed {
    /// Value admitted by this sealed macro binding.
    type Value: Send + 'static;
    /// # Type parameters
    /// - `B`: Transformed value type. Bounds: `Send + 'static`.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `next` (`impl FnOnce(Self::Value) -> Workflow<B, E, R> + Send + 'static`): Next value or state produced by the transition.
    ///
    /// # Returns
    /// Type: `Workflow<B, E, R>`.
    fn bind_workflow<B: Send + 'static>(
        self,
        next: impl FnOnce(Self::Value) -> Workflow<B, E, R> + Send + 'static,
    ) -> Workflow<B, E, R>;
    /// Convert this bindable directly into a tail workflow without adding a redundant continuation.
    #[must_use]
    fn into_workflow(self) -> Workflow<Self::Value, E, R>;
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Bindable<E, R>
    for Effect<A, E, R>
{
    /// Type alias for value in internal workflow.
    type Value = A;
    ///
    /// # Type parameters
    /// - `B`: Bounds: `Send + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `next` (`impl FnOnce(A) -> Workflow<B, E, R> + Send + 'static`): Next value or state produced by the transition.
    ///
    /// # Returns
    /// Type: `Workflow<B, E, R>`.
    /// Returns `Workflow<B, E, R>`.
    fn bind_workflow<B: Send + 'static>(
        self,
        next: impl FnOnce(A) -> Workflow<B, E, R> + Send + 'static,
    ) -> Workflow<B, E, R> {
        bind_effect(self, next)
    }
    /// Execute this effect directly as a single-step workflow.
    fn into_workflow(self) -> Workflow<A, E, R> {
        Workflow {
            operation: Recipe::Ordinary(Once::system(move |(env, context, finish)| {
                self.execute(env, context, finish)
            })),
            check_cancellation: true,
        }
    }
}

impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Bindable<E, R>
    for ResourceBinding<T, E, R>
{
    /// Type alias for value in internal workflow.
    type Value = ResourceValue<T>;
    ///
    /// # Type parameters
    /// - `B`: Bounds: `Send + 'static`.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `next` (`impl FnOnce(ResourceValue<T>) -> Workflow<B, E, R> + Send + 'static`): Next value or state produced by the transition.
    ///
    /// # Returns
    /// Type: `Workflow<B, E, R>`.
    /// Returns `Workflow<B, E, R>`.
    fn bind_workflow<B: Send + 'static>(
        self,
        next: impl FnOnce(ResourceValue<T>) -> Workflow<B, E, R> + Send + 'static,
    ) -> Workflow<B, E, R> {
        self.bind_run(next)
    }
    /// Preserve lexical resource acquisition and release by binding directly to success.
    fn into_workflow(self) -> Workflow<ResourceValue<T>, E, R> {
        self.bind_run(|value| Workflow {
            operation: Recipe::Exit(Exit::Success(value)),
            check_cancellation: false,
        })
    }
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Bindable<E, R>
    for Workflow<A, E, R>
{
    /// Type alias for value in internal workflow.
    type Value = A;
    ///
    /// # Type parameters
    /// - `B`: Bounds: `Send + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `next` (`impl FnOnce(A) -> Workflow<B, E, R> + Send + 'static`): Next value or state produced by the transition.
    ///
    /// # Returns
    /// Type: `Workflow<B, E, R>`.
    /// Returns `Workflow<B, E, R>`.
    fn bind_workflow<B: Send + 'static>(
        self,
        next: impl FnOnce(A) -> Workflow<B, E, R> + Send + 'static,
    ) -> Workflow<B, E, R> {
        bind_operation(
            move |env, context, finish| self.execute(env, context, finish),
            next,
        )
    }
    /// Return this workflow unchanged without wrapping in an additional bind.
    fn into_workflow(self) -> Self {
        self
    }
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `B`: Transformed success-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `Send + Sync + 'static`.
///
/// # Parameters
/// - `program` (`Effect<A, E, R>`): Lazy Effect description executed or transformed here.
/// - `next` (`impl FnOnce(A) -> Workflow<B, E, R> + Send + 'static`): Next value or state produced by the transition.
///
/// # Returns
/// Type: `Workflow<B, E, R>`.
/// Returns `Workflow<B, E, R>`.
fn bind_effect<A, B, E, R>(
    program: Effect<A, E, R>,
    next: impl FnOnce(A) -> Workflow<B, E, R> + Send + 'static,
) -> Workflow<B, E, R>
where
    A: Send + 'static,
    B: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    bind_operation(
        move |env, context, finish| program.execute(env, context, finish),
        next,
    )
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `B`: Transformed success-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `Send + Sync + 'static`.
///
/// # Parameters
/// - `execute` (`impl FnOnce(Arc<R>, Context, Finish<A, E>) -> Step + Send + 'static`): The execute supplied to this operation.
/// - `next` (`impl FnOnce(A) -> Workflow<B, E, R> + Send + 'static`): Next value or state produced by the transition.
///
/// # Returns
/// Type: `Workflow<B, E, R>`.
/// Returns `Workflow<B, E, R>`.
fn bind_operation<A, B, E, R>(
    execute: impl FnOnce(Arc<R>, Context, Finish<A, E>) -> Step + Send + 'static,
    next: impl FnOnce(A) -> Workflow<B, E, R> + Send + 'static,
) -> Workflow<B, E, R>
where
    A: Send + 'static,
    B: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    Workflow::new(move |env, context, finish| {
        if context.frames().is_some() {
            return bind_in_run(execute, next, env, context, finish, None);
        }
        let execution_context = match context.try_capture() {
            Ok(context) => context,
            Err(error) => {
                return runtime::finish(finish, runtime::frame_capacity_failure(None, error));
            }
        };
        execute(
            Arc::clone(&env),
            execution_context,
            runtime::continuation(move |outcome| {
                runtime::more(move || match outcome.into_failure() {
                    Err(failure) => runtime::finish(finish, failure),
                    Ok(_) if context.cancelled() => runtime::finish(finish, Exit::Interrupted),
                    Ok(value) => match catch_unwind(AssertUnwindSafe(|| next(value))) {
                        Ok(workflow) => workflow.execute(env, context, finish),
                        Err(panic) => runtime::finish(finish, Exit::Die(Defect::from_panic(panic))),
                    },
                })
            }),
        )
    })
}

/// A fresh workflow factory is invoked lazily on every run.
///
/// # Type parameters
/// - `A`: Application value type. Additional bound: `Send + 'static`.
/// - `E`: Domain-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type. Additional bound: `Send + Sync + 'static`.
///
/// # Parameters
/// - `factory` (`impl Fn() -> Workflow<A, E, R> + Send + Sync + 'static`): Factory invoked to create fresh data for an execution.
///
/// # Returns
/// Type: `Effect<A, E, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
pub fn reusable<A, E, R>(
    factory: impl Fn() -> Workflow<A, E, R> + Send + Sync + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    Effect::new(
        move |env, context, finish| match catch_unwind(AssertUnwindSafe(&factory)) {
            Ok(workflow) => workflow.execute(env, context, finish),
            Err(panic) => runtime::finish(finish, Exit::Die(Defect::from_panic(panic))),
        },
    )
}

/// Explicit construction counterpart used by storage-prefixed computation
/// blocks. Every run receives the retained construction authority by borrow.
pub fn reusable_in<A, E, R>(
    storage: &EffectConstruction<R, E>,
    factory: impl Fn(&EffectConstruction<R, E>) -> Workflow<A, E, R> + Send + Sync + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let retained = match storage.try_clone() {
        Ok(retained) => retained,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    Effect::new_in(
        storage,
        move |environment, context, finish| match catch_unwind(AssertUnwindSafe(|| {
            factory(&retained)
        })) {
            Ok(workflow) => workflow.execute(environment, context, finish),
            Err(panic) => finish
                .call(Exit::Die(Defect::from_panic(panic)))
                .unwrap_or(Step::Done),
        },
    )
}
/// Construct workflow success using explicitly selected storage.
pub fn success_in<A, E, R>(storage: &EffectConstruction<R, E>, value: A) -> Workflow<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let mut result = Workflow::new_in(storage, move |_, _, finish| {
        finish.call(Exit::Success(value)).unwrap_or(Step::Done)
    });
    result.check_cancellation = false;
    result
}

/// Defer workflow construction using the selected storage and scope authority.
pub fn defer_in<A, E, R>(
    storage: &EffectConstruction<R, E>,
    factory: impl FnOnce() -> Workflow<A, E, R> + Send + 'static,
) -> Workflow<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    Workflow::new_in(
        storage,
        move |environment, context, finish| match catch_unwind(AssertUnwindSafe(factory)) {
            Ok(workflow) => workflow.execute(environment, context, finish),
            Err(panic) => finish
                .call(Exit::Die(Defect::from_panic(panic)))
                .unwrap_or(Step::Done),
        },
    )
}

/// Binding contract constructing a continuation with explicit `Effect` storage and scope authority.
pub trait StoredBindable<E: Send + 'static, R: Send + Sync + 'static>: sealed::Sealed {
    /// Successful value produced by this computation.
    type Value: Send + 'static;
    /// Bind a continuation using the explicitly supplied construction storage and scopes.
    fn bind_stored<B: Send + 'static>(
        self,
        storage: &EffectConstruction<R, E>,
        next: impl FnOnce(Self::Value) -> Workflow<B, E, R> + Send + 'static,
    ) -> Workflow<B, E, R>;
    /// Convert this stored bindable directly into a tail workflow using the supplied construction storage.
    #[must_use]
    fn into_stored_workflow(
        self,
        storage: &EffectConstruction<R, E>,
    ) -> Workflow<Self::Value, E, R>;
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> StoredBindable<E, R>
    for Effect<A, E, R>
{
    /// Success value produced by this description.
    type Value = A;
    /// Attach the continuation using the selected stored backing.
    fn bind_stored<B: Send + 'static>(
        self,
        storage: &EffectConstruction<R, E>,
        next: impl FnOnce(A) -> Workflow<B, E, R> + Send + 'static,
    ) -> Workflow<B, E, R> {
        bind_operation_in(
            storage,
            move |environment, context, finish| self.execute(environment, context, finish),
            next,
        )
    }
    /// Execute this effect directly as a single stored workflow step.
    fn into_stored_workflow(self, storage: &EffectConstruction<R, E>) -> Workflow<A, E, R> {
        Workflow::new_in(storage, move |environment, context, finish| {
            self.execute(environment, context, finish)
        })
    }
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> StoredBindable<E, R>
    for Workflow<A, E, R>
{
    /// Success value produced by this description.
    type Value = A;
    /// Attach the continuation using the selected stored backing.
    fn bind_stored<B: Send + 'static>(
        self,
        storage: &EffectConstruction<R, E>,
        next: impl FnOnce(A) -> Workflow<B, E, R> + Send + 'static,
    ) -> Workflow<B, E, R> {
        bind_operation_in(
            storage,
            move |environment, context, finish| self.execute(environment, context, finish),
            next,
        )
    }
    /// Return this stored workflow unchanged without wrapping in an additional bind.
    fn into_stored_workflow(self, _storage: &EffectConstruction<R, E>) -> Self {
        self
    }
}
/// Bind the selected workflow value using explicit construction storage.
pub fn bind_in<P, B, E, R>(
    storage: &EffectConstruction<R, E>,
    program: P,
    next: impl FnOnce(P::Value) -> Workflow<B, E, R> + Send + 'static,
) -> Workflow<B, E, R>
where
    P: StoredBindable<E, R>,
    B: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    program.bind_stored(storage, next)
}
/// Build a continuation recipe using the supplied construction storage.
fn bind_operation_in<A, B, E, R>(
    storage: &EffectConstruction<R, E>,
    execute: impl FnOnce(Arc<R>, Context, Finish<A, E>) -> Step + Send + 'static,
    next: impl FnOnce(A) -> Workflow<B, E, R> + Send + 'static,
) -> Workflow<B, E, R>
where
    A: Send + 'static,
    B: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let on_capacity = storage.on_capacity;
    Workflow::new_in(storage, move |environment, context, finish| {
        bind_in_run(
            execute,
            next,
            environment,
            context,
            finish,
            Some(on_capacity),
        )
    })
}

/// Bind a one-shot operation using the current run's frame and environment ownership.
fn bind_in_run<A, B, E, R>(
    execute: impl FnOnce(Arc<R>, Context, Finish<A, E>) -> Step + Send + 'static,
    next: impl FnOnce(A) -> Workflow<B, E, R> + Send + 'static,
    environment: Arc<R>,
    context: Context,
    finish: Finish<B, E>,
    on_capacity: Option<fn(MemoryError) -> E>,
) -> Step
where
    A: Send + 'static,
    B: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let reservation = context
        .frames()
        .ok_or(MemoryError::MissingRuntimeStorage)
        .and_then(crate::memory::FramePool::reserve);
    let reservation = match reservation {
        Ok(reservation) => reservation,
        Err(error) => {
            return finish
                .call(runtime::frame_capacity_failure(on_capacity, error))
                .unwrap_or(Step::Done);
        }
    };
    let next_environment = Arc::clone(&environment);
    let next_context = match context.try_capture() {
        Ok(context) => context,
        Err(error) => {
            return runtime::finish(finish, runtime::frame_capacity_failure(on_capacity, error));
        }
    };
    let callback = move |outcome: Exit<A, E>| match outcome.into_failure() {
        Err(failure) => finish.call(failure).unwrap_or(Step::Done),
        Ok(_) if next_context.cancelled() => finish.call(Exit::Interrupted).unwrap_or(Step::Done),
        Ok(value) => match catch_unwind(AssertUnwindSafe(|| next(value))) {
            Ok(workflow) => workflow.execute(next_environment, next_context, finish),
            Err(panic) => finish
                .call(Exit::Die(Defect::from_panic(panic)))
                .unwrap_or(Step::Done),
        },
    };
    execute(environment, context, Once::prepared(reservation, callback))
}

/// One-shot deferred body used when an RPC/activity callback transfers its owned input.
/// The factory runs on execution, never callback construction. Reusing the resulting Effect
/// reports the existing consumed-workflow defect instead of cloning the input payload.
#[doc(hidden)]
pub fn once<A, E, R>(
    factory: impl FnOnce() -> Workflow<A, E, R> + Send + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let factory = std::sync::Mutex::new(Some(factory));
    Effect::new(move |env, context, finish| {
        let factory = factory
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        match factory {
            Some(factory) => match catch_unwind(AssertUnwindSafe(factory)) {
                Ok(body) => body.execute(env, context, finish),
                Err(panic) => runtime::finish(finish, Exit::Die(Defect::from_panic(panic))),
            },
            None => runtime::finish(
                finish,
                Exit::Die(Defect::from(LibraryDefect::WorkflowConsumed)),
            ),
        }
    })
}
