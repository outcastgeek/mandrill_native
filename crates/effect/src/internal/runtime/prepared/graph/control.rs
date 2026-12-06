//! Concrete dynamic-description contracts; both exclusive branch shapes and all
//! producer/terminal captures are physically reserved before a producer runs.
use super::{
    AssertUnwindSafe, Bytes, Consume, Continuation, Demand, Description, Environment, Exit, Finish,
    FramePool, FrameReservation, Invoke, Layout, MemoryError, Once, PhantomData, PreparedMemory,
    PreparedRunContext, RegionId, Spec, Step, Transition, catch_unwind, output_origin_reserve,
    output_origin_shape,
};
/// Lazy description factory invoked only when its admitted operation is dispatched.
pub struct Defer<F, N> {
    /// Callback that constructs the next concrete operation.
    factory: F,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> N>,
}
/// Construct a lazy prepared factory description without invoking its callback.
pub fn defer<F, N>(factory: F) -> Defer<F, N>
where
    N: Description,
    F: FnOnce() -> N + Send + 'static,
{
    Defer {
        factory,
        marker: PhantomData,
    }
}
impl<F, N> Description for Defer<F, N>
where
    N: Description,
    F: FnOnce() -> N + Send + 'static,
{
}
/// Reserved factory entry and child-description state for deferred execution.
pub struct DeferredAdmission<F, N: Description, V: Send + 'static>
where
    F: FnOnce() -> N + Send + 'static,
{
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, DeferredEntry<F, N, V>>,
    /// Admitted controls carried into the next execution phase.
    controls: DeferredControls<N, V>,
}
/// Admission and failure controls for invoking a deferred factory.
struct DeferredControls<N: Description, V: Send + 'static> {
    /// Continuation or linked record reached after this state.
    next: N::Admission<V>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Invoke<N::Value, N::Error>>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Owns the deferred factory until the evaluator invokes it.
