//! Environment-provided CPU and blocking job execution.

use crate::admission::CapacityPermit;
use crate::internal::destruction::MetadataLock;
use crate::internal::outcome;
use crate::internal::runtime::{self, Context, Finish, Step};
use crate::internal::runtime_storage::{FutureReservation, Once};
use crate::memory::{MemoryError, SharedFrameValue};
use crate::{Cancellation, Defect, Effect, EffectConstruction, Exit, LibraryDefect};
use std::future::poll_fn;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;
use std::task::{Poll, Waker};

/// Variants of job action used by job.
enum JobAction {
    Run(Cancellation),
    Lost,
}

#[derive(Default)]
struct JobSettlement {
    callback: Option<Box<dyn FnOnce() + Send>>,
    permit: Option<CapacityPermit>,
}

impl JobSettlement {
    fn finish(self) {
        if let Some(callback) = self.callback {
            callback();
        }
        drop(self.permit);
    }
}

/// Type alias for action in job.
type Action = Once<(JobAction, JobSettlement), ()>;
/// Typed pending job used by job.
struct PendingJob {
    cancellation: Cancellation,
    action: Action,
    settlement: JobSettlement,
}

/// An owned synchronous job with typed completion retained by Effect.
///
/// Execute on an independent worker, never inline during admission. `run`
/// consumes this guard, catches callback unwinds and skips already-cancelled
/// callbacks. Dropping an unexecuted guard settles its completion as a typed
/// ownership defect, after releasing callback captures. It is not cancellation.
#[must_use = "accepted jobs must remain owned through settlement"]
pub struct ScheduledJob {
    pending: Option<PendingJob>,
}

impl ScheduledJob {
    /// Run on the worker selected by the provider. No async executor is needed.
    /// Callback/capture failures enter the Effect outcome. An unwind from wake
    /// notification or destruction of an unobserved completed outcome is instead
    /// returned to the provider; it cannot change an already published outcome.
    ///
    /// # Returns
    /// Type: `Result<(), Defect>`.
    ///
    /// # Errors
    /// Returns a defect for an unwind at the worker boundary, such as notification or destruction of an unobserved outcome. An already published Effect outcome is unchanged.
    pub fn run(mut self) -> Result<(), Defect> {
        catch_unwind(AssertUnwindSafe(|| {
            if let Some(pending) = self.pending.take() {
                pending
                    .action
                    .call((JobAction::Run(pending.cancellation), pending.settlement));
            }
        }))
        .map_err(Defect::from_panic)
    }

    /// Register a callback invoked when the scheduled job reaches settlement.
    ///
    /// # Parameters
    /// - `action` (`impl FnOnce() + Send + 'static`): State transition selected for this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn on_settled(mut self, action: impl FnOnce() + Send + 'static) -> Self {
        if let Some(pending) = &mut self.pending {
            let previous = pending.settlement.callback.take();
            pending.settlement.callback = Some(Box::new(move || {
                if let Some(previous) = previous {
                    previous();
                }
                action();
            }));
        }
        self
    }

    pub(crate) fn with_permit(mut self, permit: CapacityPermit) -> Self {
        if let Some(pending) = &mut self.pending {
            pending.settlement.permit = Some(permit);
        }
        self
    }

    /// Inspect the derived cooperative token without selecting another provider.
    #[must_use]
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    pub fn is_cancelled(&self) -> bool {
        self.pending
            .as_ref()
            .is_some_and(|pending| pending.cancellation.is_requested())
    }

    /// Retire requested queued work without starting its user callback. If no
    /// request exists, leave the still-owned job unchanged.
    /// Some carries the same worker-boundary diagnostic as run and leaves this
    /// guard empty. None retains a job whose cancellation was not requested.
    ///
    /// # Returns
    /// Type: `Option<Result<(), Defect>>`.
    ///
    /// # Errors
    /// On cancellation, the inner result reports any worker-boundary defect.
    pub fn cancel_before_start(&mut self) -> Option<Result<(), Defect>> {
        if self.is_cancelled() {
            Some(
                Self {
                    pending: self.pending.take(),
                }
                .run(),
            )
        } else {
            None
        }
    }
}

impl Drop for ScheduledJob {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if let Some(pending) = self.pending.take() {
            // The loss outcome commits before notification. Drop has no result
            // channel for a panicking wake or unobserved payload destructor.
            if let Err(payload) = catch_unwind(AssertUnwindSafe(|| {
                pending.action.call((JobAction::Lost, pending.settlement))
            })) {
                crate::defect::retire_panic_payload(payload);
            }
        }
    }
}

