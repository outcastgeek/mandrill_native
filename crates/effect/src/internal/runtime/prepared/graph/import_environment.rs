//! Late selected-R publication into an ALREADY physically admitted foreign
//! body. Same Bind/Step/Imported driver and private consuming output handoff.
use super::super::run::PendingGraphInvocation;
use super::{
    Bytes, ConstructionValue, Consume, Continuation, Defect, Demand, Description, DriveContext,
    Environment, Exit, Finish, FramePool, FrameReservation, Imported, MemoryError, Once, Pending,
    PhantomData, PreparedCancellationWait, PreparedMemory, PreparedOutput,
    PreparedOutputOwnerReservation, PreparedRunContext, RegionId, Spec, Step, Transition, bind,
    output_origin_reserve, output_origin_shape, output_owner_shape,
};
use crate::internal::runtime::prepared::{OriginSnapshot, OriginSnapshotReservation};

/// Type relationship retained by a description importing its environment.
type ImportEnvironmentTypes<A, E, I> = fn() -> (A, E, I);
/// Imported native description with an explicitly selected environment projection.
pub struct ImportEnvironment<A, E, R, I, const KEY: u64> {
    /// Owned value or retained view used by this state.
    value: R,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<ImportEnvironmentTypes<A, E, I>>,
}
/// Existing bind grammar supplies selected R; native preflight supplies the
/// actual pending target through the ordinary finite construction registry.
pub fn import_with_environment<N, A, const KEY: u64>(
    source: N,
) -> impl Description<Value = A, Error = N::Error, Env = N::Env>
where
    N: Description,
    N::Value: Sync,
    A: Send + 'static,
{
    /// Publish the retained environment before dispatching the imported operation.
    fn activate<
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        I: Send + Sync + 'static,
        const KEY: u64,
    >(
        value: R,
    ) -> ImportEnvironment<A, E, R, I, KEY> {
        ImportEnvironment {
            value,
            marker: PhantomData,
        }
    }
    bind(source, activate::<A, N::Error, N::Value, N::Env, KEY>)
}
/// Reserved context and completion state for an environment-aware imported description.
pub struct EnvironmentAdmission<
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    I: Send + Sync + 'static,
    V: Send + 'static,
> {
    /// Concrete operation to execute or retain through settlement.
    operation: FrameReservation<'static, EnvironmentOperation<A, E, R, I, V>>,
    /// Future retained until the active step can make progress.
    pending: FrameReservation<'static, Imported<A, E, V>>,
    /// Source operation or backing from which this transition derives.
    source: ConstructionValue<PendingGraphInvocation<A, E, R>>,
    /// Retained ownership that outlives the active execution phase.
    ownership: PreparedOutputOwnerReservation<PreparedOutput<A, E>, V, E>,
    /// Cancellation source or link selected for this operation.
    cancellation: PreparedCancellationWait<V, E>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, E>,
    /// Captured state used when executing or restoring this context.
    snapshot: OriginSnapshotReservation<V, E>,
    /// Retained prefix of the traversal or return sequence.
    prefix: OriginSnapshot,
}
/// Retained operation that evaluates against the selected environment.
struct EnvironmentOperation<
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    I: Send + Sync + 'static,
    V: Send + 'static,
