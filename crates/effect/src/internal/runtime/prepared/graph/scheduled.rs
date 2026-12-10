//! R-selected physical native scheduling with recursively reserved typed payload,
//! provider queue/result/cancel records, D/diagnostics and final output transfer.
use super::future::{FutureContext, context_shape, reserve_context};
use super::{
    Bytes, Consume, Continuation, Defect, Demand, Description, Environment, Exit, Finish,
    FramePool, FrameReservation, MemoryError, Once, PhantomData, PreparedMemory,
    PreparedOutputOwnerReservation, PreparedRunContext, RegionId, Spec, Step, Transition,
    native_origins_shape, output_origin_reserve, output_origin_shape, output_owner_shape,
};
use crate::internal::runtime::DriveContext;
use crate::internal::runtime_storage::Pending;
use crate::prepared_provider::{
    GraphRetirement, GraphRetirementReservation, HasGraphRetirement, HasPreparedProvider,
    PreparedCancellation, PreparedProviderConstruction, PreparedProviderOutputLease,
    PreparedReceipt, PreparedTaskFuture, ProviderRefusal, RetiringProviderWorkingSet,
};
use std::future::{Future, Ready};
use std::pin::Pin;
use std::task::{Context as TaskContext, Poll};

/// Provider working set selected by the description and provider key.
type Budget<R, A, E, K> = <R as HasPreparedProvider<A, E, K>>::WorkingSet;
/// Concrete prepared future submitted to the selected provider.
type Job<A, E> = PreparedTaskFuture<A, E>;
/// Provider entry owner retaining the submitted operation until retirement.
type Lease<R, A, E, K> = PreparedProviderOutputLease<Job<A, E>, Exit<A, E>, Budget<R, A, E, K>>;
/// Provider receipt specialized for the admitted job and its outcome.
type Receipt<R, A, E, K> = PreparedReceipt<Job<A, E>, Exit<A, E>, Budget<R, A, E, K>>;
/// Output transfer and retention controls carried by the operation.
type Ownership<R, A, E, K, V> = PreparedOutputOwnerReservation<Lease<R, A, E, K>, V, E>;
/// Provider construction backing specialized for this operation.
type Preparation<R, A, E, K> = PreparedProviderConstruction<A, E, Budget<R, A, E, K>>;
/// Source from which provider construction receives its backing.
type PreparationSource<R, A, E, K> =
    super::super::construction::ConstructionValue<Preparation<R, A, E, K>>;
/// Type relationship retained by the corresponding executable description.
type Types<P, A, E, R, K> = fn() -> (P, A, E, R, K);
/// Description submitting a concrete native task through its selected prepared provider.
pub struct Scheduled<F, P, A, E, R, K, const RETIRING: bool = false> {
    /// Callback that constructs the next concrete operation.
    factory: F,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<Types<P, A, E, R, K>>,
}
// Only the retaining factory receives a prepared native context.
/// Contract reserving native task and retirement state before starting scheduled work.
pub trait ScheduledFactory<R: Send + Sync + 'static, E: Send + 'static, P, const RETIRING: bool>:
    Send + 'static
{
    /// Ordinary native execution context representation.
    type Native: Send + 'static;

    /// Reserve the ownership state required to retire the native scheduled task.
    fn reserve_retirement(env: &R) -> Result<Option<GraphRetirementReservation>, MemoryError>;
    /// Reserve concrete native task storage before submitting work to the provider.
    fn reserve_native<V: Send + 'static>(
        frames: &FramePool<'static>,
        worker: &PreparedRunContext<V, E>,
    ) -> Result<Self::Native, MemoryError>;
    /// Start the concrete native task using previously reserved provider and retirement ownership.
    fn start(self, environment: Environment<R>, native: Self::Native) -> P;
}
impl<F, R, E, P> ScheduledFactory<R, E, P, false> for F
where
    R: Send + Sync + 'static,
    E: Send + 'static,
    F: FnOnce(Environment<R>, FutureContext<E>) -> P + Send + 'static,
{
    /// Native carrier used to execute the selected operation.
    type Native = FutureContext<E>;

    /// Reserve the controls needed to retire this state.
    fn reserve_retirement(_: &R) -> Result<Option<GraphRetirementReservation>, MemoryError> {
        Ok(None)
    }
    /// Admit the backing used by the native operation.
    fn reserve_native<V: Send + 'static>(
        frames: &FramePool<'static>,
        worker: &PreparedRunContext<V, E>,
    ) -> Result<Self::Native, MemoryError> {
        reserve_context(frames, worker)
    }
    /// Start the operation with its admitted state.
    fn start(self, environment: Environment<R>, native: Self::Native) -> P {
        self(environment, native)
    }
}
impl<F, R, A, E> ScheduledFactory<R, E, Ready<Exit<A, E>>, true> for F
where
    R: HasGraphRetirement + Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    F: FnOnce(Environment<R>) -> Ready<Exit<A, E>> + Send + 'static,
{
    /// Native carrier used to execute the selected operation.
    type Native = ();

    /// Reserve the controls needed to retire this state.
    fn reserve_retirement(env: &R) -> Result<Option<GraphRetirementReservation>, MemoryError> {
        env.reserve_graph_retirement().map(Some)
    }
    /// Admit the backing used by the native operation.
    fn reserve_native<V: Send + 'static>(
        _: &FramePool<'static>,
        _: &PreparedRunContext<V, E>,
    ) -> Result<Self::Native, MemoryError> {
        Ok(())
    }
    /// Start the operation with its admitted state.
    fn start(self, environment: Environment<R>, (): ()) -> Ready<Exit<A, E>> {
        self(environment)
    }
}