/// CPU jobs supplied only through the current environment R.
///
/// Submission must return promptly without running user work or waiting for its
/// completion. Ok transfers ownership until run/cancel-before-start/drop. Err
/// rejects without starting and drops the job before returning. Admission and
/// actual worker limits are explicit provider policy. No fallback pool exists.
/// Queued cancellation may use `cancel_before_start`; running callbacks receive
/// cooperative cancellation and must return before Effect publishes settlement.
pub trait CpuExecutor: Send + Sync + 'static {
    /// # Parameters
    /// - `job` (`ScheduledJob`): Owned synchronous callback transferred to a provider.
    ///
    /// # Returns
    /// Type: `Result<(), Defect>`.
    ///
    /// # Errors
    /// Returns the provider's submission defect when admission is refused; the rejected job must be dropped without starting its callback.
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect>;
}

/// Selects the CPU job executor in an application environment.
pub trait HasCpuExecutor {
    /// Executor selected by this environment.
    type Executor: CpuExecutor + ?Sized;
    /// # Returns
    /// Type: `&Self::Executor`.
    fn cpu_executor(&self) -> &Self::Executor;
}

/// Blocking jobs have the same ownership/admission contract as `CpuExecutor`,
/// with a separately selected provider and capacity policy in R.
///
/// Providers must
/// not occupy async poll workers or hold CPU admission while waiting for I/O.
pub trait BlockingExecutor: Send + Sync + 'static {
    /// # Parameters
    /// - `job` (`ScheduledJob`): Owned synchronous callback transferred to a provider.
    ///
    /// # Returns
    /// Type: `Result<(), Defect>`.
    ///
    /// # Errors
    /// Returns the provider's submission defect when admission is refused; the rejected job must be dropped without starting its callback.
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect>;
}

/// Selects the blocking job executor in an application environment.
pub trait HasBlockingExecutor {
    /// Executor selected by this environment.
    type Executor: BlockingExecutor + ?Sized;
    /// # Returns
    /// Type: `&Self::Executor`.
    fn blocking_executor(&self) -> &Self::Executor;
}

/// Submits a scheduled job through the executor capability selected by `R`.
trait Capability<R> {
    ///
    /// # Type parameters
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `env` (`&R`): The environment supplying this operation's capabilities.
    /// - `job` (`ScheduledJob`): Owned synchronous callback transferred to a provider.
    ///
    /// # Returns
    /// Type: `Result<(), Defect>`.
    fn submit(env: &R, job: ScheduledJob) -> Result<(), Defect>;
}
/// Typed cpu used by job.
struct Cpu;
/// Typed blocking used by job.
struct Blocking;
impl<R: HasCpuExecutor> Capability<R> for Cpu {
    ///
    /// # Type parameters
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `env` (`&R`): The environment supplying this operation's capabilities.
    /// - `job` (`ScheduledJob`): Owned synchronous callback transferred to a provider.
    ///
    /// # Returns
    /// Type: `Result<(), Defect>`.
    fn submit(env: &R, job: ScheduledJob) -> Result<(), Defect> {
        env.cpu_executor().submit(job)
    }
}
impl<R: HasBlockingExecutor> Capability<R> for Blocking {
    ///
    /// # Type parameters
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `env` (`&R`): The environment supplying this operation's capabilities.
    /// - `job` (`ScheduledJob`): Owned synchronous callback transferred to a provider.
    ///
    /// # Returns
    /// Type: `Result<(), Defect>`.
    fn submit(env: &R, job: ScheduledJob) -> Result<(), Defect> {
        env.blocking_executor().submit(job)
    }
}

/// Typed completion used by job.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
struct Completion<A, E> {
    state: MetadataLock<CompletionState<A, E>>,
}
/// Typed completion state used by job.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
struct CompletionState<A, E> {
    outcome: Option<Exit<A, E>>,
    waiter: Option<Waker>,
}

enum CompletionOwner<A: Send + 'static, E: Send + 'static> {
    Ordinary(Arc<Completion<A, E>>),
    Stored(SharedFrameValue<Completion<A, E>>),
}

