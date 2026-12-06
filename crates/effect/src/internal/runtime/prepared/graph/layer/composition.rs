//! Sequential Layer merge/provide retain one enclosing canonical scope.
use super::{
    AssertUnwindSafe, Bytes, Consume, Continuation, Demand, Environment, Exit, Finish, FramePool,
    FrameReservation, Guarded, LayerDescription, LayerSpec, Layout, MemoryError, Once, PhantomData,
    PreparedMemory, PreparedRunContext, PreparedScope, Publisher, RegionId, Step, Transition,
    catch_unwind, failure, lower, output_origin_reserve, output_origin_shape,
};
/// Layer description building two inputs and combining their results within one canonical scope.
pub struct Merge<L, R, F, Q> {
    /// Left-hand input, description, or admitted branch.
    left: L,
    /// Right-hand input, description, or admitted branch.
    right: R,
    /// Callback for combining completed branch outcomes.
    combine: F,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> Q>,
}
/// Construct a layer composition combining both selected layer outputs.
pub fn merge<L, R, F, Q>(left: L, right: R, combine: F) -> Merge<L, R, F, Q>
where
    L: LayerDescription,
    R: LayerDescription<Input = L::Input, Error = L::Error>,
    F: FnOnce(L::Output, R::Output) -> Q + Send + 'static,
    Q: Send + 'static,
{
    Merge {
        left,
        right,
        combine,
        marker: PhantomData,
    }
}
/// Reserved branch, combination and cleanup state for merging two layers.
pub struct MergeAdmission<
    L: LayerDescription,
    R: LayerDescription<Input = L::Input, Error = L::Error>,
    F: Send + 'static,
    Q: Send + 'static,
    V: Send + 'static,
