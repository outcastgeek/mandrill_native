//! Native task execution backed by an explicit provider handle.
//!
//! Pass a native runtime handle and diagnostics to [`NativeTasks::new`].
//! Expose the adapter from `R` through `effect::HasTaskSpawner` and supply
//! CPU, blocking, or clock providers in the same environment as needed.
//! When the application owns the runtime, obtain the handle from
//! `native_async_runtime::RuntimeOwner::handle` and retain the owner through
//! scope finalization. The owner calls `stop().wait().await` to drain accepted
//! work. When using a host-supplied handle, coordinate shutdown with its owner.

use effect::memory::{MemoryError, RunFrames};
use effect::{
    Cancellation, Defect, Diagnostics, Effect, Exit, HasCancellation, LibraryDefect, ScheduledTask,
    TaskSpawner, effect,
};
use futures_util::future::{Either, select};
use native_async_runtime::{AdmissionError, Completion, RuntimeHandle};
use std::convert::Infallible;
use std::future::Future;
use std::sync::Arc;

/// Native admission, settlement leases, and worker-local construction for prepared tasks.
mod prepared;
pub use prepared::{
    PreparedNativeRefusal, PreparedNativeSubmission, PreparedNativeSubmitter, PreparedNativeTasks,
    PreparedNativeWork,
};

/// The native owner retains shutdown authority. This adapter only submits.
#[derive(Clone)]
pub struct NativeTasks {
    /// Caller-selected native runtime handle used for task admission.
    handle: RuntimeHandle,
    /// Independent sink receiving provider or instrumentation failures.
    diagnostics: Diagnostics,
}
impl NativeTasks {
    /// Prepare the compatible physical task path. This is not the ordinary
    /// native/Tokio submit API with a quota wrapped around it. Creation remains
    /// worker-local; native parent/service stop/drain includes accepted work.
    ///
    /// # Errors
    /// Returns a startup error for insufficient native workers, refused regional
    /// layouts or storage, or physical worker startup failure.
    pub fn prepare<C, F, T, D>(
        handle: RuntimeHandle,
        memory: &effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
        capacity: usize,
        envelope: effect::prepared_provider::ProviderNativeEnvelope,
    ) -> Result<PreparedNativeTasks<C, F, T, D>, effect::prepared_provider::ProviderStartupError>
    where
        C: FnOnce(effect::prepared_provider::PreparedCancellation) -> F + Send + 'static,
        F: Future<Output = T> + Send + 'static,
        T: Send + 'static,
        D: effect::prepared_provider::ProviderWorkingSet,
    {
        PreparedNativeTasks::prepare(handle, memory, region, capacity, envelope)
    }
    /// Construct a `NativeTasks` from its required inputs and explicit policies.
    ///
    /// # Parameters
    /// - `handle` (`RuntimeHandle`): Owned or borrowed capability handle kept live through this operation.
    /// - `diagnostics` (`Diagnostics`): Separate sink for instrumentation or provider failures.
    ///
    /// # Returns
    /// Type: `Result<Self, Defect>`.
    ///
    /// # Errors
    /// Returns a provider-workers-insufficient defect if the supplied runtime
    /// has fewer than two workers.
    pub fn new(handle: RuntimeHandle, diagnostics: Diagnostics) -> Result<Self, Defect> {
        if handle.worker_count() <= std::num::NonZeroUsize::MIN.get() {
            return Err(Defect::from(LibraryDefect::ProviderWorkersInsufficient));
        }
        Ok(Self {
            handle,
            diagnostics,
        })
    }
}
impl TaskSpawner for NativeTasks {
    ///
    /// # Parameters
    /// - `task` (`ScheduledTask`): The task supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<(), Defect>`.
    fn spawn(&self, task: ScheduledTask) -> Result<(), Defect> {
        let diagnostics = self.diagnostics.clone();
        self.handle
            .submit_future(
                async move {
                    task.await;
                    Ok::<(), Defect>(())
                },
                move |completion| match completion {
                    Completion::Success(()) => {}
                    Completion::Failure(defect) => diagnostics.record(defect),
                    Completion::Panicked => {
                        diagnostics.record(Defect::from(LibraryDefect::NativeCompletionPanicked));
                    }
                },
            )
            .map_err(|error| {
                Defect::from(match error {
                    AdmissionError::Saturated => LibraryDefect::ProviderCapacityFull,
                    AdmissionError::Stopping => LibraryDefect::ProviderClosed,
                })
            })
    }
}
/// Request translation is persistent and bidirectional while the owned workflow
/// runs. Neither token is given another owner's private terminal authority.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
///
/// # Parameters
/// - `native` (`Arc<native_async_runtime::Cancellation>`): The native supplied to this operation.
/// - `effect` (`Cancellation`): The effect supplied to this operation.
/// - `work` (`impl Future<Output = Exit<A, E>>`): The work supplied to this operation.
///
/// # Returns
/// Type: `Exit<A, E>`.
pub async fn linked<A, E>(
    native: Arc<native_async_runtime::Cancellation>,
    effect: Cancellation,
    work: impl Future<Output = Exit<A, E>>,
) -> Exit<A, E> {
    if forward_requests(&native, &effect) {
        return work.await;
    }
    match effect.try_cancelled() {
        Ok(cancelled) => linked_wait(&native, &effect, work, cancelled).await,
        Err(error) => Exit::Die(Defect::from(error)),
    }
}