impl<A: Send + 'static, E: Send + 'static> CompletionOwner<A, E> {
    fn value(&self) -> &Completion<A, E> {
        match self {
            Self::Ordinary(value) => value,
            Self::Stored(value) => value.value(),
        }
    }
}
impl<A, E> Completion<A, E> {
    const fn new() -> Self {
        Self {
            state: MetadataLock::new(CompletionState {
                outcome: None,
                waiter: None,
            }),
        }
    }
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `outcome` (`Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `()`.
    fn publish(&self, outcome: Exit<A, E>) {
        let waiter = {
            let mut state = self.state.lock();
            state.outcome = Some(outcome);
            state.waiter.take()
        };
        // There is exactly one owned receiver. Remove its wake registration
        // before invocation, so a panicking waker cannot corrupt event bookkeeping.
        if let Some(waiter) = waiter {
            waiter.wake();
        }
    }
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Exit<A, E>`.
    /// Returns `Exit<A, E>`.
    async fn wait(&self) -> Exit<A, E> {
        poll_fn(|cx| {
            {
                let mut state = self.state.lock();
                if let Some(outcome) = state.outcome.take() {
                    return Poll::Ready(outcome);
                }
                if state
                    .waiter
                    .as_ref()
                    .is_some_and(|waiter| waiter.will_wake(cx.waker()))
                {
                    return Poll::Pending;
                }
            }
            let waiter = cx.waker().clone();
            let (result, retired) = self.state.with(|state| match state.outcome.take() {
                Some(outcome) => (Poll::Ready(outcome), Some(waiter)),
                None => (Poll::Pending, state.waiter.replace(waiter)),
            });
            drop(retired);
            result
        })
        .await
    }
}

/// Typed owner used by job.
struct Owner {
    cancellation: Cancellation,
    settled: bool,
}
impl Drop for Owner {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if !self.settled
            && let Err(payload) = catch_unwind(AssertUnwindSafe(|| self.cancellation.request()))
        {
            crate::defect::retire_panic_payload(payload);
        }
        self.cancellation.unlink();
    }
}

///
/// # Type parameters
/// - `A`: Successful application-value type.
/// - `E`: Expected application-error type.
///
/// # Parameters
/// - `callback` (`impl Send`): The callback invoked by this operation.
/// - `primary` (`Exit<A, E>`): The primary supplied to this operation.
///
/// # Returns
/// Type: `Exit<A, E>`.
/// Returns `Exit<A, E>`.
fn discarded<A, E>(callback: impl Send, primary: Exit<A, E>) -> Exit<A, E> {
    match catch_unwind(AssertUnwindSafe(|| drop(callback))) {
        Ok(()) => primary,
        Err(panic) => outcome::append_cleanup(primary, Exit::Die(Defect::from_panic(panic))),
    }
}