> {
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, MergeEntry<L, R, F, Q, V>>,
    /// Left-hand input, description, or admitted branch.
    left: L::Admission<V>,
    /// Right-hand input, description, or admitted branch.
    right: R::Admission<V>,
    /// First admitted component in execution order.
    first: FrameReservation<'static, MergeLeft<L, R, F, Q, V>>,
    /// Second admitted component in execution order.
    second: FrameReservation<'static, MergeRight<L, R, F, Q, V>>,
    /// Frame reserved for combining branch results.
    combine_frame: FrameReservation<'static, Combine<L, R, F, Q, V>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Guarded<Q, L::Error, V>>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, L::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Owns the layer-pair description before merge execution starts.
struct MergeEntry<
    L: LayerDescription,
    R: LayerDescription<Input = L::Input, Error = L::Error>,
    F: Send + 'static,
    Q: Send + 'static,
    V: Send + 'static,
> {
    /// Concrete executable description selected for this phase.
    description: Merge<L, R, F, Q>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<Q, L::Error>,
    /// Admitted state handed off when the operation becomes ready.
    ready: MergeReady<L, R, F, Q, V>,
}
/// Admitted backing for constructing and publishing the merged result.
struct MergeReady<
    L: LayerDescription,
    R: LayerDescription<Input = L::Input, Error = L::Error>,
    F: Send + 'static,
    Q: Send + 'static,
    V: Send + 'static,
> {
    /// Left-hand input, description, or admitted branch.
    left: L::Admission<V>,
    /// Right-hand input, description, or admitted branch.
    right: R::Admission<V>,
    /// First admitted component in execution order.
    first: FrameReservation<'static, MergeLeft<L, R, F, Q, V>>,
    /// Second admitted component in execution order.
    second: FrameReservation<'static, MergeRight<L, R, F, Q, V>>,
    /// Frame reserved for combining branch results.
    combine_frame: FrameReservation<'static, Combine<L, R, F, Q, V>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Guarded<Q, L::Error, V>>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, L::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Retains merge state until the left layer produces its value.
struct MergeLeft<
    L: LayerDescription,
    R: LayerDescription<Input = L::Input, Error = L::Error>,
    F: Send + 'static,
    Q: Send + 'static,
    V: Send + 'static,
> {
    /// Right-hand input, description, or admitted branch.
    right: R,
    /// Callback for combining completed branch outcomes.
    combine: F,
    /// Concrete reservations retained until execution or abandonment.
    admission: R::Admission<V>,
    /// Second admitted component in execution order.
    second: FrameReservation<'static, MergeRight<L, R, F, Q, V>>,
    /// Frame reserved for combining branch results.
    combine_frame: FrameReservation<'static, Combine<L, R, F, Q, V>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Guarded<Q, L::Error, V>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<Q, L::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, L::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Retains the left value while the right layer executes.
struct MergeRight<
    L: LayerDescription,
    R: LayerDescription<Input = L::Input, Error = L::Error>,
    F: Send + 'static,
    Q: Send + 'static,
    V: Send + 'static,
> {
    /// Left-hand input, description, or admitted branch.
    left: L::Output,
    /// Callback for combining completed branch outcomes.
    combine: F,
    /// Frame reserved for combining branch results.
    combine_frame: FrameReservation<'static, Combine<L, R, F, Q, V>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Guarded<Q, L::Error, V>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<Q, L::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, L::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> R>,
}
impl<L, R, F, Q, V> Consume<(), Step> for MergeEntry<L, R, F, Q, V>
where
    L: LayerDescription,
    R: LayerDescription<Input = L::Input, Error = L::Error>,
    F: FnOnce(L::Output, R::Output) -> Q + Send + 'static,
    Q: Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let ready = self.ready;
        if ready.context.is_cancelled() {
            return Step::More(Once::prepared(
                ready.terminal,
                Guarded {
                    outcome: Exit::Interrupted,
                    finish: self.finish,
                    _context: ready.context,
                },
            ));
        }
        let first = Once::prepared(
            ready.first,
            MergeLeft::<L, R, F, Q, V> {
                right: self.description.right,
                combine: self.description.combine,
                admission: ready.right,
                second: ready.second,
                combine_frame: ready.combine_frame,
                terminal: ready.terminal,
                finish: self.finish,
                context: ready.context,
                panic: ready.panic,
            },
        );
        lower(self.description.left, ready.left, first)
    }
}
impl<L, R, F, Q, V> Consume<Exit<L::Output, L::Error>, Step> for MergeLeft<L, R, F, Q, V>
where
    L: LayerDescription,
    R: LayerDescription<Input = L::Input, Error = L::Error>,
    F: FnOnce(L::Output, R::Output) -> Q + Send + 'static,
    Q: Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, result: Exit<L::Output, L::Error>) -> Step {
        match failure(result) {
            Ok(left) => {
                if self.context.is_cancelled() {
                    return Step::More(Once::prepared(
                        self.terminal,
                        Guarded {
                            outcome: Exit::Interrupted,
                            finish: self.finish,
                            _context: self.context,
                        },
                    ));
                }
                let second = Once::prepared(
                    self.second,
                    MergeRight::<L, R, F, Q, V> {
                        left,
                        combine: self.combine,
                        combine_frame: self.combine_frame,
                        terminal: self.terminal,
                        finish: self.finish,
                        context: self.context,
                        panic: self.panic,
                        marker: PhantomData,
                    },
                );
                lower(self.right, self.admission, second)
            }
            Err(outcome) => Step::More(Once::prepared(
                self.terminal,
                Guarded {
                    outcome,
                    finish: self.finish,
                    _context: self.context,
                },
            )),
        }
    }
}
impl<L, R, F, Q, V> Consume<Exit<R::Output, R::Error>, Step> for MergeRight<L, R, F, Q, V>
where
    L: LayerDescription,
    R: LayerDescription<Input = L::Input, Error = L::Error>,
    F: FnOnce(L::Output, R::Output) -> Q + Send + 'static,
    Q: Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, result: Exit<R::Output, R::Error>) -> Step {
        match failure(result) {
            Ok(right) => Step::More(Once::prepared(
                self.combine_frame,
                Combine::<L, R, F, Q, V> {
                    left: self.left,
                    right,
                    join: self.combine,
                    terminal: self.terminal,
                    finish: self.finish,
                    context: self.context,
                    panic: self.panic,
                },
            )),
            Err(outcome) => Step::More(Once::prepared(
                self.terminal,
                Guarded {
                    outcome,
                    finish: self.finish,
                    _context: self.context,
                },
            )),
        }
    }
}
/// Retains the controls and callback for combining branch outcomes.
struct Combine<
    L: LayerDescription,
    R: LayerDescription<Input = L::Input, Error = L::Error>,
    F,
    Q: Send + 'static,
    V: Send + 'static,