> {
    /// Owned value or retained view used by this state.
    value: R,
    /// Future retained until the active step can make progress.
    pending: FrameReservation<'static, Imported<A, E, V>>,
    /// Source operation or backing from which this transition derives.
    source: ConstructionValue<PendingGraphInvocation<A, E, R>>,
    /// Retained ownership that outlives the active execution phase.
    ownership: PreparedOutputOwnerReservation<PreparedOutput<A, E>, V, E>,
    /// Cancellation source or link selected for this operation.
    cancellation: PreparedCancellationWait<V, E>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, E>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<A, E>,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> I>,
    /// Captured state used when executing or restoring this context.
    snapshot: OriginSnapshotReservation<V, E>,
    /// Retained prefix of the traversal or return sequence.
    prefix: OriginSnapshot,
}
impl<A: Send, E: Send, R: Send + Sync, I: Send + Sync, V: Send> Consume<(), Step>
    for EnvironmentOperation<A, E, R, I, V>
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        self.context
            .root
            .contexts
            .protected_failure(self.context.id, false);
        let source = match self.source.take() {
            Ok(source) => {
                // Transfer the REAL producer prefix into R's foreign phased
                // footer before publication. No counted parent-output cycle;
                // losing the parent cannot retire R's backing before R drops.
                self.snapshot.bind();
                source.publish_from(self.value, self.prefix)
            }
            Err(_) => {
                return self
                    .finish
                    .call(Exit::Die(Defect::from(
                        crate::LibraryDefect::PreparedConstructionUnbound,
                    )))
                    .unwrap_or(Step::Done);
            }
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
impl<
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    I: Send + Sync + 'static,
    const KEY: u64,
> Description for ImportEnvironment<A, E, R, I, KEY>
{
}
impl<
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    I: Send + Sync + 'static,
    const KEY: u64,
> Spec for ImportEnvironment<A, E, R, I, KEY>
{
    /// Success value produced by this description.
    type Value = A;
    /// Expected failure type carried by this description.
    type Error = E;
    /// Environment required by this description.
    type Env = I;
    /// Reusable provisioned backing required by this description.
    type Storage = ();
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = EnvironmentAdmission<A, E, R, I, V>;
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        _: &PreparedMemory<'static>,
        _: RegionId,
        _: usize,
        _: &FramePool<'static>,
        _: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<(), MemoryError> {
        Ok(())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        Demand::cell::<EnvironmentOperation<A, E, R, I, V>>(false)
            .add(Demand::cell::<Imported<A, E, V>>(false))?
            .add(output_owner_shape::<PreparedOutput<A, E>, V, E>())?
            .add(output_origin_shape::<I, V, E>())?
            .add(Demand {
                frame_layout: OriginSnapshotReservation::<V, E>::layout(),
                frames_per_run: 1,
                continuations: 0,
                descriptions: 0,
                origin_frames: 1,
                environment_origin_frames: 0,
                record_payload: Bytes::new(0),
                cleanup_sites: 0,
                panic_sites: 0,
            })?
            .add(output_owner_shape::<OriginSnapshot, V, E>())
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &(),
        environment: &Environment<I>,
        context: &PreparedRunContext<V, E>,
        _: &crate::PreparedScope<E>,
        _: &PreparedRunContext<V, E>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        Self::reserve(frames, storage, environment, context)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        (): &(),
        environment: &Environment<I>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin = output_origin_reserve::<I, V, E>(frames, environment, context)?;
        let source = context.construction_value::<PendingGraphInvocation<A, E, R>>(KEY)?;
        if context.root.panic_pool.is_some() {
            source.validate_with(|source| {
                if source.has_panic_diagnostics() {
                    Ok(())
                } else {
                    Err(MemoryError::UnsupportedRunContract)
                }
            })?;
        }
        let (snapshot, prefix) = OriginSnapshotReservation::reserve_prefix(frames, context)?;
        let admission = EnvironmentAdmission {
            operation: frames.reserve()?,
            pending: frames.reserve()?,
            source,
            ownership: context.reserve_output_owner(frames)?,
            cancellation: context.cancelled()?,
            context: context.try_clone()?,
            snapshot,
            prefix,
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
            EnvironmentOperation {
                value: self.value,
                pending: admission.pending,
                source: admission.source,
                ownership: admission.ownership,
                cancellation: admission.cancellation,
                context: admission.context,
                finish: finish.0,
                marker: PhantomData,
                snapshot: admission.snapshot,
                prefix: admission.prefix,
            },
        )))
    }
}
