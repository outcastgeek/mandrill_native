//! Prepared exit transformations using the existing continuation evaluator.
use super::{
    AssertUnwindSafe, Bytes, Consume, Continuation, Demand, Description, Environment, Exit, Finish,
    FramePool, FrameReservation, Layout, MemoryError, Once, PhantomData, PreparedMemory,
    PreparedRunContext, RegionId, Spec, Step, Transition, catch_unwind, output_origin_reserve,
    output_origin_shape,
};
use crate::{CleanupFailure, Finalization, PrimaryOutcome};

/// Typed outcome transformation applied after the source description completes.
#[doc(hidden)]
pub trait Transform<A, E>: Send + 'static {
    /// Successful value produced by this computation.
    type Value: Send + 'static;
    /// Transform the source outcome using the selected outcome-mapping convention.
    fn apply(self, input: Exit<A, E>) -> Exit<Self::Value, E>;
}
/// Outcome transform converting expected failure into a successful `Result` value.
#[doc(hidden)]
pub struct EitherTransform;
impl<A: Send + 'static, E: Send + 'static> Transform<A, E> for EitherTransform {
    /// Success value produced by this description.
    type Value = Result<A, E>;
    /// Apply the selected operation to the supplied input.
    fn apply(self, input: Exit<A, E>) -> Exit<Self::Value, E> {
        match input {
            Exit::Success(value) => Exit::Success(Ok(value)),
            Exit::Fail(error) => Exit::Success(Err(error)),
            Exit::Die(defect) => Exit::Die(defect),
            Exit::Interrupted => Exit::Interrupted,
            Exit::FinalizationFailed(failure) => Exit::FinalizationFailed(failure),
        }
    }
}
/// Outcome transform retaining an `Exit` while applying the selected error classification.
#[doc(hidden)]
pub struct CaptureTransform<F, Y> {
    /// Whether the selected feature or guard is enabled.
    enabled: bool,
    /// Callback used to translate the selected result into an outcome.
    classify: F,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> Y>,
}
impl<
    A: Send + 'static,
    E: Send + 'static,
    Y: Send + 'static,
    F: Fn(E) -> Result<Y, E> + Send + 'static,