#[cfg(test)]
mod settlement_tests {
    use super::*;
    use crate::telemetry::counted_test_allocations;
    use crate::{
        AdmissionCapacity, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, ProviderAdmission,
    };
    use std::num::NonZeroUsize;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn provider_attaches_a_job_permit_without_allocating() -> Result<(), Box<dyn std::error::Error>>
    {
        let provider = ProviderAdmission::new(AdmissionCapacity::Bounded(NonZeroUsize::MIN));
        let callbacks = Arc::new(AtomicUsize::new(0));
        let settled = Arc::new(AtomicUsize::new(0));
        for run in [true, false] {
            let permit = provider.admit().map_err(|_| "provider admission refused")?;
            let published = provider.try_clone()?;
            let completions = Arc::clone(&settled);
            let settling = provider.try_clone()?;
            let calls = Arc::clone(&callbacks);
            let job = ScheduledJob {
                pending: Some(PendingJob {
                    cancellation: Cancellation::try_new()?,
                    action: Once::system(
                        move |(action, settlement): (JobAction, JobSettlement)| {
                            assert_eq!(matches!(action, JobAction::Run(_)), run);
                            settlement.finish();
                            assert_eq!(published.active(), 0);
                            completions.fetch_add(1, Ordering::SeqCst);
                        },
                    ),
                    settlement: JobSettlement::default(),
                }),
            }
            .on_settled(move || {
                assert_eq!(settling.active(), 1);
                calls.fetch_add(1, Ordering::SeqCst);
            });
            let diagnostics = Diagnostics::new(
                DiagnosticCapacity::Unbounded,
                DiagnosticOverflow::DiscardOldest,
            );
            let (job, allocations) = counted_test_allocations(|| permit.job(job, diagnostics));
            assert_eq!(allocations, 0);
            if run {
                job.run();
            } else {
                drop(job);
            }
            assert_eq!(provider.active(), 0);
        }
        assert_eq!(callbacks.load(Ordering::SeqCst), 2);
        assert_eq!(settled.load(Ordering::SeqCst), 2);
        Ok(())
    }
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `Send + Sync + 'static`.
/// - `C`: Stream chunk or item type. Additional bound: `Capability<R>`.
///
/// # Parameters
/// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
/// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
/// - `finish` (`Finish<A, E>`): Continuation receiving the complete terminal outcome.
/// - `callback` (`impl FnOnce(Cancellation) -> Exit<A, E> + Send + 'static`): The callback invoked by this operation.
///
/// # Returns
/// Type: `Step`.
/// Returns `Step`.
fn dispatch<A, E, R, C>(
    env: Arc<R>,
    context: impl std::borrow::Borrow<Context>,
    finish: Finish<A, E>,
    callback: impl FnOnce(Cancellation) -> Exit<A, E> + Send + 'static,
    captured: Option<OrdinaryJobContext>,
) -> Step
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    C: Capability<R>,
{
    let context: &Context = std::borrow::Borrow::borrow(&context);
    if context.frames().is_some() {
        return dispatch_stored::<A, E, R, C, _>(env, context, finish, None, || Ok(Some(callback)));
    }
    let captured = match captured {
        Some(captured) => captured,
        None => match OrdinaryJobContext::capture(context) {
            Ok(captured) => captured,
            Err(error) => return runtime::finish(finish, Exit::Die(Defect::from(error))),
        },
    };
    let completion = Arc::new(Completion::new());
    let completed = CompletionOwner::Ordinary(Arc::clone(&completion));
    let OrdinaryJobContext {
        captured,
        cancellation,
        worker_cancellation,
    } = captured;
    let owner = Owner {
        cancellation,
        settled: false,
    };
    let action = Once::system(job_action(callback, Arc::clone(&env), captured, completed));
    let submission = submit::<R, C>(&env, worker_cancellation, action);
    Step::suspended(Box::pin(async move {
        let result = wait_for_job(
            env,
            CompletionOwner::Ordinary(completion),
            owner,
            submission,
        )
        .await;
        runtime::finish(finish, result)
    }))
}

fn dispatch_stored<A, E, R, C, F>(
    env: Arc<R>,
    context: &Context,
    finish: Finish<A, E>,
    on_capacity: Option<fn(MemoryError) -> E>,
    claim: impl FnOnce() -> Result<Option<F>, MemoryError>,
) -> Step
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    C: Capability<R>,
    F: FnOnce(Cancellation) -> Exit<A, E> + Send + 'static,
{
    let refuse = |finish: Finish<A, E>, error| {
        finish
            .call(runtime::frame_capacity_failure(on_capacity, error))
            .unwrap_or(Step::Done)
    };
    let admitted = (|| {
        let captured = JobContext::capture(context)?;
        let pool = context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
        let action = pool.reserve()?;
        let future = FutureReservation::reserve(pool)?;
        let completion = pool.reserve()?.initialize_shared(Completion::new());
        let completed = completion.try_clone()?;
        let cancellation = context.reserve_linked_cancellation()?;
        let worker_cancellation = cancellation.try_clone()?;
        Ok::<_, MemoryError>((
            action,
            future,
            completion,
            completed,
            cancellation,
            worker_cancellation,
            captured,
        ))
    })();
    let (action, future, completion, completed, cancellation, worker_cancellation, captured) =
        match admitted {
            Ok(admitted) => admitted,
            Err(error) => return refuse(finish, error),
        };
    let callback = match claim() {
        Ok(Some(callback)) => callback,
        Ok(None) => {
            return future.complete(Exit::Die(LibraryDefect::JobCallbackConsumed.into()), finish);
        }
        Err(error) => return refuse(finish, error),
    };
    let action = Once::prepared(
        action,
        job_action(
            callback,
            Arc::clone(&env),
            captured,
            CompletionOwner::Stored(completed),
        ),
    );
    let owner = Owner {
        cancellation,
        settled: false,
    };
    let submission = submit::<R, C>(&env, worker_cancellation, action);
    future.start(
        move || wait_for_job(env, CompletionOwner::Stored(completion), owner, submission),
        finish,
    )
}

fn dispatch_once<A, E, R, C, F>(
    env: Arc<R>,
    context: Context,
    finish: Finish<A, E>,
    take: impl FnOnce() -> Option<F>,
) -> Step
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    C: Capability<R>,
    F: FnOnce(Cancellation) -> Exit<A, E> + Send + 'static,
{
    if context.frames().is_some() {
        return dispatch_stored::<A, E, R, C, _>(env, &context, finish, None, || Ok(take()));
    }
    let captured = match OrdinaryJobContext::capture(&context) {
        Ok(captured) => captured,
        Err(error) => return runtime::finish(finish, Exit::Die(Defect::from(error))),
    };
    match take() {
        Some(callback) => dispatch::<A, E, R, C>(env, context, finish, callback, Some(captured)),
        None => runtime::finish(finish, Exit::Die(LibraryDefect::JobCallbackConsumed.into())),
    }
}

struct OrdinaryJobContext {
    captured: JobContext,
    cancellation: Cancellation,
    worker_cancellation: Cancellation,
}
impl OrdinaryJobContext {
    fn capture(context: &Context) -> Result<Self, MemoryError> {
        let captured = JobContext::capture(context)?;
        let cancellation = context.cancellation.try_child()?;
        let worker_cancellation = cancellation.try_clone()?;
        Ok(Self {
            captured,
            cancellation,
            worker_cancellation,
        })
    }
}

struct JobContext {
    trace: crate::TraceContext,
    instrumentation: Option<runtime::OwnedPollInstrumentation>,
}
impl JobContext {
    fn capture(context: &Context) -> Result<Self, MemoryError> {
        Ok(Self {
            trace: context.trace.try_clone()?,
            instrumentation: context
                .instrumentation
                .as_ref()
                .map(runtime::OwnedPollInstrumentation::try_capture)
                .transpose()?,
        })
    }
}

fn job_action<A, E, R, F>(
    callback: F,
    job_env: Arc<R>,
    captured: JobContext,
    completed: CompletionOwner<A, E>,
) -> impl FnOnce((JobAction, JobSettlement)) + Send + 'static + use<A, E, R, F>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: FnOnce(Cancellation) -> Exit<A, E> + Send + 'static,
{
    // Accepted jobs retain their provider environment even if their awaiting
    // interpreter is abandoned. No second provider configuration is introduced.
    // Re-enter native context on the provider worker, rather than carrying a
    // thread-local guard across submission or awaiting the completion future.
    let JobContext {
        trace: native_trace,
        instrumentation,
    } = captured;
    move |(action, settlement)| {
        let outcome = match action {
            JobAction::Run(cancellation) if cancellation.is_requested() => {
                discarded(callback, Exit::Interrupted)
            }
            JobAction::Run(cancellation) => {
                catch_unwind(AssertUnwindSafe(|| match &instrumentation {
                    Some(hook) => hook
                        .with_scope(&native_trace, || callback(cancellation))
                        .unwrap_or_else(Exit::Die),
                    None => callback(cancellation),
                }))
                .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)))
            }
            JobAction::Lost => discarded(
                callback,
                Exit::Die(Defect::from(LibraryDefect::ScheduledJobDropped)),
            ),
        };
        let outcome = discarded(job_env, outcome);
        let outcome = match catch_unwind(AssertUnwindSafe(|| settlement.finish())) {
            Ok(()) => outcome,
            Err(panic) => outcome::append_cleanup(outcome, Exit::Die(Defect::from_panic(panic))),
        };
        completed.value().publish(outcome);
    }
}

