//! Dynamically selected, physically admitted prepared-run imports. Type erasure
//! is the existing Step/Once storage, not an ordinary Effect/System interpreter.
use super::{
    Bytes, Consume, Continuation, Defect, Demand, Description, Environment, Exit, Finish,
    FramePool, FrameReservation, MemoryError, Once, PhantomData, PreparedInvocation,
    PreparedMemory, PreparedOutput, PreparedOutputOwnerReservation, PreparedRunContext, RegionId,
    Spec, Step, Transition, bind, output_origin_reserve, output_origin_shape, output_owner_shape,
};
/// Import of native work under a selected environment.
///
#[path = "import_environment.rs"]
mod environment;
use crate::PreparedCancellationWait;
use crate::internal::runtime::prepared::construction::ConstructionValue;
use crate::internal::runtime::{DriveContext, Publication, poll_drive};
use crate::internal::runtime_storage::Pending;
pub use environment::{ImportEnvironment, import_with_environment};
use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll};

/// Type relationship retained by an imported native description.
type ImportTypes<A, E, R> = fn() -> (A, E, R);
/// Description importing a selected native program into the prepared graph protocol.
pub struct Import<A, E, R, const KEY: u64>(
    /// Tracks the imported description's value, error, and environment types.
    PhantomData<ImportTypes<A, E, R>>,
);
/// Import the selected native callback as a prepared description.
#[must_use]
pub fn import<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, const KEY: u64>()
-> Import<A, E, R, KEY> {
    Import(PhantomData)
}
/// Reserved context and completion state for an imported program.
pub struct ImportAdmission<
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    V: Send + 'static,
> {
    /// Concrete operation to execute or retain through settlement.
    operation: FrameReservation<'static, Operation<A, E, R, V>>,
    /// Future retained until the active step can make progress.
    pending: FrameReservation<'static, Imported<A, E, V>>,
    /// Source operation or backing from which this transition derives.
    source: ConstructionValue<PreparedInvocation<A, E>>,
    /// Retained ownership that outlives the active execution phase.
    ownership: PreparedOutputOwnerReservation<PreparedOutput<A, E>, V, E>,
    /// Cancellation source or link selected for this operation.
    cancellation: PreparedCancellationWait<V, E>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, E>,
}
/// Retained operation and controls needed for the next runtime transition.
struct Operation<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, V: Send + 'static>
{
    /// Future retained until the active step can make progress.
    pending: FrameReservation<'static, Imported<A, E, V>>,
    /// Source operation or backing from which this transition derives.
    source: ConstructionValue<PreparedInvocation<A, E>>,
    /// Retained ownership that outlives the active execution phase.
    ownership: PreparedOutputOwnerReservation<PreparedOutput<A, E>, V, E>,
    /// Cancellation source or link selected for this operation.
    cancellation: PreparedCancellationWait<V, E>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<A, E>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, E>,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> R>,
}
/// Owns a value received from the selected input or environment.
struct Imported<A: Send + 'static, E: Send + 'static, V: Send + 'static> {
    /// Source operation or backing from which this transition derives.
    source: Option<PreparedInvocation<A, E>>,
    /// Trace and instrumentation selected while polling this operation.
    poll_context: crate::internal::runtime::PollContext,
    /// Retained ownership that outlives the active execution phase.
    ownership: Option<PreparedOutputOwnerReservation<PreparedOutput<A, E>, V, E>>,
    /// Cancellation source or link selected for this operation.
    cancellation: PreparedCancellationWait<V, E>,
    /// Continuation that receives the completed operation outcome.
    finish: Option<Finish<A, E>>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, E>,
}
// Only separately stored Step payloads are pinned. These are movable control
// handles; no projection ever pins the aggregate or its Option bookkeeping.
impl<A: Send, E: Send, V: Send> Unpin for Imported<A, E, V> {}
impl<A: Send, E: Send, V: Send> Future for Imported<A, E, V> {
    /// Value returned when the operation completes.
    type Output = Step;
    /// Poll the active state, retaining unfinished work for the next wake.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Step> {
        let this = self.get_mut();
        let cancel = Pin::new(&mut this.cancellation).poll(cx).is_ready();
        let Some(source) = this.source.as_mut() else {
            return Poll::Pending;
        };
        if cancel {
            let _ = source.context.request_cancellation();
        }
        let PreparedInvocation {
            step,
            context,
            output,
            ..
        } = source;
        match poll_drive(
            step,
            context,
            &mut this.poll_context,
            Publication::Publish,
            &mut || {
                let value = output.root.take();
                output.root.store(context.publish(value));
            },
            cx,
        ) {
            Poll::Pending => {
                this.context.acknowledge_clock();
                return Poll::Pending;
            }
            Poll::Ready(Ok(())) => {}
            Poll::Ready(Err(defect)) => output.root.store(context.publish(Exit::Die(defect))),
        }
        let (Some(source), Some(ownership), Some(finish)) = (
            this.source.take(),
            this.ownership.take(),
            this.finish.take(),
        ) else {
            return Poll::Ready(Step::Done);
        };
        // Only this sealed import owns the source invocation/output; it was never
        // returned to an external observer. Install the actual foreign output
        // owner before transferring its original Exit into our private Finish.
        let PreparedInvocation { output, .. } = source;
        let authority = ownership.install_for_invocation(output);
        let outcome = authority.root.take();
        let next = finish
            .call(this.context.publish(outcome))
            .unwrap_or(Step::Done);
        drop(authority);
        Poll::Ready(next)
    }
}
impl<A: Send, E: Send, R: Send + Sync, V: Send> Consume<(), Step> for Operation<A, E, R, V> {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        self.context
            .root
            .contexts
            .protected_failure(self.context.id, false);
        let Ok(source) = self.source.take() else {
            // Native preflight verifies every vacancy BEFORE graph factories;
            // a missing affine value is an engine/construction contract defect,
            // not an unreported late capacity refusal in business E.
            return self
                .finish
                .call(Exit::Die(Defect::from(
                    crate::LibraryDefect::PreparedConstructionUnbound,
                )))
                .unwrap_or(Step::Done);
        };
        let poll_context = source.context.poll_context();
        Step::Suspended(Pending::prepared(
            self.pending,
            Imported {
                source: Some(source),
                poll_context,
                ownership: Some(self.ownership),
                cancellation: self.cancellation,
                finish: Some(self.finish),
                context: self.context,
            },
        ))
    }
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, const KEY: u64> Description
    for Import<A, E, R, KEY>
{
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, const KEY: u64> Spec
    for Import<A, E, R, KEY>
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
    type Admission<V: Send + 'static> = ImportAdmission<A, E, R, V>;
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        _memory: &PreparedMemory<'static>,
        _region: RegionId,
        _capacity: usize,
        _frames: &FramePool<'static>,
        cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<(), MemoryError> {
        let _ = cleanup;
        Ok(())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        Demand::cell::<Operation<A, E, R, V>>(false)
            .add(Demand::cell::<Imported<A, E, V>>(false))?
            .add(output_owner_shape::<PreparedOutput<A, E>, V, E>())?
            .add(output_origin_shape::<R, V, E>())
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
        let origin = output_origin_reserve::<R, V, E>(frames, environment, context)?;
        let source = context.construction_value::<PreparedInvocation<A, E>>(KEY)?;
        if context.root.panic_pool.is_some() {
            source.validate_with(|source| {
                if source.context.root.panic_pool.is_some() {
                    Ok(())
                } else {
                    Err(MemoryError::UnsupportedRunContract)
                }
            })?;
        }
        let admission = ImportAdmission {
            operation: frames.reserve()?,
            pending: frames.reserve()?,
            source,
            ownership: context.reserve_output_owner(frames)?,
            cancellation: context.cancelled()?,
            context: context.try_clone()?,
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
        finish: Continuation<A, E>,
    ) -> Transition {
        Transition(Step::More(Once::prepared(
            admission.operation,
            Operation::<A, E, R, V> {
                pending: admission.pending,
                source: admission.source,
                ownership: admission.ownership,
                cancellation: admission.cancellation,
                finish: finish.0,
                context: admission.context,
                marker: PhantomData,
            },
        )))
    }
}