> Transform<A, E> for CaptureTransform<F, Y>
{
    /// Success value produced by this description.
    type Value = Result<A, Y>;
    /// Apply the selected operation to the supplied input.
    fn apply(self, input: Exit<A, E>) -> Exit<Self::Value, E> {
        match input {
            Exit::Success(value) => Exit::Success(Ok(value)),
            Exit::Fail(error) if self.enabled => match (self.classify)(error) {
                Ok(value) => Exit::Success(Err(value)),
                Err(error) => Exit::Fail(error),
            },
            Exit::Fail(error) => Exit::Fail(error),
            Exit::Die(defect) => Exit::Die(defect),
            Exit::Interrupted => Exit::Interrupted,
            Exit::FinalizationFailed(failure) => Exit::FinalizationFailed(failure),
        }
    }
}
/// Outcome transform mapping only the typed expected error.
#[doc(hidden)]
pub struct ErrorTransform<F>(#[doc = "Callback mapping expected failures."] F);
impl<A: Send + 'static, E: Send + 'static, F: Fn(E) -> E + Send + 'static> Transform<A, E>
    for ErrorTransform<F>
{
    /// Success value produced by this description.
    type Value = A;
    /// Apply the selected operation to the supplied input.
    fn apply(self, input: Exit<A, E>) -> Exit<A, E> {
        let map = self.0;
        let cleanup = |failure| match failure {
            CleanupFailure::ReleaseFailure(error) => CleanupFailure::ReleaseFailure(map(error)),
            other @ (CleanupFailure::ReleaseDefect(_) | CleanupFailure::ReleaseInterrupted) => {
                other
            }
        };
        match input {
            Exit::Success(value) => Exit::Success(value),
            Exit::Fail(error) => Exit::Fail(map(error)),
            Exit::Die(defect) => Exit::Die(defect),
            Exit::Interrupted => Exit::Interrupted,
            Exit::FinalizationFailed(Finalization {
                primary,
                first,
                mut rest,
            }) => {
                let primary = match primary {
                    PrimaryOutcome::Failed(error) => PrimaryOutcome::Failed(map(error)),
                    other @ (PrimaryOutcome::Succeeded
                    | PrimaryOutcome::Defected(_)
                    | PrimaryOutcome::WasInterrupted) => other,
                };
                let first = cleanup(first);
                rest.map_same(&map);
                Exit::FinalizationFailed(Finalization {
                    primary,
                    first,
                    rest,
                })
            }
        }
    }
}
/// Description combining a source program with its typed outcome transform.
#[doc(hidden)]
pub struct Outcome<N, T> {
    /// Source operation or backing from which this transition derives.
    source: N,
    /// Callback used to transform the selected input or result.
    transform: T,
}
/// Wrap a source description so its expected failure becomes a successful `Result` value.
pub const fn either<N: Description>(source: N) -> Outcome<N, EitherTransform> {
    Outcome {
        source,
        transform: EitherTransform,
    }
}
/// Wrap a source description with explicit `Exit` capture and error classification.
pub fn capture<
    N: Description,
    Y: Send + 'static,
    F: Fn(N::Error) -> Result<Y, N::Error> + Send + 'static,
>(
    source: N,
    enabled: bool,
    classify: F,
) -> Outcome<N, CaptureTransform<F, Y>> {
    Outcome {
        source,
        transform: CaptureTransform {
            enabled,
            classify,
            marker: PhantomData,
        },
    }
}
/// Wrap a source description with a mapper for its typed expected error.
pub const fn map_error<N: Description, F: Fn(N::Error) -> N::Error + Send + 'static>(
    source: N,
    map: F,
) -> Outcome<N, ErrorTransform<F>> {
    Outcome {
        source,
        transform: ErrorTransform(map),
    }
}
impl<N: Description, T: Transform<N::Value, N::Error>> Description for Outcome<N, T> {}
/// Concrete per-invocation reservations for outcome execution.
pub struct Admission<N: Description, T: Transform<N::Value, N::Error>, V: Send + 'static> {
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, Entry<N, T, V>>,
    /// Admitted controls carried into the next execution phase.
    controls: Controls<N, T, V>,
}
/// Concrete state retained between admission and continuation.
struct Controls<N: Description, T: Transform<N::Value, N::Error>, V: Send + 'static> {
    /// Control that hands the result to the next execution phase.
    continuation: FrameReservation<'static, Continue<N, T, V>>,
    /// State retained until execution can resume.
    resume: FrameReservation<'static, Resume<N, T, V>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Terminal<T::Value, N::Error, V>>,
    /// Source operation or backing from which this transition derives.
    source: N::Admission<V>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Owns the description or value retained at this entry point.
struct Entry<N: Description, T: Transform<N::Value, N::Error>, V: Send + 'static> {
    /// Concrete executable description selected for this phase.
    description: Outcome<N, T>,
    /// Admitted controls carried into the next execution phase.
    controls: Controls<N, T, V>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<T::Value, N::Error>,
}
/// Control that advances execution after the current phase succeeds.
struct Continue<N: Description, T: Transform<N::Value, N::Error>, V: Send + 'static> {
    /// State retained until execution can resume.
    resume: FrameReservation<'static, Resume<N, T, V>>,
    /// Callback used to transform the selected input or result.
    transform: T,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Terminal<T::Value, N::Error, V>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<T::Value, N::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Continuation state transferred back into active execution.
struct Resume<N: Description, T: Transform<N::Value, N::Error>, V: Send + 'static> {
    /// Owned exit retained for transfer to the next consumer.
    outcome: Exit<N::Value, N::Error>,
    /// Callback used to transform the selected input or result.
    transform: T,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Terminal<T::Value, N::Error, V>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<T::Value, N::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<N: Description, T: Transform<N::Value, N::Error>, V: Send + 'static> Consume<(), Step>
    for Entry<N, T, V>
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let Controls {
            continuation,
            resume,
            terminal,
            source,
            context,
            panic,
        } = self.controls;
        let next = Continue {
            resume,
            transform: self.description.transform,
            terminal,
            finish: self.finish,
            context,
            panic,
        };
        self.description
            .source
            .dispatch(source, Continuation(Once::prepared(continuation, next)))
            .0
    }
}
impl<N: Description, T: Transform<N::Value, N::Error>, V: Send + 'static>
    Consume<Exit<N::Value, N::Error>, Step> for Continue<N, T, V>
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, outcome: Exit<N::Value, N::Error>) -> Step {
        let Self {
            resume,
            transform,
            terminal,
            finish,
            context,
            panic,
        } = self;
        Step::More(Once::prepared(
            resume,
            Resume {
                outcome,
                transform,
                terminal,
                finish,
                context,
                panic,
            },
        ))
    }
}