fn submit<R, C: Capability<R>>(
    env: &R,
    cancellation: Cancellation,
    action: Action,
) -> Result<(), Defect> {
    let job = ScheduledJob {
        pending: Some(PendingJob {
            cancellation,
            settlement: JobSettlement::default(),
            action,
        }),
    };
    match catch_unwind(AssertUnwindSafe(|| C::submit(env, job))) {
        Ok(result) => result,
        Err(panic) => Err(Defect::from_panic(panic)),
    }
}

async fn wait_for_job<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    env: Arc<R>,
    completion: CompletionOwner<A, E>,
    mut owner: Owner,
    submission: Result<(), Defect>,
) -> Exit<A, E> {
    // Always await accepted work, including after a running callback receives
    // cancellation. Rejection/panic also waits for capture destruction.
    let completed = completion.value().wait().await;
    owner.settled = true;
    drop(owner);
    let result = match submission {
        Ok(()) => completed,
        Err(defect) => match completed {
            Exit::FinalizationFailed(mut details) => {
                details.primary = crate::PrimaryOutcome::Defected(defect);
                Exit::FinalizationFailed(details)
            }
            other @ (Exit::Success(_) | Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted) => {
                drop(other);
                Exit::Die(defect)
            }
        },
    };
    drop(env); // Keep the current environment/provider alive through settlement.
    result
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `Send + Sync + 'static`.
/// - `C`: Stream chunk or item type. Additional bound: `Capability<R>`.
///
/// # Parameters
/// - `callback` (`impl Fn(Cancellation) -> Exit<A, E> + Send + Sync + 'static`): The callback invoked by this operation.
///
/// # Returns
/// Type: `Effect<A, E, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn reusable<A, E, R, C>(
    callback: impl Fn(Cancellation) -> Exit<A, E> + Send + Sync + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    C: Capability<R>,
{
    let callback = Arc::new(callback);
    Effect::new(move |env, context, finish| {
        let callback = Arc::clone(&callback);
        dispatch::<A, E, R, C>(
            env,
            context,
            finish,
            move |cancellation| callback(cancellation),
            None,
        )
    })
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `Send + Sync + 'static`.
/// - `C`: Stream chunk or item type. Additional bound: `Capability<R>`.
///
/// # Parameters
/// - `callback` (`impl FnOnce(Cancellation) -> Exit<A, E> + Send + 'static`): The callback invoked by this operation.
///
/// # Returns
/// Type: `Effect<A, E, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn once<A, E, R, C>(
    callback: impl FnOnce(Cancellation) -> Exit<A, E> + Send + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    C: Capability<R>,
{
    let callback = MetadataLock::new(Some(callback));
    Effect::new(move |env, context, finish| {
        dispatch_once::<A, E, R, C, _>(env, context, finish, || callback.with(Option::take))
    })
}

fn try_once_stored<A, E, R, C, X>(
    storage: &EffectConstruction<R, E>,
    callback: impl FnOnce(Cancellation) -> Result<A, X> + Send + 'static,
    on_error: impl FnOnce(X) -> E + Send + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    C: Capability<R>,
{
    let capture = MetadataLock::new(Some((callback, on_error)));
    let on_capacity = storage.on_capacity;
    Effect::new_in(storage, move |env, context, finish| {
        dispatch_stored::<A, E, R, C, _>(env, &context, finish, Some(on_capacity), || {
            Ok(capture.with(Option::take).map(|(callback, on_error)| {
                move |cancel| match callback(cancel) {
                    Ok(value) => Exit::Success(value),
                    Err(error) => Exit::Fail(on_error(error)),
                }
            }))
        })
    })
}

impl<A, E, R> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasCpuExecutor + Send + Sync + 'static,
{
    /// Fresh results from a reusable worker callback. Captures are shared;
    /// result/error payloads are moved and need neither Clone nor Sync.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `callback` (`impl Fn(Cancellation) -> A + Send + Sync + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn cpu(callback: impl Fn(Cancellation) -> A + Send + Sync + 'static) -> Self {
        reusable::<A, E, R, Cpu>(move |cancel| Exit::Success(callback(cancel)))
    }
    /// Expected errors enter E; the callback and mapping run on the CPU worker.
    ///
    /// # Type parameters
    /// - `R`: Environment type.
    /// - `X`: Source error type mapped into the declared error channel.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `callback` (`impl Fn(Cancellation) -> Result<A, X> + Send + Sync + 'static`): The callback invoked by this operation.
    /// - `on_error` (`impl Fn(X) -> E + Send + Sync + 'static`): Callback that maps a source error into the declared error type.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn try_cpu<X>(
        callback: impl Fn(Cancellation) -> Result<A, X> + Send + Sync + 'static,
        on_error: impl Fn(X) -> E + Send + Sync + 'static,
    ) -> Self {
        reusable::<A, E, R, Cpu>(move |cancel| match callback(cancel) {
            Ok(value) => Exit::Success(value),
            Err(error) => Exit::Fail(on_error(error)),
        })
    }
    /// Consume an owned, potentially non-Sync callback once. Reuse reports
    /// `JobCallbackConsumed`; pre-cancelled execution does not consume it.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `callback` (`impl FnOnce(Cancellation) -> A + Send + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn cpu_once(callback: impl FnOnce(Cancellation) -> A + Send + 'static) -> Self {
        once::<A, E, R, Cpu>(move |cancel| Exit::Success(callback(cancel)))
    }
    /// Submit one fallible CPU callback through the environment’s CPU executor.
    ///
    /// # Type parameters
    /// - `R`: Environment type.
    /// - `X`: Source error type mapped into the declared error channel.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `callback` (`impl FnOnce(Cancellation) -> Result<A, X> + Send + 'static`): The callback invoked by this operation.
    /// - `on_error` (`impl FnOnce(X) -> E + Send + 'static`): Callback that maps a source error into the declared error type.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn try_cpu_once<X>(
        callback: impl FnOnce(Cancellation) -> Result<A, X> + Send + 'static,
        on_error: impl FnOnce(X) -> E + Send + 'static,
    ) -> Self {
        once::<A, E, R, Cpu>(move |cancel| match callback(cancel) {
            Ok(value) => Exit::Success(value),
            Err(error) => Exit::Fail(on_error(error)),
        })
    }

    /// Admit the worker controls before claiming a one-use CPU callback.
    pub fn try_cpu_once_with_storage<X>(
        storage: &EffectConstruction<R, E>,
        callback: impl FnOnce(Cancellation) -> Result<A, X> + Send + 'static,
        on_error: impl FnOnce(X) -> E + Send + 'static,
    ) -> Self {
        try_once_stored::<A, E, R, Cpu, X>(storage, callback, on_error)
    }
}