struct DeferredEntry<F, N: Description, V: Send + 'static>
where
    F: FnOnce() -> N + Send + 'static,
{
    /// Callback that constructs the next concrete operation.
    factory: F,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<N::Value, N::Error>,
    /// Admitted controls carried into the next execution phase.
    controls: DeferredControls<N, V>,
}
impl<F, N, V> Consume<(), Step> for DeferredEntry<F, N, V>
where
    N: Description,
    F: FnOnce() -> N + Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let next = if self.controls.context.is_cancelled() {
            Err(Exit::Interrupted)
        } else {
            catch_unwind(AssertUnwindSafe(self.factory))
                .map_err(|panic| Exit::Die(super::super::panic_defect(self.controls.panic, panic)))
        };
        match next {
            Ok(description) => {
                description
                    .dispatch(self.controls.next, Continuation(self.finish))
                    .0
            }
            Err(outcome) => Step::More(Once::prepared(
                self.controls.failed,
                Invoke {
                    outcome,
                    finish: self.finish,
                },
            )),
        }
    }
}
impl<F, N> Spec for Defer<F, N>
where
    N: Description,
    F: FnOnce() -> N + Send + 'static,
{
    /// Success value produced by this description.
    type Value = N::Value;
    /// Expected failure type carried by this description.
    type Error = N::Error;
    /// Environment required by this description.
    type Env = N::Env;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = DeferredAdmission<F, N, V>;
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
        let _ = cleanup;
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
        let demand: Result<Demand, MemoryError> = (|| {
            N::shape::<V>()?
                .add(Demand::cell::<DeferredEntry<F, N, V>>(false))?
                .add(Demand::cell::<Invoke<N::Value, N::Error>>(true))?
                .add(Demand::panic_sites(1))
        })();
        demand?.add(output_origin_shape::<Self::Env, V, Self::Error>())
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
        let admitted = (|| {
            Ok(DeferredAdmission {
                entry: frames.reserve()?,
                controls: DeferredControls {
                    next: N::reserve_scoped(
                        frames,
                        storage,
                        environment,
                        context,
                        enclosing,
                        enclosing_cleanup,
                    )?,
                    failed: frames.reserve()?,
                    context: context.try_clone()?,
                    panic: context.reserve_panic()?,
                },
            })
        })();
        match admitted {
            Ok(admitted) => {
                origin
                    .attach(environment.try_clone()?)
                    .map_err(|(error, _)| error)?;
                Ok(admitted)
            }
            Err(error) => Err(error),
        }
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
        let admitted = (|| {
            Ok(DeferredAdmission {
                entry: frames.reserve()?,
                controls: DeferredControls {
                    next: N::reserve(frames, storage, environment, context)?,
                    failed: frames.reserve()?,
                    context: context.try_clone()?,
                    panic: context.reserve_panic()?,
                },
            })
        })();
        match admitted {
            Ok(admitted) => {
                origin
                    .attach(environment.try_clone()?)
                    .map_err(|(error, _)| error)?;
                Ok(admitted)
            }
            Err(error) => Err(error),
        }
    }
    /// Start the description with its matching admission and result continuation.
    fn dispatch<V: Send + 'static>(
        self,
        admission: Self::Admission<V>,
        finish: Continuation<Self::Value, Self::Error>,
    ) -> Transition {
        Transition(Step::More(Once::prepared(
            admission.entry,
            DeferredEntry {
                factory: self.factory,
                finish: finish.0,
                controls: admission.controls,
            },
        )))
    }
}
/// Typed choice between alternative concrete graph descriptions.
pub enum Branch<L, R> {
    /// Selected left-hand branch and its concrete description.
    Left(#[doc = "Concrete description selected for the left branch."] L),
    /// Selected right-hand branch and its concrete description.
    Right(#[doc = "Concrete description selected for the right branch."] R),
}
/// Construct the typed left branch without running its description.
pub const fn branch_left<L, R>(left: L) -> Branch<L, R> {
    Branch::Left(left)
}
/// Construct the typed right branch without running its description.
pub const fn branch_right<L, R>(right: R) -> Branch<L, R> {
    Branch::Right(right)
}
impl<L, R> Description for Branch<L, R>
where
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
{
}
impl<L, R> Spec for Branch<L, R>
where
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
{
    /// Success value produced by this description.
    type Value = L::Value;
    /// Expected failure type carried by this description.
    type Error = L::Error;
    /// Environment required by this description.
    type Env = L::Env;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = (L::Admission<V>, R::Admission<V>);
    /// Reusable provisioned backing required by this description.
    type Storage = (L::Storage, R::Storage);
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
        frames: &FramePool<'static>,
        cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<Self::Storage, MemoryError> {
        let _ = cleanup;
        Ok((
            L::provision::<V>(memory, region, capacity, frames, cleanup)?,
            R::provision::<V>(memory, region, capacity, frames, cleanup)?,
        ))
    }
    /// Compute the bytes needed for the selected backing capacity.
    fn storage_bytes<V: Send + 'static>(
        capacity: usize,
        layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        L::storage_bytes::<V>(capacity, layout)?
            .checked_add(R::storage_bytes::<V>(capacity, layout)?)
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        let demand: Result<Demand, MemoryError> = (|| L::shape::<V>()?.add(R::shape::<V>()?))();
        demand?.add(output_origin_shape::<Self::Env, V, Self::Error>())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        L::scope_finalizers()?
            .checked_add(R::scope_finalizers()?)
            .ok_or(MemoryError::ArithmeticOverflow)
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
        let admitted = (|| {
            Ok((
                L::reserve_scoped(
                    frames,
                    &storage.0,
                    environment,
                    context,
                    enclosing,
                    enclosing_cleanup,
                )?,
                R::reserve_scoped(
                    frames,
                    &storage.1,
                    environment,
                    context,
                    enclosing,
                    enclosing_cleanup,
                )?,
            ))
        })();
        match admitted {
            Ok(admitted) => {
                origin
                    .attach(environment.try_clone()?)
                    .map_err(|(error, _)| error)?;
                Ok(admitted)
            }
            Err(error) => Err(error),
        }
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
        let admitted = (|| {
            Ok((
                L::reserve(frames, &storage.0, environment, context)?,
                R::reserve(frames, &storage.1, environment, context)?,
            ))
        })();
        match admitted {
            Ok(admitted) => {
                origin
                    .attach(environment.try_clone()?)
                    .map_err(|(error, _)| error)?;
                Ok(admitted)
            }
            Err(error) => Err(error),
        }
    }
    /// Start the description with its matching admission and result continuation.
    fn dispatch<V: Send + 'static>(
        self,
        admission: Self::Admission<V>,
        finish: Continuation<Self::Value, Self::Error>,
    ) -> Transition {
        match self {
            Self::Left(description) => description.dispatch(admission.0, finish),
            Self::Right(description) => description.dispatch(admission.1, finish),
        }
    }
}