/// Forward already visible cancellation requests in both directions; report whether Effect cancellation is requested.
fn forward_requests(native: &native_async_runtime::Cancellation, effect: &Cancellation) -> bool {
    if native.is_cancelled() {
        let _ = effect.request();
    }
    if effect.is_requested() {
        let _ = native.request();
        true
    } else {
        false
    }
}

/// Drive owned work to completion while forwarding the first cancellation request across the native and Effect tokens.
async fn linked_wait<A, E>(
    native: &native_async_runtime::Cancellation,
    effect: &Cancellation,
    work: impl Future<Output = Exit<A, E>>,
    cancelled: impl Future<Output = ()>,
) -> Exit<A, E> {
    if forward_requests(native, effect) {
        return work.await;
    }
    let requests = async {
        match select(
            std::pin::pin!(native.cancelled()),
            std::pin::pin!(cancelled),
        )
        .await
        {
            Either::Left(((), _)) => {
                let _ = effect.request();
            }
            Either::Right(((), _)) => {
                let _ = native.request();
            }
        }
    };
    match select(std::pin::pin!(work), std::pin::pin!(requests)).await {
        Either::Left((outcome, _)) => outcome,
        Either::Right(((), remaining)) => remaining.await,
    }
}
/// Submit an Effect and its selected environment to the existing native runtime.
///
/// Admission refusal is returned before the program is executed. After
/// admission, the provider owns the run and links both cancellation tokens.
/// The completion callback receives the full Effect exit, including any
/// cleanup failure. The caller retains native shutdown and join authority.
/// Use [`PreparedNativeSubmitter::reserve`] for a caller-owned prepared receipt.
///
/// # Errors
/// Returns native admission refusal if service or parent capacity is full
/// or stopping. The program and completion callback are not invoked on refusal.
pub fn submit_effect<A, E, R>(
    handle: &RuntimeHandle,
    native: Arc<native_async_runtime::Cancellation>,
    program: Effect<A, E, R>,
    env: Arc<R>,
    done: impl FnOnce(Exit<A, E>) + Send + 'static,
) -> Result<(), AdmissionError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasCancellation + Send + Sync + 'static,
{
    submit_linked(
        handle,
        native,
        env,
        None,
        move |env| {
            effect! { run_cancellable; program: &program, environment: env, }
        },
        done,
    )
}