impl<N: Description, T: Transform<N::Value, N::Error>, V: Send + 'static> Consume<(), Step>
    for Resume<N, T, V>
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let outcome = catch_unwind(AssertUnwindSafe(|| self.transform.apply(self.outcome)))
            .unwrap_or_else(|panic| Exit::Die(super::super::panic_defect(self.panic, panic)));
        Step::More(Once::prepared(
            self.terminal,
            Terminal {
                outcome,
                finish: self.finish,
                context: self.context,
            },
        ))
    }
}
/// Retains the completed outcome until the terminal continuation consumes it.
struct Terminal<A: Send + 'static, E: Send + 'static, V: Send + 'static> {
    /// Owned exit retained for transfer to the next consumer.
    outcome: Exit<A, E>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<A, E>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, E>,
}
impl<A: Send + 'static, E: Send + 'static, V: Send + 'static> Consume<(), Step>
    for Terminal<A, E, V>
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let Self {
            outcome,
            finish,
            context,
        } = self;
        let step = finish.call(outcome).unwrap_or(Step::Done);
        drop(context);
        step
    }
}
impl<N: Description, T: Transform<N::Value, N::Error>> Spec for Outcome<N, T> {
    /// Success value produced by this description.
    type Value = T::Value;
    /// Expected failure type carried by this description.
    type Error = N::Error;
    /// Environment required by this description.
    type Env = N::Env;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = Admission<N, T, V>;
    /// Reusable provisioned backing required by this description.
    type Storage = N::Storage;
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
        frames: &FramePool<'static>,
        cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<Self::Storage, MemoryError> {
        N::provision::<V>(memory, region, capacity, frames, cleanup)
    }
    /// Compute the bytes needed for the selected backing capacity.
    fn storage_bytes<V: Send + 'static>(
        capacity: usize,
        layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        N::storage_bytes::<V>(capacity, layout)
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        N::shape::<V>()?
            .add(Demand::cell::<Entry<N, T, V>>(false))?
            .add(Demand::cell::<Continue<N, T, V>>(true))?
            .add(Demand::cell::<Resume<N, T, V>>(true))?
            .add(Demand::cell::<Terminal<T::Value, N::Error, V>>(true))?
            .add(Demand::panic_sites(1))?
            .add(output_origin_shape::<Self::Env, V, Self::Error>())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        N::scope_finalizers()
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Env>,
        context: &PreparedRunContext<V, Self::Error>,
        enclosing: &crate::PreparedScope<Self::Error>,
        enclosing_cleanup: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admission = Admission {
            entry: frames.reserve()?,
            controls: Controls {
                continuation: frames.reserve()?,
                resume: frames.reserve()?,
                terminal: frames.reserve()?,
                source: N::reserve_scoped(
                    frames,
                    storage,
                    environment,
                    context,
                    enclosing,
                    enclosing_cleanup,
                )?,
                context: context.try_clone()?,
                panic: context.reserve_panic()?,
            },
        };
        origin
            .attach(environment.try_clone()?)
            .map_err(|(error, _)| error)?;
        Ok(admission)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Env>,
        context: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admission = Admission {
            entry: frames.reserve()?,
            controls: Controls {
                continuation: frames.reserve()?,
                resume: frames.reserve()?,
                terminal: frames.reserve()?,
                source: N::reserve(frames, storage, environment, context)?,
                context: context.try_clone()?,
                panic: context.reserve_panic()?,
            },
        };
        origin
            .attach(environment.try_clone()?)
            .map_err(|(error, _)| error)?;
        Ok(admission)
    }
    /// Start the description with its matching admission and result continuation.
    fn dispatch<V: Send + 'static>(
        self,
        admission: Self::Admission<V>,
        finish: Continuation<Self::Value, Self::Error>,
    ) -> Transition {
        Transition(Step::More(Once::prepared(
            admission.entry,
            Entry {
                description: self,
                controls: admission.controls,
                finish: finish.0,
            },
        )))
    }
}