impl<A, E, R> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasBlockingExecutor + Send + Sync + 'static,
{
    /// Run a reusable blocking callback on the independently selected provider.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `callback` (`impl Fn(Cancellation) -> A + Send + Sync + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn blocking(callback: impl Fn(Cancellation) -> A + Send + Sync + 'static) -> Self {
        reusable::<A, E, R, Blocking>(move |cancel| Exit::Success(callback(cancel)))
    }
    /// Submit a reusable fallible blocking callback through the environment.
    ///
    /// # Type parameters
    /// - `R`: Environment type.
    /// - `X`: Source error type mapped into the declared error channel.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `callback` (`impl Fn(Cancellation) -> Result<A, X> + Send + Sync + 'static`): The callback invoked by this operation.
    /// - `on_error` (`impl Fn(X) -> E + Send + Sync + 'static`): Callback that maps a source error into the declared error type.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn try_blocking<X>(
        callback: impl Fn(Cancellation) -> Result<A, X> + Send + Sync + 'static,
        on_error: impl Fn(X) -> E + Send + Sync + 'static,
    ) -> Self {
        reusable::<A, E, R, Blocking>(move |cancel| match callback(cancel) {
            Ok(value) => Exit::Success(value),
            Err(error) => Exit::Fail(on_error(error)),
        })
    }

    /// Retain a reusable blocking callback and preadmit its interpreter and worker controls.
    pub fn try_blocking_with_storage<X>(
        storage: &EffectConstruction<R, E>,
        callback: impl Fn(Cancellation) -> Result<A, X> + Send + Sync + 'static,
        on_error: impl Fn(X) -> E + Send + Sync + 'static,
    ) -> Self {
        let retained = match storage.capture((callback, on_error)) {
            Ok(retained) => retained,
            Err(error) => return Self::construction_refused(storage, error),
        };
        let on_capacity = storage.on_capacity;
        Self::new_in(storage, move |env, context, finish| {
            dispatch_stored::<A, E, R, Blocking, _>(
                env,
                &context,
                finish,
                Some(on_capacity),
                || {
                    let retained = retained.try_clone()?;
                    Ok(Some(move |cancel| {
                        let (callback, on_error) = retained.value();
                        match callback(cancel) {
                            Ok(value) => Exit::Success(value),
                            Err(error) => Exit::Fail(on_error(error)),
                        }
                    }))
                },
            )
        })
    }
    /// Move owned input/captures without imposing Clone or Sync. A new recipe
    /// constructed inside each effect! run can consume a fresh callback.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `callback` (`impl FnOnce(Cancellation) -> A + Send + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn blocking_once(callback: impl FnOnce(Cancellation) -> A + Send + 'static) -> Self {
        once::<A, E, R, Blocking>(move |cancel| Exit::Success(callback(cancel)))
    }
    /// Submit one fallible blocking callback with owned captures.
    ///
    /// # Type parameters
    /// - `R`: Environment type.
    /// - `X`: Source error type mapped into the declared error channel.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `callback` (`impl FnOnce(Cancellation) -> Result<A, X> + Send + 'static`): The callback invoked by this operation.
    /// - `on_error` (`impl FnOnce(X) -> E + Send + 'static`): Callback that maps a source error into the declared error type.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn try_blocking_once<X>(
        callback: impl FnOnce(Cancellation) -> Result<A, X> + Send + 'static,
        on_error: impl FnOnce(X) -> E + Send + 'static,
    ) -> Self {
        once::<A, E, R, Blocking>(move |cancel| match callback(cancel) {
            Ok(value) => Exit::Success(value),
            Err(error) => Exit::Fail(on_error(error)),
        })
    }

    /// Claim a one-use synchronous callback only after its worker controls are admitted.
    pub fn try_blocking_once_with_storage<X>(
        storage: &EffectConstruction<R, E>,
        callback: impl FnOnce(Cancellation) -> Result<A, X> + Send + 'static,
        on_error: impl FnOnce(X) -> E + Send + 'static,
    ) -> Self {
        try_once_stored::<A, E, R, Blocking, X>(storage, callback, on_error)
    }
}