/// Submit a frame-backed Effect through the same native cancellation and
/// completion boundary.
///
/// Work and cleanup use the supplied frame pools, with
/// observer admission before the program enters the interpreter.
///
/// # Errors
/// Returns native admission refusal if service or parent capacity is full
/// or stopping. Interpreter capacity failures after admission reach the
/// completion callback through the selected capacity mapper.
pub fn submit_effect_with_frames<A, E, R>(
    handle: &RuntimeHandle,
    native: Arc<native_async_runtime::Cancellation>,
    program: Effect<A, E, R>,
    env: Arc<R>,
    frames: RunFrames,
    on_capacity: fn(MemoryError) -> E,
    done: impl FnOnce(Exit<A, E>) + Send + 'static,
) -> Result<(), AdmissionError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasCancellation + Send + Sync + 'static,
{
    submit_linked(
        handle,
        native,
        env,
        Some(on_capacity),
        move |env| program.run_cancellable_with_frames(env, frames),
        done,
    )
}

/// Admit native work, reserve its cancellation observer when required, and translate native completion into an Effect exit.
fn submit_linked<A, E, R, F>(
    handle: &RuntimeHandle,
    native: Arc<native_async_runtime::Cancellation>,
    env: Arc<R>,
    on_capacity: Option<fn(MemoryError) -> E>,
    run: impl FnOnce(Arc<R>) -> F + Send + 'static,
    done: impl FnOnce(Exit<A, E>) + Send + 'static,
) -> Result<(), AdmissionError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasCancellation + Send + Sync + 'static,
    F: Future<Output = Exit<A, E>> + Send + 'static,
{
    handle.submit(
        native,
        move |native| async move {
            let cancellation = env.cancellation();
            let outcome = if let Some(on_capacity) = on_capacity {
                if forward_requests(&native, cancellation) {
                    run(Arc::clone(&env)).await
                } else {
                    match cancellation.reserve_prepared_wait_owned() {
                        Ok(wait) => {
                            linked_wait(&native, cancellation, run(Arc::clone(&env)), wait.wait())
                                .await
                        }
                        Err(error) => Exit::Fail(on_capacity(error)),
                    }
                }
            } else if forward_requests(&native, cancellation) {
                run(Arc::clone(&env)).await
            } else {
                match cancellation.try_cancelled() {
                    Ok(cancelled) => {
                        linked_wait(&native, cancellation, run(Arc::clone(&env)), cancelled).await
                    }
                    Err(error) => Exit::Die(Defect::from(error)),
                }
            };
            Ok::<_, Infallible>(outcome)
        },
        move |completion| {
            done(match completion {
                Completion::Success(outcome) => outcome,
                Completion::Failure(never) => match never {},
                Completion::Panicked => {
                    Exit::Die(Defect::from(LibraryDefect::NativeCompletionPanicked))
                }
            });
        },
    )
}

/// Preserve all five exit families at a native boundary. The consumer chooses
/// its payload/ABI representation and handles cleanup details explicitly.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `T`: Value or item type.
///
/// # Parameters
/// - `outcome` (`Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
/// - `success` (`impl FnOnce(A) -> T`): Successful application value or its codec.
/// - `fail` (`impl FnOnce(E) -> T`): The fail supplied to this operation.
/// - `die` (`impl FnOnce(Defect) -> T`): The die supplied to this operation.
/// - `interrupted` (`impl FnOnce() -> T`): The interrupted supplied to this operation.
/// - `cleanup` (`impl FnOnce(effect::Finalization<E>) -> T`): The cleanup supplied to this operation.
///
/// # Returns
/// Type: `T`.
pub fn complete<A, E, T>(
    outcome: Exit<A, E>,
    success: impl FnOnce(A) -> T,
    fail: impl FnOnce(E) -> T,
    die: impl FnOnce(Defect) -> T,
    interrupted: impl FnOnce() -> T,
    cleanup: impl FnOnce(effect::Finalization<E>) -> T,
) -> T {
    match outcome {
        Exit::Success(value) => success(value),
        Exit::Fail(error) => fail(error),
        Exit::Die(defect) => die(defect),
        Exit::Interrupted => interrupted(),
        Exit::FinalizationFailed(details) => cleanup(details),
    }
}