/// # Safety
/// The synchronous factory and its captures must retain their input backing
/// through worker and working-set teardown, including driver abandonment.
/// No outcome or side effect may depend on provider-owned backing after
/// settlement.
pub unsafe fn scheduled_retiring<F, A, E, R, K>(
    factory: F,
) -> Scheduled<F, Ready<Exit<A, E>>, A, E, R, K, true>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K> + HasGraphRetirement,
    Budget<R, A, E, K>: RetiringProviderWorkingSet,
    K: Send + 'static,
    F: FnOnce(Environment<R>) -> Ready<Exit<A, E>> + Send + 'static,
{
    Scheduled {
        factory,
        marker: PhantomData,
    }
}
/// Construct a scheduled graph description with the explicitly selected prepared provider.
#[must_use]
pub fn scheduled<F, P, A, E, R, K>(factory: F) -> Scheduled<F, P, A, E, R, K>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
    F: FnOnce(Environment<R>, FutureContext<E>) -> P + Send + 'static,
    P: Future<Output = Exit<A, E>> + Send + 'static,
{
    Scheduled {
        factory,
        marker: PhantomData,
    }
}
/// Concrete task state retained by the native execution owner.
struct NativeTask<
    F: ScheduledFactory<R, E, P, RETIRING>,
    P,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    V: Send + 'static,
    const RETIRING: bool,