> {
    /// Left-hand input, description, or admitted branch.
    left: L::Output,
    /// Right-hand input, description, or admitted branch.
    right: R::Output,
    /// State used to observe and settle a child result.
    join: F,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Guarded<Q, L::Error, V>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<Q, L::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, L::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<L, R, F, Q, V> Consume<(), Step> for Combine<L, R, F, Q, V>
where
    L: LayerDescription,
    R: LayerDescription<Input = L::Input, Error = L::Error>,
    F: FnOnce(L::Output, R::Output) -> Q + Send + 'static,
    Q: Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let outcome = if self.context.is_cancelled() {
            Exit::Interrupted
        } else {
            match catch_unwind(AssertUnwindSafe(|| (self.join)(self.left, self.right))) {
                Ok(value) => Exit::Success(value),
                Err(panic) => Exit::Die(super::super::super::panic_defect(self.panic, panic)),
            }
        };
        Step::More(Once::prepared(
            self.terminal,
            Guarded {
                outcome,
                finish: self.finish,
                _context: self.context,
            },
        ))
    }
}
impl<L, R, F, Q> LayerDescription for Merge<L, R, F, Q>
where
    L: LayerDescription,
    R: LayerDescription<Input = L::Input, Error = L::Error>,
    F: FnOnce(L::Output, R::Output) -> Q + Send + 'static,
    Q: Send + 'static,
{
}
impl<L, R, F, Q> LayerSpec for Merge<L, R, F, Q>
where
    L: LayerDescription,
    R: LayerDescription<Input = L::Input, Error = L::Error>,
    F: FnOnce(L::Output, R::Output) -> Q + Send + 'static,
    Q: Send + 'static,
{
    /// Input accepted by this operation.
    type Input = L::Input;
    /// Expected failure type carried by this description.
    type Error = L::Error;
    /// Value returned when the operation completes.
    type Output = Q;
    /// Reusable provisioned backing required by this description.
    type Storage = (L::Storage, R::Storage);
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = MergeAdmission<L, R, F, Q, V>;
    /// Compute the number of finalizers needed by this execution.
    fn finalizers() -> Result<usize, MemoryError> {
        L::finalizers()?
            .checked_add(R::finalizers()?)
            .ok_or(MemoryError::ArithmeticOverflow)
    }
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
        let demand: Result<Demand, MemoryError> = (|| {
            L::shape::<V>()?
                .add(R::shape::<V>()?)?
                .add(Demand::cell::<MergeEntry<L, R, F, Q, V>>(false))?
                .add(Demand::cell::<MergeLeft<L, R, F, Q, V>>(true))?
                .add(Demand::cell::<MergeRight<L, R, F, Q, V>>(true))?
                .add(Demand::cell::<Combine<L, R, F, Q, V>>(false))?
                .add(Demand::cell::<Guarded<Q, L::Error, V>>(true))?
                .add(Demand::panic_sites(1))
        })();
        demand?.add(output_origin_shape::<Self::Input, V, Self::Error>())
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Input>,
        context: &PreparedRunContext<V, Self::Error>,
        scope: &PreparedScope<Self::Error>,
        protected: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Input, V, Self::Error>(frames, environment, context)?;
        let admitted = (|| {
            Ok(MergeAdmission {
                entry: frames.reserve()?,
                left: L::reserve(frames, &storage.0, environment, context, scope, protected)?,
                right: R::reserve(frames, &storage.1, environment, context, scope, protected)?,
                first: frames.reserve()?,
                second: frames.reserve()?,
                combine_frame: frames.reserve()?,
                terminal: frames.reserve()?,
                context: context.try_clone()?,
                panic: context.reserve_panic()?,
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
        finish: Continuation<Self::Output, Self::Error>,
    ) -> Transition {
        Transition(Step::More(Once::prepared(
            admission.entry,
            MergeEntry {
                description: self,
                ready: MergeReady {
                    left: admission.left,
                    right: admission.right,
                    first: admission.first,
                    second: admission.second,
                    combine_frame: admission.combine_frame,
                    terminal: admission.terminal,
                    context: admission.context,
                    panic: admission.panic,
                },
                finish: finish.0,
            },
        )))
    }
}
/// Layer description feeding one layer's output into another layer's input environment.
pub struct Provide<L, R> {
    /// Left-hand input, description, or admitted branch.
    left: L,
    /// Right-hand input, description, or admitted branch.
    right: R,
}
/// Construct a layer composition feeding the first layer's output to the second.
pub const fn provide<L, R>(left: L, right: R) -> Provide<L, R>
where
    L: LayerDescription,
    L::Output: Sync,
    R: LayerDescription<Input = L::Output, Error = L::Error>,
{
    Provide { left, right }
}
/// Reserved intermediate environment and continuation state for layer composition.
pub struct ProvideAdmission<
    L: LayerDescription,
    R: LayerDescription<Input = L::Output, Error = L::Error>,
    V: Send + 'static,
> where
    L::Output: Sync,
{
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, ProvideEntry<L, R, V>>,
    /// Admitted state handed off when the operation becomes ready.
    ready: ProvideReady<L, R, V>,
}
/// Admitted controls used to run a program under a provided environment.
struct ProvideReady<
    L: LayerDescription,
    R: LayerDescription<Input = L::Output, Error = L::Error>,
    V: Send + 'static,
> where
    L::Output: Sync,
{
    /// Left-hand input, description, or admitted branch.
    left: L::Admission<V>,
    /// Right-hand input, description, or admitted branch.
    right: R::Admission<V>,
    /// Exclusive publishing authority for an admitted value.
    publisher: Publisher<L::Output>,
    /// First admitted component in execution order.
    first: FrameReservation<'static, ProvideLeft<L, R, V>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Guarded<R::Output, L::Error, V>>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, L::Error>,
}
/// Entry control for acquiring and providing the selected environment.
struct ProvideEntry<
    L: LayerDescription,
    R: LayerDescription<Input = L::Output, Error = L::Error>,
    V: Send + 'static,
> where
    L::Output: Sync,
{
    /// Concrete executable description selected for this phase.
    description: Provide<L, R>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<R::Output, L::Error>,
    /// Admitted state handed off when the operation becomes ready.
    ready: ProvideReady<L, R, V>,
}
impl<L, R, V> Consume<(), Step> for ProvideEntry<L, R, V>
where
    L: LayerDescription,
    L::Output: Sync,
    R: LayerDescription<Input = L::Output, Error = L::Error>,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let ready = self.ready;
        if ready.context.is_cancelled() {
            return Step::More(Once::prepared(
                ready.terminal,
                Guarded {
                    outcome: Exit::Interrupted,
                    finish: self.finish,
                    _context: ready.context,
                },
            ));
        }
        let first = Once::prepared(
            ready.first,
            ProvideLeft::<L, R, V> {
                right: self.description.right,
                admission: ready.right,
                publisher: ready.publisher,
                terminal: ready.terminal,
                finish: self.finish,
                context: ready.context,
            },
        );
        lower(self.description.left, ready.left, first)
    }
}
/// Continuation that receives the environment layer result.
struct ProvideLeft<
    L: LayerDescription,
    R: LayerDescription<Input = L::Output, Error = L::Error>,
    V: Send + 'static,
> where
    L::Output: Sync,
{
    /// Right-hand input, description, or admitted branch.
    right: R,
    /// Concrete reservations retained until execution or abandonment.
    admission: R::Admission<V>,
    /// Exclusive publishing authority for an admitted value.
    publisher: Publisher<L::Output>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Guarded<R::Output, L::Error, V>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<R::Output, L::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, L::Error>,
}
impl<L, R, V> Consume<Exit<L::Output, L::Error>, Step> for ProvideLeft<L, R, V>
where
    L: LayerDescription,
    L::Output: Sync,
    R: LayerDescription<Input = L::Output, Error = L::Error>,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, result: Exit<L::Output, L::Error>) -> Step {
        match failure(result) {
            Ok(output) => {
                if self.context.is_cancelled() {
                    return Step::More(Once::prepared(
                        self.terminal,
                        Guarded {
                            outcome: Exit::Interrupted,
                            finish: self.finish,
                            _context: self.context,
                        },
                    ));
                }
                self.publisher.install(output);
                lower(self.right, self.admission, self.finish)
            }
            Err(outcome) => Step::More(Once::prepared(
                self.terminal,
                Guarded {
                    outcome,
                    finish: self.finish,
                    _context: self.context,
                },
            )),
        }
    }
}
impl<L, R> LayerDescription for Provide<L, R>
where
    L: LayerDescription,
    L::Output: Sync,
    R: LayerDescription<Input = L::Output, Error = L::Error>,
{
}
impl<L, R> LayerSpec for Provide<L, R>
where
    L: LayerDescription,
    L::Output: Sync,
    R: LayerDescription<Input = L::Output, Error = L::Error>,
{
    /// Input accepted by this operation.
    type Input = L::Input;
    /// Expected failure type carried by this description.
    type Error = L::Error;
    /// Value returned when the operation completes.
    type Output = R::Output;
    /// Reusable provisioned backing required by this description.
    type Storage = (L::Storage, R::Storage);
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = ProvideAdmission<L, R, V>;
    /// Compute the number of finalizers needed by this execution.
    fn finalizers() -> Result<usize, MemoryError> {
        L::finalizers()?
            .checked_add(R::finalizers()?)
            .ok_or(MemoryError::ArithmeticOverflow)
    }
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
        let demand: Result<Demand, MemoryError> = (|| {
            L::shape::<V>()?
                .add(R::shape::<V>()?)?
                .add(Environment::<L::Output>::demand::<V, L::Error>())?
                .add(Demand::cell::<ProvideEntry<L, R, V>>(false))?
                .add(Demand::cell::<ProvideLeft<L, R, V>>(true))?
                .add(Demand::cell::<Guarded<R::Output, L::Error, V>>(true))
        })();
        demand?.add(output_origin_shape::<Self::Input, V, Self::Error>())
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Input>,
        context: &PreparedRunContext<V, Self::Error>,
        scope: &PreparedScope<Self::Error>,
        protected: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Input, V, Self::Error>(frames, environment, context)?;
        let admitted = (|| {
            let (publisher, output_environment) =
                Environment::<L::Output>::reserve(frames, context)?;
            Ok(ProvideAdmission {
                entry: frames.reserve()?,
                ready: ProvideReady {
                    left: L::reserve(frames, &storage.0, environment, context, scope, protected)?,
                    right: R::reserve(
                        frames,
                        &storage.1,
                        &output_environment,
                        context,
                        scope,
                        protected,
                    )?,
                    publisher,
                    first: frames.reserve()?,
                    terminal: frames.reserve()?,
                    context: context.try_clone()?,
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
        finish: Continuation<Self::Output, Self::Error>,
    ) -> Transition {
        Transition(Step::More(Once::prepared(
            admission.entry,
            ProvideEntry {
                description: self,
                ready: admission.ready,
                finish: finish.0,
            },
        )))
    }
}