impl<A: Send + 'static, E: Send + 'static, R: HasCpuExecutor + Send + Sync + 'static>
    Effect<A, E, R>
{
    /// Explicit metadata travels with the selected worker job. No thread-local
    /// tracer state or second runtime configuration is installed.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `HasCpuExecutor + Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `callback` (`impl Fn(Cancellation, crate::TraceContext) -> A + Send + Sync + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn cpu_with_context(
        callback: impl Fn(Cancellation, crate::TraceContext) -> A + Send + Sync + 'static,
    ) -> Self {
        let callback = Arc::new(callback);
        Self::new(move |env, context, finish| {
            let callback = Arc::clone(&callback);
            let trace = match context.trace.try_clone() {
                Ok(trace) => trace,
                Err(error) => return runtime::finish(finish, Exit::Die(Defect::from(error))),
            };
            dispatch::<A, E, R, Cpu>(
                env,
                context,
                finish,
                move |cancel| Exit::Success(callback(cancel, trace)),
                None,
            )
        })
    }
    /// Submit CPU work with the current trace context attached.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `HasCpuExecutor + Send + Sync + 'static`.
    /// - `X`: Source error type mapped into the declared error channel.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `callback` (`impl Fn(Cancellation, crate::TraceContext) -> Result<A, X> + Send + Sync + 'static`): The callback invoked by this operation.
    /// - `on_error` (`impl Fn(X) -> E + Send + Sync + 'static`): Callback that maps a source error into the declared error type.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn try_cpu_with_context<X>(
        callback: impl Fn(Cancellation, crate::TraceContext) -> Result<A, X> + Send + Sync + 'static,
        on_error: impl Fn(X) -> E + Send + Sync + 'static,
    ) -> Self {
        let callback = Arc::new(callback);
        let on_error = Arc::new(on_error);
        Self::new(move |env, context, finish| {
            let callback = Arc::clone(&callback);
            let on_error = Arc::clone(&on_error);
            let trace = match context.trace.try_clone() {
                Ok(trace) => trace,
                Err(error) => return runtime::finish(finish, Exit::Die(Defect::from(error))),
            };
            dispatch::<A, E, R, Cpu>(
                env,
                context,
                finish,
                move |cancel| match callback(cancel, trace) {
                    Ok(value) => Exit::Success(value),
                    Err(error) => Exit::Fail(on_error(error)),
                },
                None,
            )
        })
    }
    /// Submit one owned CPU callback with its trace context.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `HasCpuExecutor + Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `callback` (`impl FnOnce(Cancellation, crate::TraceContext) -> A + Send + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn cpu_once_with_context(
        callback: impl FnOnce(Cancellation, crate::TraceContext) -> A + Send + 'static,
    ) -> Self {
        let candidate = MetadataLock::new(Some(callback));
        Self::new(move |env, context, finish| {
            let trace = match context.trace.try_clone() {
                Ok(trace) => trace,
                Err(error) => return runtime::finish(finish, Exit::Die(Defect::from(error))),
            };
            dispatch_once::<A, E, R, Cpu, _>(env, context, finish, || {
                candidate
                    .with(Option::take)
                    .map(|callback| move |cancel| Exit::Success(callback(cancel, trace)))
            })
        })
    }
}
impl<A: Send + 'static, E: Send + 'static, R: HasBlockingExecutor + Send + Sync + 'static>
    Effect<A, E, R>
{
    /// Submit blocking work with the current trace context attached.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `HasBlockingExecutor + Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `callback` (`impl Fn(Cancellation, crate::TraceContext) -> A + Send + Sync + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn blocking_with_context(
        callback: impl Fn(Cancellation, crate::TraceContext) -> A + Send + Sync + 'static,
    ) -> Self {
        let callback = Arc::new(callback);
        Self::new(move |env, context, finish| {
            let callback = Arc::clone(&callback);
            let trace = match context.trace.try_clone() {
                Ok(trace) => trace,
                Err(error) => return runtime::finish(finish, Exit::Die(Defect::from(error))),
            };
            dispatch::<A, E, R, Blocking>(
                env,
                context,
                finish,
                move |cancel| Exit::Success(callback(cancel, trace)),
                None,
            )
        })
    }
    /// Submit fallible blocking work with the current trace context.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `HasBlockingExecutor + Send + Sync + 'static`.
    /// - `X`: Source error type mapped into the declared error channel.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `callback` (`impl Fn(Cancellation, crate::TraceContext) -> Result<A, X> + Send + Sync + 'static`): The callback invoked by this operation.
    /// - `on_error` (`impl Fn(X) -> E + Send + Sync + 'static`): Callback that maps a source error into the declared error type.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn try_blocking_with_context<X>(
        callback: impl Fn(Cancellation, crate::TraceContext) -> Result<A, X> + Send + Sync + 'static,
        on_error: impl Fn(X) -> E + Send + Sync + 'static,
    ) -> Self {
        let callback = Arc::new(callback);
        let on_error = Arc::new(on_error);
        Self::new(move |env, context, finish| {
            let callback = Arc::clone(&callback);
            let on_error = Arc::clone(&on_error);
            let trace = match context.trace.try_clone() {
                Ok(trace) => trace,
                Err(error) => return runtime::finish(finish, Exit::Die(Defect::from(error))),
            };
            dispatch::<A, E, R, Blocking>(
                env,
                context,
                finish,
                move |cancel| match callback(cancel, trace) {
                    Ok(value) => Exit::Success(value),
                    Err(error) => Exit::Fail(on_error(error)),
                },
                None,
            )
        })
    }
    /// Submit one owned blocking callback with its trace context.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `HasBlockingExecutor + Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `callback` (`impl FnOnce(Cancellation, crate::TraceContext) -> A + Send + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn blocking_once_with_context(
        callback: impl FnOnce(Cancellation, crate::TraceContext) -> A + Send + 'static,
    ) -> Self {
        let candidate = MetadataLock::new(Some(callback));
        Self::new(move |env, context, finish| {
            let trace = match context.trace.try_clone() {
                Ok(trace) => trace,
                Err(error) => return runtime::finish(finish, Exit::Die(Defect::from(error))),
            };
            dispatch_once::<A, E, R, Blocking, _>(env, context, finish, || {
                candidate
                    .with(Option::take)
                    .map(|callback| move |cancel| Exit::Success(callback(cancel, trace)))
            })
        })
    }
}