> {
    /// Callback that constructs the next concrete operation.
    factory: Option<F>,
    /// Future retained until the active step can make progress.
    pending: Option<P>,
    /// Environment retained for the duration of this operation.
    environment: Option<Environment<R>>,
    /// State retained for the current native operation.
    native: Option<F::Native>,
    /// Cancellation source or link selected for this operation.
    cancellation: PreparedCancellation,
    /// Trace and instrumentation selected while polling this operation.
    poll_context: crate::internal::runtime::PollContext,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, E>,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> A>,
}
impl<F, P, A, E, R, V, const RETIRING: bool> Future for NativeTask<F, P, A, E, R, V, RETIRING>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    V: Send + 'static,
    F: ScheduledFactory<R, E, P, RETIRING>,
    P: Future<Output = Exit<A, E>>,
{
    /// Value returned when the operation completes.
    type Output = Exit<A, E>;
    /// Poll the active state, retaining unfinished work for the next wake.
    fn poll(self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<Self::Output> {
        // SAFETY: payload placed once in its typed stable frame. Only pending
        // is structurally pinned; factory/control Options are never projected.
        let Self {
            factory,
            pending,
            environment,
            native,
            cancellation,
            poll_context,
            context,
            ..
        } = unsafe { self.get_unchecked_mut() };
        // Worker polling is independent of the parent trampoline. Enter here
        // on every poll, including the first factory and interrupted outcomes.
        let trace = match poll_context.trace.borrow() {
            Ok(trace) => trace,
            Err(error) => return Poll::Ready(context.publish(Exit::Die(Defect::from(error)))),
        };
        let mut run = || {
            if cancellation.is_requested() {
                let _ = context.request_cancellation();
            }
            if pending.is_none() {
                context.root.contexts.protected_failure(context.id, false);
                if context.is_cancelled() {
                    return Poll::Ready(Exit::Interrupted);
                }
                let (Some(factory), Some(environment), Some(native)) =
                    (factory.take(), environment.take(), native.take())
                else {
                    return Poll::Ready(Exit::Die(Defect::from(
                        crate::LibraryDefect::FutureFactoryConsumed,
                    )));
                };
                // The factory runs on the selected worker after native context entry.
                *pending = Some(factory.start(environment, native));
            }
            let Some(pending) = pending.as_mut() else {
                return Poll::Pending;
            };
            // SAFETY: the pending field is stable and never moved after first poll.
            let result = unsafe { Pin::new_unchecked(pending) }.poll(cx);
            context.acknowledge_clock();
            result.map(|exit| context.publish(exit))
        };
        if let Some(hook) = &poll_context.instrumentation {
            return match hook.with_scope(trace, run) {
                Ok(polled) => polled,
                Err(defect) => Poll::Ready(context.publish(Exit::Die(defect))),
            };
        }
        if let Some((hook, trace)) = context.prepared_instrumentation() {
            return match hook.with_scope(trace, run) {
                Ok(polled) => polled,
                Err(defect) => Poll::Ready(context.publish(Exit::Die(defect))),
            };
        }
        run()
    }
}
/// Retained scheduling controls needed to poll, cancel and settle native work.
pub struct Controls<
    F: ScheduledFactory<R, E, P, RETIRING>,
    P: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
    V: Send + 'static,
    const RETIRING: bool,
> {
    /// Future retained until the active step can make progress.
    pending: FrameReservation<'static, Await<A, E, R, K, V>>,
    /// Owned data retained until consumed or retired.
    payload: FrameReservation<'static, NativeTask<F, P, A, E, R, V, RETIRING>>,
    /// Provider admission state retained before submission.
    preparation: PreparationSource<R, A, E, K>,
    /// Ownership transferred between the runtime and provider.
    handoff: Handoff<R, A, E, K, V>,
    /// Environment retained for the duration of this operation.
    environment: Environment<R>,
    /// State retained for the current native operation.
    native: F::Native,
    /// Cancellation source or link selected for this operation.
    cancellation: Option<crate::PreparedCancellationWait<V, E>>,
    /// Retained worker state for the scheduled operation.
    worker: PreparedRunContext<V, E>,
    /// Trace and instrumentation selected while polling this operation.
    poll_context: crate::internal::runtime::PollContext,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, E>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Ownership state of the result while it is transferred.
#[allow(clippy::large_enum_variant)] // Both branches use prepared inline storage.
enum Handoff<
    R: HasPreparedProvider<A, E, K>,
    A: Send + 'static,
    E: Send + 'static,
    K,
    V: Send + 'static,
> {
    /// Retain selected origin snapshots through provider execution.
    Retain {
        /// Captured state used when executing or restoring this context.
        snapshot: super::super::OriginSnapshotReservation<V, E>,
        /// Retained failure-origin owners needed for this operation.
        origins: super::super::NativeGraphOrigins<Budget<R, A, E, K>>,
        /// Retained ownership that outlives the active execution phase.
        ownership: Ownership<R, A, E, K, V>,
    },
    /// Retire graph ownership instead of exposing it through the result.
    Retire(
        #[doc = "Backing reserved before committing graph retirement."] GraphRetirementReservation,
    ),
}
/// Concrete per-invocation reservations for scheduled execution.
pub struct Admission<
    F: ScheduledFactory<R, E, P, RETIRING>,
    P: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
    V: Send + 'static,
    const RETIRING: bool,
> {
    /// Concrete operation to execute or retain through settlement.
    operation: FrameReservation<'static, Operation<F, P, A, E, R, K, V, RETIRING>>,
    /// Admitted controls carried into the next execution phase.
    controls: Controls<F, P, A, E, R, K, V, RETIRING>,
}
/// Retained operation and controls needed for the next runtime transition.
struct Operation<
    F: ScheduledFactory<R, E, P, RETIRING>,
    P: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
    V: Send + 'static,
    const RETIRING: bool,
> {
    /// Concrete executable description selected for this phase.
    description: Scheduled<F, P, A, E, R, K, RETIRING>,
    /// Concrete reservations retained until execution or abandonment.
    admission: Controls<F, P, A, E, R, K, V, RETIRING>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<A, E>,
}
/// Owns the observation state while an operation waits for completion.
struct Await<
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
    V: Send + 'static,
> {
    /// Cancellation source or link selected for this operation.
    cancellation: Option<crate::PreparedCancellationWait<V, E>>,
    /// Continuation that receives the completed operation outcome.
    finish: Option<Finish<A, E>>,
    /// Retained ownership that outlives the active execution phase.
    ownership: Option<Ownership<R, A, E, K, V>>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, E>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
    // Abandon the observer before releasing any live receipt.
    /// Backing retained for cleanup before owner retirement.
    retirement: Option<GraphRetirement>,
    /// Completed exit retained until it is transferred.
    settled_exit: Option<Exit<A, E>>,
    // Last: native waiter/capture descendants retire before this entry/D.
    /// Provider receipt retaining the submitted operation.
    receipt: Option<Receipt<R, A, E, K>>,
}
// No field is structurally pinned: all payloads live in separately retained
// stable cells, and these fields are only movable observation/control handles.
impl<
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
    V: Send + 'static,
> Unpin for Await<A, E, R, K, V>
{
}
impl<A, E, R, K, V> Future for Await<A, E, R, K, V>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
    V: Send + 'static,
{
    /// Value returned when the operation completes.
    type Output = Step;
    /// Poll the active state, retaining unfinished work for the next wake.
    fn poll(mut self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<Step> {
        let cancelled = self.receipt.is_some()
            && self
                .cancellation
                .as_mut()
                .is_some_and(|wait| Pin::new(wait).poll(cx).is_ready());
        if let Some(receipt) = self.receipt.as_mut() {
            if cancelled {
                receipt.request_cancel();
            }
            if receipt.poll_final(cx).is_pending() {
                self.context.acknowledge_clock();
                return Poll::Pending;
            }
            let Some(receipt) = self.receipt.take() else {
                return Poll::Ready(Step::Done);
            };
            // SAFETY: the sole graph receipt is private and finally settled.
            let output = unsafe { receipt.into_owned_for_graph() };
            let panic = self.panic.take();
            if self.retirement.is_some() {
                // SAFETY: only scheduled_retiring installs this observer. Its
                // caller guarantees that outcomes and side effects cannot
                // escape provider backing.
                self.settled_exit = Some(unsafe { output.take_retiring_exit(panic) });
            } else if let (Some(ownership), Some(finish)) =
                (self.ownership.take(), self.finish.take())
            {
                return Poll::Ready(output.handoff_exit(ownership, &self.context, panic, finish));
            } else {
                return Poll::Ready(Step::Done);
            }
        }
        if let Some(retirement) = &self.retirement {
            if retirement.poll(cx).is_pending() {
                self.context.acknowledge_clock();
                return Poll::Pending;
            }
            drop(self.retirement.take());
            if let (Some(exit), Some(finish)) = (self.settled_exit.take(), self.finish.take()) {
                let next = finish
                    .call(self.context.publish(exit))
                    .unwrap_or(Step::Done);
                return Poll::Ready(next);
            }
        }
        Poll::Ready(Step::Done)
    }
}
impl<F, P, A, E, R, K, V, const RETIRING: bool> Consume<(), Step>
    for Operation<F, P, A, E, R, K, V, RETIRING>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
    V: Send + 'static,
    F: ScheduledFactory<R, E, P, RETIRING>,
    P: Future<Output = Exit<A, E>> + Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let Controls {
            pending,
            payload,
            preparation,
            handoff,
            environment,
            native,
            cancellation,
            worker,
            poll_context,
            context,
            panic,
            ..
        } = self.admission;
        let Ok(PreparedProviderConstruction {
            submission,
            diagnostics,
            retention: _retention,
        }) = preparation.take()
        else {
            return self
                .finish
                .call(Exit::Die(Defect::from(
                    crate::LibraryDefect::PreparedConstructionUnbound,
                )))
                .unwrap_or(Step::Done);
        };
        let (submission, ownership, retirement) = match handoff {
            Handoff::Retain {
                snapshot,
                origins,
                ownership,
            } => {
                snapshot.bind();
                submission.install_graph_origins(origins);
                (submission, Some(ownership), None)
            }
            Handoff::Retire(reservation) => {
                let (submission, observer) = submission.with_graph_retirement(reservation);
                (submission, None, Some(observer))
            }
        };
        // Later local than the guards: captures retire before D on cancellation.
        let factory = self.description.factory;
        if context.is_cancelled() {
            return self.finish.call(Exit::Interrupted).unwrap_or(Step::Done);
        }
        let receipt = submission.submit_graph(diagnostics, move |_, cancellation| {
            PreparedTaskFuture::place(
                payload,
                NativeTask {
                    factory: Some(factory),
                    pending: None,
                    environment: Some(environment),
                    native: Some(native),
                    cancellation,
                    poll_context,
                    context: worker,
                    marker: PhantomData,
                },
            )
        });
        match receipt {
            Ok(receipt) => Step::Suspended(Pending::prepared(
                pending,
                Await::<A, E, R, K, V> {
                    receipt: Some(receipt),
                    cancellation,
                    ownership,
                    retirement,
                    settled_exit: None,
                    finish: Some(self.finish),
                    context,
                    panic,
                },
            )),
            // Physical reservation guarantees a queue cell; this is an internal
            // invariant, NOT the typed pre-execution capacity refusal path.
            Err(_) => self
                .finish
                .call(Exit::Die(Defect::from(
                    crate::LibraryDefect::PreparedProviderHandoffRefused,
                )))
                .unwrap_or(Step::Done),
        }
    }
}
/// Publish a prepared scheduling refusal through the expected error channel.
const fn memory_refusal(error: ProviderRefusal) -> MemoryError {
    match error {
        ProviderRefusal::Memory(error) => error,
        ProviderRefusal::Closed => MemoryError::Closed,
        ProviderRefusal::InvalidEnvelope | ProviderRefusal::InsufficientWorkers => {
            MemoryError::UnsupportedRunContract
        }
    }
}
impl<F, P, A, E, R, K, const RETIRING: bool> Description for Scheduled<F, P, A, E, R, K, RETIRING>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
    F: ScheduledFactory<R, E, P, RETIRING>,
    P: Future<Output = Exit<A, E>> + Send + 'static,
{
}
impl<F, P, A, E, R, K, const RETIRING: bool> Spec for Scheduled<F, P, A, E, R, K, RETIRING>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
    F: ScheduledFactory<R, E, P, RETIRING>,
    P: Future<Output = Exit<A, E>> + Send + 'static,
{
    /// Success value produced by this description.
    type Value = A;
    /// Expected failure type carried by this description.
    type Error = E;
    /// Environment required by this description.
    type Env = R;
    /// Reusable provisioned backing required by this description.
    type Storage = ();
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = Admission<F, P, A, E, R, K, V, RETIRING>;
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        _memory: &PreparedMemory<'static>,
        _region: RegionId,
        _capacity: usize,
        _frames: &FramePool<'static>,
        cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<(), MemoryError> {
        let _ = cleanup;
        if RETIRING && <R as HasPreparedProvider<A, E, K>>::CONSTRUCTION_KEY.is_some() {
            return Err(MemoryError::UnsupportedRunContract);
        }
        Ok(())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        let demand = Demand::cell::<Operation<F, P, A, E, R, K, V, RETIRING>>(false)
            .add(Demand::panic_sites(1))?
            .add(Demand::cell::<Await<A, E, R, K, V>>(false))?
            .add(Demand::cell::<NativeTask<F, P, A, E, R, V, RETIRING>>(
                false,
            ))?;
        let demand = if RETIRING {
            demand
        } else {
            demand.add(context_shape::<V, E>()?)?
        };
        let demand = demand.add(output_origin_shape::<R, V, E>())?;
        let demand = if RETIRING {
            demand
        } else {
            demand
                .add(output_owner_shape::<Lease<R, A, E, K>, V, E>())?
                .add(native_origins_shape::<Budget<R, A, E, K>, V, E>()?)?
        };
        if <R as HasPreparedProvider<A, E, K>>::CONSTRUCTION_KEY.is_none() {
            demand.add(Demand {
                frame_layout: PreparationSource::<R, A, E, K>::layout::<V, E>(),
                frames_per_run: 1,
                continuations: 0,
                descriptions: 0,
                origin_frames: 0,
                environment_origin_frames: 0,
                record_payload: Bytes::new(0),
                cleanup_sites: 0,
                panic_sites: 0,
            })
        } else {
            Ok(demand)
        }
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &(),
        environment: &Environment<R>,
        context: &PreparedRunContext<V, E>,
        _scope: &crate::PreparedScope<E>,
        _cleanup: &PreparedRunContext<V, E>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        Self::reserve(frames, storage, environment, context)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        _storage: &(),
        environment: &Environment<R>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        if RETIRING && <R as HasPreparedProvider<A, E, K>>::CONSTRUCTION_KEY.is_some() {
            return Err(MemoryError::UnsupportedRunContract);
        }
        let origin = output_origin_reserve::<R, V, E>(frames, environment, context)?;
        let retirement = if RETIRING {
            environment
                .with(F::reserve_retirement)
                .map_err(|_| MemoryError::UnsupportedRunContract)??
        } else {
            None
        };
        let preparation = if let Some(key) = <R as HasPreparedProvider<A, E, K>>::CONSTRUCTION_KEY {
            context.construction_value::<Preparation<R, A, E, K>>(key)?
        } else {
            // Same actual prepared indirection as a foreign construction site.
            // The typed frame/node is acquired before provider/budget callbacks;
            // no heap Box, large inline variant or metadata fallback is needed.
            PreparationSource::<R, A, E, K>::native(frames, context, || {
                environment
                    .with(|env| {
                        let submission =
                            env.prepared_provider().reserve().map_err(memory_refusal)?;
                        let retention = submission.retain_graph_origin_preflight()?;
                        let budget = env.reserve_provider_budget()?;
                        let diagnostics = submission.install_graph_budget(budget);
                        Ok::<_, MemoryError>(PreparedProviderConstruction {
                            submission,
                            diagnostics,
                            retention,
                        })
                    })
                    .map_err(|_| MemoryError::UnsupportedRunContract)?
            })?
        };
        let worker = context.child()?;
        let handoff = if let Some(reservation) = retirement {
            Handoff::Retire(reservation)
        } else {
            let (snapshot, origins) =
                super::super::OriginSnapshotReservation::reserve(frames, &worker)?;
            Handoff::Retain {
                snapshot,
                origins,
                ownership: worker.reserve_output_owner(frames)?,
            }
        };
        let operation = frames.reserve()?;
        let controls = Controls {
            pending: frames.reserve()?,
            payload: frames.reserve()?,
            preparation,
            handoff,
            environment: environment.try_clone()?,
            native: F::reserve_native(frames, &worker)?,
            // Retiring factories return Ready and cannot suspend. The
            // worker checks inherited cancellation before entering the
            // factory; publication checks again after settlement. There
            // is no graph listener that could export a waker beyond D.
            cancellation: if RETIRING {
                None
            } else {
                Some(context.cancelled()?)
            },
            poll_context: worker.poll_context(),
            worker,
            context: context.try_clone()?,
            panic: context.reserve_panic()?,
        };
        origin
            .attach(environment.try_clone()?)
            .map_err(|(error, _)| error)?;
        Ok(Admission {
            operation,
            controls,
        })
    }
    /// Start the description with its matching admission and result continuation.
    fn dispatch<V: Send + 'static>(
        self,
        admission: Self::Admission<V>,
        finish: Continuation<A, E>,
    ) -> Transition {
        let Admission {
            operation,
            controls,
        } = admission;
        Transition(Step::More(Once::prepared(
            operation,
            Operation {
                description: self,
                admission: controls,
                finish: finish.0,
            },
        )))
    }
}
