//! Bounded parallel traversal and race coordination.

mod prepared;
pub use prepared::PreparedUnitCohorts;

use crate::effect_scope;
use crate::fiber::JoinedOrigin;
use crate::internal::outcome;
use crate::internal::runtime::{self, Context, ParallelContextReservation, Step};
use crate::internal::runtime_storage::{FutureReservation, Once};
use crate::memory::{FramePool, MemoryError, MetadataLock, PinnedValue, SharedFrameValue};
use crate::{
    Cancellation, CleanupFailure, Defect, Effect, Exit, Fiber, HasTaskSpawner, LibraryDefect,
    PrimaryOutcome, Scope,
};
use futures_util::future::{Either, join, poll_fn, select};
use futures_util::task::AtomicWaker;
use std::iter::{Enumerate, RepeatN};
use std::mem::{MaybeUninit, size_of};
use std::num::NonZeroUsize;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::pin;
use std::sync::{Arc, Mutex};
use std::task::Poll;

#[derive(Clone, Copy)]
/// Variants of side used by parallel.
enum Side {
    Left,
    Right,
}

/// Typed selection used by parallel.
struct Selection {
    winner: MetadataLock<Option<Side>>,
    changed: AtomicWaker,
}

impl Selection {
    const fn new() -> Self {
        Self {
            winner: MetadataLock::new(None),
            changed: AtomicWaker::new(),
        }
    }
    ///
    /// # Parameters
    /// - `side` (`Side`): The side supplied to this operation.
    ///
    /// # Returns
    /// Type: `()`.
    fn choose(&self, side: Side) {
        let first = self.winner.with(|winner| {
            if winner.is_some() {
                false
            } else {
                *winner = Some(side);
                true
            }
        });
        if first {
            self.changed.wake();
        }
    }

    ///
    /// # Returns
    /// Type: `Side`.
    /// Returns `Side`.
    async fn winner(&self) -> Side {
        // Only the race coordinator observes selection. Clear its registration
        // if it stops waiting before either contender can publish a winner.
        let registration = std::mem::DropGuard::new(&self.changed, |changed| drop(changed.take()));
        poll_fn(|context| {
            if let Some(winner) = self.winner.with(|winner| *winner) {
                return Poll::Ready(winner);
            }
            registration.register(context.waker());
            self.winner
                .with(|winner| winner.map_or(Poll::Pending, Poll::Ready))
        })
        .await
    }
}

#[cfg(test)]
mod selection_tests {
    use super::*;
    use crate::telemetry::counted_test_allocations;
    use std::future::Future;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::task::{Context, Wake, Waker};

    struct WakeCount(AtomicUsize);

    impl Wake for WakeCount {
        fn wake(self: Arc<Self>) {
            self.0.fetch_add(1, Ordering::Relaxed);
        }
    }

    #[test]
    fn pending_race_selection_wakes_without_allocating_and_unregisters_on_drop() {
        let wake_count = Arc::new(WakeCount(AtomicUsize::new(0)));
        let waker = Waker::from(Arc::clone(&wake_count));
        let mut context = Context::from_waker(&waker);
        let ((), allocations) = counted_test_allocations(|| {
            let selection = Selection::new();
            {
                let mut abandoned = pin!(selection.winner());
                assert!(abandoned.as_mut().poll(&mut context).is_pending());
                assert_eq!(Arc::strong_count(&wake_count), 3);
            }
            assert_eq!(Arc::strong_count(&wake_count), 2);

            let mut selected = pin!(selection.winner());
            assert!(selected.as_mut().poll(&mut context).is_pending());
            selection.choose(Side::Right);
            selection.choose(Side::Left);
            assert_eq!(wake_count.0.load(Ordering::Relaxed), 1);
            assert!(matches!(
                selected.as_mut().poll(&mut context),
                Poll::Ready(Side::Right)
            ));
            assert_eq!(Arc::strong_count(&wake_count), 2);
        });
        assert_eq!(allocations, 0);
    }

    #[test]
    fn concurrent_results_reuse_the_ordered_output_allocation_and_drop_partial_values()
    -> Result<(), Box<dyn std::error::Error>> {
        static DROPPED: AtomicUsize = AtomicUsize::new(0);
        #[derive(Debug)]
        struct Empty;
        impl Drop for Empty {
            fn drop(&mut self) {
                DROPPED.fetch_add(1, Ordering::Relaxed);
            }
        }
        let mut results = Results::new(10)?;
        let original = results.values.as_ptr().cast::<u32>();
        for index in (0..10u32).rev() {
            results
                .insert(usize::try_from(index)?, index)
                .map_err(|_| "unexpected duplicate result slot")?;
        }
        assert_eq!(results.insert(0, 42), Err(42));
        let values = results
            .into_values()
            .ok_or("complete results did not yield values")?;
        assert_eq!(values.as_ptr(), original);
        assert!(values.into_iter().eq(0..10));

        let observed = Arc::new(());
        let mut partial = Results::new(10)?;
        partial
            .insert(9, Arc::clone(&observed))
            .map_err(|_| "unexpected duplicate slot 9")?;
        partial
            .insert(4, Arc::clone(&observed))
            .map_err(|_| "unexpected duplicate slot 4")?;
        assert!(partial.into_values().is_none());
        assert_eq!(Arc::strong_count(&observed), 1);

        let mut partial = Results::new(3)?;
        partial
            .insert(2, Empty)
            .map_err(|_| "unexpected duplicate slot 2")?;
        partial
            .insert(0, Empty)
            .map_err(|_| "unexpected duplicate slot 0")?;
        drop(partial);
        assert_eq!(DROPPED.load(Ordering::Relaxed), 2);
        Ok(())
    }
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `Send + Sync + 'static`.
///
/// # Parameters
/// - `program` (`Effect<A, E, R>`): Lazy Effect description executed or transformed here.
/// - `selection` (`SharedFrameValue<Selection>`): The caller-backed race outcome.
/// - `side` (`Side`): The side supplied to this operation.
///
/// # Returns
/// Type: `Effect<A, E, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn contender<A, E, R>(
    program: Effect<A, E, R>,
    selection: SharedFrameValue<Selection>,
    side: Side,
    storage: &crate::EffectConstruction<R, E>,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let on_capacity = storage.on_capacity;
    Effect::new_in(storage, move |env, context, finish| {
        let admission = (|| {
            let frames = context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
            Ok::<_, MemoryError>((
                selection.try_clone()?,
                program.try_clone_preserving_refusal()?,
                frames.reserve()?,
                context.try_capture()?,
            ))
        })();
        let (selection, program, terminal, terminal_context) = match admission {
            Ok(admission) => admission,
            Err(error) => {
                return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
            }
        };
        program.execute(
            env,
            context,
            Once::prepared(terminal, move |outcome| {
                let outcome = runtime::publish(outcome, &terminal_context);
                // Select at publication, even if the coordinator polls the other branch first.
                selection.value().choose(side);
                runtime::finish(finish, outcome)
            }),
        )
    })
}

type Contenders<A, E, R> = (Effect<A, E, R>, Effect<A, E, R>);

fn clone_parallel_cleanup<E: Send + 'static>(
    execution: &crate::PreparedScopedExecution<E>,
) -> Result<crate::PreparedCleanupConfig<E>, MemoryError> {
    execution
        .cleanup_config()
        .and_then(crate::PreparedCleanupConfig::try_clone)
}

fn prepare_contenders<A, E, R>(
    left: &Effect<A, E, R>,
    right: &Effect<A, E, R>,
    selection: &SharedFrameValue<Selection>,
    storage: &crate::EffectConstruction<R, E>,
) -> Result<Contenders<A, E, R>, MemoryError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let left = contender(left.clone(), selection.try_clone()?, Side::Left, storage);
    let right = contender(right.clone(), selection.try_clone()?, Side::Right, storage);
    if let Some(error) = left
        .construction_error()
        .or_else(|| right.construction_error())
    {
        return Err(error);
    }
    Ok((left, right))
}

impl<A, E, R> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + Send + Sync + 'static,
{
    /// Select the first terminal outcome, then cancel and join the loser.
    /// Like the reference, retain loser cleanup failures, not its ordinary
    /// primary failure. Driver loss is additionally retained as an ownership
    /// defect. Submission errors abort admission and still join admitted work.
    ///
    /// # Type parameters
    /// - `A`: Application value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `right` (`Self`): Right-hand operation composed with this one.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn race(
        self,
        storage: &crate::EffectConstruction<R, E>,
        execution: &crate::PreparedScopedExecution<E>,
        right: Self,
    ) -> Self {
        let on_capacity = storage.on_capacity;
        let recipes = match storage.try_clone() {
            Ok(recipes) => recipes,
            Err(error) => return Self::construction_refused(storage, error),
        };
        let cleanup = match clone_parallel_cleanup(execution) {
            Ok(cleanup) => cleanup,
            Err(error) => return Self::construction_refused(storage, error),
        };
        Scope::scoped(storage, execution, move |scope| {
            let inner_recipes = match recipes.try_clone() {
                Ok(inner_recipes) => inner_recipes,
                Err(error) => return Self::construction_refused(&recipes, error),
            };
            let cleanup = match cleanup.try_clone() {
                Ok(cleanup) => cleanup,
                Err(error) => return Self::construction_refused(&recipes, error),
            };
            let left = self.clone();
            let right = right.clone();
            Self::new_in(&recipes, move |env, context, finish| {
                let admission = (|| {
                    let frames = context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
                    let selection = frames.reserve()?.initialize_shared(Selection::new());
                    let (left, right) =
                        prepare_contenders(&left, &right, &selection, &inner_recipes)?;
                    let contexts = context.race_children()?;
                    let cleanup = cleanup.reserve_failures()?;
                    Ok::<_, MemoryError>((
                        left,
                        right,
                        contexts,
                        selection,
                        scope.try_clone()?,
                        frames.reserve()?,
                        frames.reserve()?,
                        FutureReservation::reserve(frames)?,
                        cleanup,
                    ))
                })();
                let (
                    left,
                    right,
                    (left_context, right_context),
                    selection,
                    admitted,
                    after_left,
                    after_right,
                    settle,
                    cleanup,
                ) = match admission {
                    Ok(admission) => admission,
                    Err(error) => {
                        return runtime::finish(
                            finish,
                            runtime::capacity_failure(on_capacity, error),
                        );
                    }
                };
                let admission_env = Arc::clone(&env);
                scope.start_parallel(
                    left,
                    &admission_env,
                    left_context,
                    Once::prepared(after_left, move |left: Exit<Fiber<A, E>, E>| {
                        match left.into_failure() {
                            Ok(left) => admitted.start_parallel(
                                right,
                                &env,
                                right_context,
                                Once::prepared(after_right, move |right: Exit<Fiber<A, E>, E>| {
                                    match right.into_failure() {
                                        Ok(right) => settle.start(
                                            || {
                                                settle_race(
                                                    left, right, selection, context, cleanup,
                                                )
                                            },
                                            finish,
                                        ),
                                        Err(failure) => runtime::finish(finish, failure),
                                    }
                                }),
                            ),
                            Err(failure) => runtime::finish(finish, failure),
                        }
                    }),
                )
            })
        })
    }

    /// Run at most the explicit positive number of independently scheduled
    /// workers. Results retain input order and move without A/E Clone bounds.
    /// A terminal failure stops reservations and cancels/joins all workers;
    /// subsequent child cleanup failures are retained in completion order.
    /// A nonempty run requires linked child cancellation storage in its run
    /// frames, in addition to the worker and continuation frames.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `concurrency` (`NonZeroUsize`): Positive bound on independently admitted work.
    /// - `programs` (`Vec<Self>`): The programs supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<Vec<A>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn all_concurrent(
        storage: &crate::EffectConstruction<R, E>,
        execution: &crate::PreparedScopedExecution<E>,
        concurrency: NonZeroUsize,
        programs: Vec<Self>,
    ) -> Effect<Vec<A>, E, R> {
        concurrent(
            storage,
            execution,
            concurrency,
            Programs(Inputs::Owned(programs)),
        )
    }

    /// Reuse an already shared immutable description collection without copying
    /// its elements or converting another Vec into shared storage.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `concurrency` (`NonZeroUsize`): Positive bound on independently admitted work.
    /// - `programs` (`Arc<[Self]>`): The programs supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<Vec<A>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn all_concurrent_shared(
        storage: &crate::EffectConstruction<R, E>,
        execution: &crate::PreparedScopedExecution<E>,
        concurrency: NonZeroUsize,
        programs: Arc<[Self]>,
    ) -> Effect<Vec<A>, E, R> {
        concurrent(
            storage,
            execution,
            concurrency,
            Programs(Inputs::Shared(programs)),
        )
    }

    /// Borrow immutable inputs while creating each selected operation. Inputs
    /// are shared once; neither input nor result/error payloads are cloned.
    /// The callback runs lazily on a worker outside bookkeeping locks. Any data
    /// captured by its returned reusable Effect must have its own valid ownership.
    ///
    /// # Type parameters
    /// - `T`: Value or item type. Additional bound: `Send + Sync + 'static`.
    /// - `F`: Callback or field-definition type. Additional bound: `Fn(&T) -> Self + Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `concurrency` (`NonZeroUsize`): Positive bound on independently admitted work.
    /// - `values` (`Vec<T>`): Owned values processed in their declared order.
    /// - `transform` (`F`): Callback applied to the selected value or error.
    ///
    /// # Returns
    /// Type: `Effect<Vec<A>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn for_each_concurrent<T, F, V>(
        storage: &crate::EffectConstruction<R, E>,
        execution: &crate::PreparedScopedExecution<E>,
        concurrency: NonZeroUsize,
        values: V,
        transform: F,
    ) -> Effect<Vec<A>, E, R>
    where
        T: Send + Sync + 'static,
        V: AsRef<[T]> + Send + Sync + 'static,
        F: Fn(&T) -> Self + Send + Sync + 'static,
    {
        concurrent(
            storage,
            execution,
            concurrency,
            Values {
                inputs: values,
                transform,
                _item: std::marker::PhantomData,
            },
        )
    }

    /// Borrow inputs that are already shared, retaining their existing allocation.
    /// This also avoids the initial owned Vec-to-Arc collection conversion.
    ///
    /// # Type parameters
    /// - `T`: Value or item type. Additional bound: `Send + Sync + 'static`.
    /// - `F`: Callback or field-definition type. Additional bound: `Fn(&T) -> Self + Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `concurrency` (`NonZeroUsize`): Positive bound on independently admitted work.
    /// - `values` (`Arc<[T]>`): Owned values processed in their declared order.
    /// - `transform` (`F`): Callback applied to the selected value or error.
    ///
    /// # Returns
    /// Type: `Effect<Vec<A>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn for_each_concurrent_shared<T, F>(
        storage: &crate::EffectConstruction<R, E>,
        execution: &crate::PreparedScopedExecution<E>,
        concurrency: NonZeroUsize,
        values: Arc<[T]>,
        transform: F,
    ) -> Effect<Vec<A>, E, R>
    where
        T: Send + Sync + 'static,
        F: Fn(&T) -> Self + Send + Sync + 'static,
    {
        concurrent(
            storage,
            execution,
            concurrency,
            Values {
                inputs: values,
                transform,
                _item: std::marker::PhantomData,
            },
        )
    }
}

///
/// # Type parameters
/// - `A`: Bounds: `Send + 'static`.
/// - `E`: Bounds: `Send + 'static`.
///
/// # Parameters
/// - `left` (`Fiber<A, E>`): The left supplied to this operation.
/// - `right` (`Fiber<A, E>`): Right-hand operation composed with this one.
/// - `selection` (`SharedFrameValue<Selection>`): The caller-backed race outcome.
/// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
///
/// # Returns
/// Type: `Exit<A, E>`.
/// Returns `Exit<A, E>`.
async fn settle_race<A: Send + 'static, E: Send + 'static>(
    left: Fiber<A, E>,
    right: Fiber<A, E>,
    selection: SharedFrameValue<Selection>,
    context: Context,
    cleanup: crate::CleanupFailures<E>,
) -> Exit<A, E> {
    // A lost driver never reaches contender's completion continuation. Guarded
    // terminal status also wakes selection, so loss cannot strand the race.
    let left_status = pin!(left.settled());
    let right_status = pin!(right.settled());
    let statuses = pin!(select(left_status, right_status));
    let selected = pin!(selection.value().winner());
    let winner = match select(selected, statuses).await {
        Either::Left((winner, _)) => winner,
        Either::Right((Either::Left((Err(error), _)) | Either::Right((Err(error), _)), _)) => {
            return Exit::Fail(error);
        }
        Either::Right((Either::Left((Ok(_), _)), _)) => {
            selection.value().choose(Side::Left);
            selection.value().winner().await
        }
        Either::Right((Either::Right((Ok(_), _)), _)) => {
            selection.value().choose(Side::Right);
            selection.value().winner().await
        }
    };
    match winner {
        Side::Left => right.cancel(),
        Side::Right => left.cancel(),
    }
    let (left, right) = join(left.take_owned(), right.take_owned()).await;
    let (winner, loser) = match winner {
        Side::Left => (left, right),
        Side::Right => (right, left),
    };
    context.inherit_protection(winner.protected);
    let winner = runtime::publish(winner.outcome, &context);
    let include_primary = !matches!(loser.origin, JoinedOrigin::Program);
    let contributes = match &loser.outcome {
        Exit::FinalizationFailed(_) => true,
        Exit::Success(_) => false,
        Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted => include_primary,
    };
    if !contributes {
        return match catch_unwind(AssertUnwindSafe(|| drop(loser.outcome))) {
            Ok(()) => winner,
            Err(panic) => {
                let mut combined =
                    crate::PreparedCleanupAccumulator::from_reserved(winner, cleanup);
                combined.append_cleanup(Exit::Die(Defect::from_panic(panic)));
                combined.finish()
            }
        };
    }
    let mut combined = crate::PreparedCleanupAccumulator::from_reserved(winner, cleanup);
    if let Err(panic) = catch_unwind(AssertUnwindSafe(|| {
        combined.append_loser(loser.outcome, include_primary);
    })) {
        combined.append_cleanup(Exit::Die(Defect::from_panic(panic)));
    }
    combined.finish()
}

/// Provides indexed effect jobs to the parallel coordinator.
trait Source<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>:
    Send + Sync + 'static
{
    type Ticket: Send;

    ///
    /// # Returns
    /// Type: `usize`.
    fn count(&self) -> usize;
    ///
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    fn is_empty(&self) -> bool;
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `index` (`usize`): Position of the selected item in its ordered collection.
    ///
    /// # Returns
    /// Type: `Option<Effect<A, E, R>>`.
    /// Returns the value when present, or `None`.
    fn reserve(&self, index: usize) -> Option<Self::Ticket>;

    fn job(&self, ticket: Self::Ticket) -> Option<Effect<A, E, R>>;
}

/// Typed programs used by parallel.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
/// - `R`: Environment type. Bound or type: `Send + Sync + 'static`.
struct Programs<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    Inputs<Effect<A, E, R>>,
);
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Source<A, E, R>
    for Programs<A, E, R>
{
    type Ticket = usize;

    ///
    /// # Returns
    /// Type: `usize`.
    fn count(&self) -> usize {
        self.0.as_slice().len()
    }
    ///
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    fn is_empty(&self) -> bool {
        self.0.as_slice().is_empty()
    }
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `index` (`usize`): Position of the selected item in its ordered collection.
    ///
    /// # Returns
    /// Type: `Option<Effect<A, E, R>>`.
    /// Returns the value when present, or `None`.
    fn reserve(&self, index: usize) -> Option<Self::Ticket> {
        Some(index)
    }

    fn job(&self, index: usize) -> Option<Effect<A, E, R>> {
        self.0.as_slice().get(index).cloned()
    }
}

/// Typed values used by parallel.
///
/// # Type parameters
/// - `T`: Value or item type.
/// - `F`: Callback or field-definition type.
struct Values<T, F, V> {
    inputs: V,
    transform: F,
    _item: std::marker::PhantomData<fn() -> T>,
}

enum Inputs<T> {
    Owned(Vec<T>),
    Shared(Arc<[T]>),
}

impl<T> Inputs<T> {
    fn as_slice(&self) -> &[T] {
        match self {
            Self::Owned(values) => values,
            Self::Shared(values) => values,
        }
    }
}

impl<A, E, R, T, F, V> Source<A, E, R> for Values<T, F, V>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    T: Send + Sync + 'static,
    V: AsRef<[T]> + Send + Sync + 'static,
    F: Fn(&T) -> Effect<A, E, R> + Send + Sync + 'static,
{
    type Ticket = usize;

    ///
    /// # Returns
    /// Type: `usize`.
    fn count(&self) -> usize {
        self.inputs.as_ref().len()
    }
    ///
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    fn is_empty(&self) -> bool {
        self.inputs.as_ref().is_empty()
    }
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `index` (`usize`): Position of the selected item in its ordered collection.
    ///
    /// # Returns
    /// Type: `Option<Effect<A, E, R>>`.
    /// Returns the value when present, or `None`.
    fn reserve(&self, index: usize) -> Option<Self::Ticket> {
        Some(index)
    }

    fn job(&self, index: usize) -> Option<Effect<A, E, R>> {
        self.inputs
            .as_ref()
            .get(index)
            .map(|value| (self.transform)(value))
    }
}

struct Queue<I, F> {
    values: Mutex<I>,
    count: usize,
    transform: F,
}

impl<A, E, R, T, F, I> Source<A, E, R> for Queue<I, F>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    I: Iterator<Item = T> + Send + 'static,
    T: Send + 'static,
    F: Fn(T) -> Effect<A, E, R> + Send + Sync + 'static,
{
    type Ticket = T;

    fn count(&self) -> usize {
        self.count
    }

    fn is_empty(&self) -> bool {
        self.count == 0
    }

    fn reserve(&self, _: usize) -> Option<T> {
        self.values
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .next()
    }

    fn job(&self, value: T) -> Option<Effect<A, E, R>> {
        Some((self.transform)(value))
    }
}

/// Consume a funded queue once. Move each value out when the coordinator reserves
/// its result index, and construct the operation on the worker outside the locks.
pub fn for_each_concurrent_queue<A, E, R, T, F, I>(
    storage: &crate::EffectConstruction<R, E>,
    execution: &crate::PreparedScopedExecution<E>,
    concurrency: NonZeroUsize,
    queue: (usize, I),
    transform: F,
) -> Effect<Vec<A>, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + Send + Sync + 'static,
    I: Iterator<Item = T> + Send + 'static,
    T: Send + 'static,
    F: Fn(T) -> Effect<A, E, R> + Send + Sync + 'static,
{
    let (count, values) = queue;
    concurrent(
        storage,
        execution,
        concurrency,
        Queue {
            values: Mutex::new(values),
            count,
            transform,
        },
    )
}

struct WorkerSlot<E: Send + 'static> {
    fiber: Option<Fiber<(), E>>,
    origin: Option<ParallelContextReservation>,
    next: WorkerSlots<E>,
}

// The slot contains handles only. It never treats their referents as pinned
// fields or projects a pinned reference to either handle.
impl<E: Send + 'static> Unpin for WorkerSlot<E> {}

impl<E: Send + 'static> Drop for WorkerSlot<E> {
    fn drop(&mut self) {
        if let Some(fiber) = &self.fiber {
            fiber.clear_join_waker();
        }
    }
}

struct WorkerSlots<E: Send + 'static>(Option<PinnedValue<'static, WorkerSlot<E>>>);

struct WorkerAdmissions<E: Send + 'static, R: Send + Sync + 'static> {
    vacant: WorkerSlots<E>,
    admitted: WorkerSlots<E>,
    program: Effect<(), E, R>,
}

impl<E: Send + 'static> WorkerSlots<E> {
    fn reserve(frames: &FramePool<'static>, count: usize) -> Result<Self, MemoryError> {
        let mut slots = Self(None);
        for _ in 0..count {
            let frame = frames.reserve()?;
            let origin = ParallelContextReservation::reserve(frames)?;
            slots = Self(Some(frame.initialize(WorkerSlot {
                fiber: None,
                origin: Some(origin),
                next: slots,
            })));
        }
        Ok(slots)
    }

    fn pop(&mut self) -> Option<PinnedValue<'static, WorkerSlot<E>>> {
        let mut slot = self.0.take()?;
        std::mem::swap(self, &mut slot.as_pin_mut().get_mut().next);
        Some(slot)
    }

    fn push(&mut self, mut slot: PinnedValue<'static, WorkerSlot<E>>) {
        std::mem::swap(self, &mut slot.as_pin_mut().get_mut().next);
        self.0 = Some(slot);
    }

    fn reverse(mut self) -> Self {
        let mut ordered = Self(None);
        while let Some(slot) = self.pop() {
            ordered.push(slot);
        }
        ordered
    }

    fn remove(&mut self, index: usize) -> Option<PinnedValue<'static, WorkerSlot<E>>> {
        let mut cursor = &mut self.0;
        for _ in 0..index {
            cursor = &mut cursor.as_mut()?.as_pin_mut().get_mut().next.0;
        }
        let mut slot = cursor.take()?;
        *cursor = slot.as_pin_mut().get_mut().next.0.take();
        Some(slot)
    }

    fn next_ready(&mut self, waker: &std::task::Waker) -> Option<Fiber<(), E>> {
        let mut cursor = &self.0;
        let mut index = 0;
        let mut selected = None;
        while let Some(slot) = cursor {
            let slot = slot.as_pin_ref().get_ref();
            if let Some(order) = slot
                .fiber
                .as_ref()
                .and_then(|fiber| fiber.join_ready(waker))
            {
                // Fibers already ready as joining starts were visited in
                // admission order. Later fibers are visited by publication.
                if selected.is_none_or(|(_, previous)| order < previous) {
                    selected = Some((index, order));
                }
                if matches!(order, crate::fiber::JoinPublication::AlreadyReady) {
                    break;
                }
            }
            cursor = &slot.next.0;
            index += 1;
        }
        let mut slot = self.remove(selected?.0)?;
        let fiber = slot.as_pin_mut().get_mut().fiber.take()?;
        fiber.clear_join_waker();
        Some(fiber)
    }
}

impl<E: Send + 'static> Drop for WorkerSlots<E> {
    fn drop(&mut self) {
        while self.pop().is_some() {}
    }
}

// enumerate supplies identities; the finite take length derives from input.
// There is no numeric sentinel, scheduler quantum, or allocation cutoff.
/// Type alias for reservations in parallel.
type Reservations = Enumerate<RepeatN<()>>;

/// Typed collection used by parallel.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
struct Collection<A, E> {
    reservations: Reservations,
    values: Results<A>,
    terminal: Option<Exit<Vec<A>, E>>,
    cleanup: crate::CleanupFailures<E>,
    cleanup_first: Option<CleanupFailure<E>>,
    cleanup_output: Option<crate::CleanupFailures<E>>,
}

impl<A, E> Collection<A, E> {
    fn retain_cleanup(&mut self, failures: &mut outcome::CleanupEntries<E>) {
        if self.cleanup_first.is_none() {
            self.cleanup_first = failures.next();
        }
        failures.retain_in(&mut self.cleanup);
    }
}

/// The returned Vec's allocation also holds a temporary initialization bitmap
/// in its spare capacity. Workers place results by index without moving them.
struct Results<A> {
    values: Vec<MaybeUninit<A>>,
    initialized: usize,
}

impl<A> Results<A> {
    fn new(len: usize) -> Result<Self, MemoryError> {
        let bytes = if size_of::<A>() == 0 {
            0
        } else {
            len.div_ceil(8)
        };
        let extra = if bytes == 0 {
            0
        } else {
            bytes.div_ceil(size_of::<A>())
        };
        let capacity = len
            .checked_add(extra)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        std::alloc::Layout::array::<A>(capacity).map_err(|_| MemoryError::ArithmeticOverflow)?;
        let mut values = Vec::new();
        values
            .try_reserve_exact(capacity)
            .map_err(|_| MemoryError::NoSlot)?;
        values.resize_with(len, MaybeUninit::uninit);
        if bytes != 0 {
            // SAFETY: the checked spare capacity holds at least `bytes`
            // bytes, disjoint from the result elements.
            unsafe {
                values
                    .as_mut_ptr()
                    .add(len)
                    .cast::<u8>()
                    .write_bytes(0, bytes);
            };
        }
        Ok(Self {
            values,
            initialized: 0,
        })
    }

    fn insert(&mut self, index: usize, value: A) -> Result<(), A> {
        let len = self.values.len();
        if index >= len || self.initialized == len {
            return Err(value);
        }
        let slot_index = if size_of::<A>() == 0 {
            self.initialized
        } else {
            index
        };
        let bitmap = self.values.as_mut_ptr().wrapping_add(len).cast::<u8>();
        let Some(slot) = self.values.get_mut(slot_index) else {
            return Err(value);
        };
        if size_of::<A>() != 0 {
            let mask = 1 << (index % 8);
            // SAFETY: index is in bounds and each bitmap byte is initialized
            // when created. Spare-capacity metadata is disjoint from slot.
            let byte = unsafe { &mut *bitmap.add(index / 8) };
            if *byte & mask != 0 {
                return Err(value);
            }
            *byte |= mask;
        }
        slot.write(value);
        self.initialized += 1;
        Ok(())
    }

    fn into_values(mut self) -> Option<Vec<A>> {
        if self.initialized != self.values.len() {
            return None;
        }
        self.initialized = 0;
        let (ptr, len, capacity) = std::mem::take(&mut self.values).into_raw_parts();
        // SAFETY: all result slots are initialized, and MaybeUninit<A> and A
        // have identical layout. Bitmap bytes are outside the returned length.
        Some(unsafe { Vec::from_raw_parts(ptr.cast(), len, capacity) })
    }

    fn take(&mut self, index: usize) -> Option<A> {
        if self.initialized == 0 {
            return None;
        }
        let len = self.values.len();
        let slot_index = if size_of::<A>() == 0 {
            self.initialized - 1
        } else {
            index
        };
        let bitmap = self.values.as_mut_ptr().wrapping_add(len).cast::<u8>();
        let slot = self.values.get_mut(slot_index)?;
        if size_of::<A>() != 0 {
            let mask = 1 << (index % 8);
            // SAFETY: the slot check bounds index; initialized bitmap bytes in
            // spare capacity are disjoint from the borrowed result slot.
            let byte = unsafe { &mut *bitmap.add(index / 8) };
            if *byte & mask == 0 {
                return None;
            }
            *byte &= !mask;
        }
        self.initialized -= 1;
        // SAFETY: the bit proves initialization for a non-ZST. For a ZST,
        // the count identifies the last initialized slot.
        Some(unsafe { slot.assume_init_read() })
    }
}

impl<A> Drop for Results<A> {
    fn drop(&mut self) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        for index in 0..self.values.len() {
            if let Some(value) = self.take(index) {
                failures.capture(move || drop(value));
            }
        }
        // Every initialized element has retired before vector backing leaves,
        // including when multiple destructors fail or a primary unwind exists.
        failures.finish();
    }
}

/// Variants of recorded used by parallel.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
enum Recorded<A, E> {
    First,
    AdditionalPrimary(PrimaryOutcome<E>, outcome::CleanupEntries<E>),
    AdditionalOutcome(Exit<Vec<A>, E>),
}

/// Typed batch used by parallel.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
/// - `R`: Environment type. Bound or type: `Send + Sync + 'static`.
/// - `S`: Service or storage type.
struct Batch<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, S: Source<A, E, R>> {
    source: SharedFrameValue<S>,
    cancellation: Cancellation,
    state: Mutex<Collection<A, E>>,
    on_capacity: fn(MemoryError) -> E,
    required_environment: std::marker::PhantomData<fn() -> R>,
}

impl<A, E, R, S> Batch<A, E, R, S>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    S: Source<A, E, R>,
{
    ///
    /// # Returns
    /// Type: `Option<usize>`.
    /// Returns the value when present, or `None`.
    fn reserve(&self) -> Option<(usize, Option<S::Ticket>)> {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.terminal.is_some() || self.cancellation.is_requested() {
            None
        } else {
            state
                .reservations
                .next()
                .map(|(index, ())| (index, self.source.value().reserve(index)))
        }
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `index` (`usize`): Position of the selected item in its ordered collection.
    /// - `outcome` (`Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `()`.
    fn record(&self, index: usize, outcome: Exit<A, E>) {
        match outcome.into_failure() {
            Ok(value) => {
                let unplaced = {
                    let mut state = self
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    state.values.insert(index, value).err()
                };
                if let Some(unplaced) = unplaced {
                    drop(unplaced);
                    self.record_failure(Exit::Die(Defect::from(
                        LibraryDefect::ParallelResultMissing,
                    )));
                }
            }
            Err(failure) => self.record_failure(failure),
        }
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `failure` (`Exit<Vec<A>, E>`): Expected error or cleanup failure retained in this outcome.
    ///
    /// # Returns
    /// Type: `()`.
    fn record_failure(&self, failure: Exit<Vec<A>, E>) {
        let recorded = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.terminal.is_none() {
                state.terminal = Some(failure);
                drop(state);
                Recorded::First
            } else {
                match failure {
                    Exit::FinalizationFailed(details) => {
                        let mut entries =
                            outcome::CleanupEntries::tail(details.first, details.rest);
                        state.retain_cleanup(&mut entries);
                        drop(state);
                        Recorded::AdditionalPrimary(details.primary, entries)
                    }
                    other @ (Exit::Success(_)
                    | Exit::Fail(_)
                    | Exit::Die(_)
                    | Exit::Interrupted) => {
                        drop(state);
                        Recorded::AdditionalOutcome(other)
                    }
                }
            }
        };
        match recorded {
            Recorded::First => {
                let _ = self.cancellation.request();
            }
            Recorded::AdditionalOutcome(failure) => {
                // Source semantics ignore a later ordinary primary failure.
                drop(failure);
            }
            Recorded::AdditionalPrimary(primary, entries) => {
                let mut failures = crate::defect::CleanupUnwinds::new();
                failures.capture(|| drop(primary));
                failures.capture(|| drop(entries));
                failures.finish();
            }
        }
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `failure` (`Exit<Vec<A>, E>`): Expected error or cleanup failure retained in this outcome.
    ///
    /// # Returns
    /// Type: `()`.
    fn record_worker_failure(&self, failure: Exit<Vec<A>, E>) {
        let secondary = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.terminal.is_none() {
                state.terminal = Some(failure);
                drop(state);
                None
            } else {
                drop(state);
                Some(failure)
            }
        };
        match secondary {
            None => {
                let _ = self.cancellation.request();
            }
            Some(failure) => {
                // Lost worker ownership is additional infrastructure failure,
                // not an ordinary losing application error that can be ignored.
                let mut failures = outcome::cleanup_failures(failure);
                self.state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .retain_cleanup(&mut failures);
            }
        }
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Exit<Vec<A>, E>`.
    /// Returns `Exit<Vec<A>, E>`.
    fn finish(&self) -> Exit<Vec<A>, E> {
        let (terminal, values, first_cleanup, cleanup, cleanup_output) = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            (
                state.terminal.take(),
                std::mem::replace(
                    &mut state.values,
                    Results {
                        values: Vec::new(),
                        initialized: 0,
                    },
                ),
                state.cleanup_first.take(),
                std::mem::take(&mut state.cleanup),
                state.cleanup_output.take(),
            )
        };
        let outcome = match terminal {
            Some(terminal) => discard_partial(terminal, values),
            None if self.cancellation.is_requested() => discard_partial(Exit::Interrupted, values),
            None => match catch_unwind(AssertUnwindSafe(|| values.into_values())) {
                Ok(Some(values)) => Exit::Success(values),
                Ok(None) => Exit::Die(Defect::from(LibraryDefect::ParallelResultMissing)),
                Err(panic) => Exit::Die(Defect::from_panic(panic)),
            },
        };
        let Some(first_cleanup) = first_cleanup else {
            return outcome;
        };
        let Some(cleanup_output) = cleanup_output else {
            return Exit::Die(Defect::from(LibraryDefect::MissingInterpreterOutcome));
        };
        let mut combined =
            crate::PreparedCleanupAccumulator::from_reserved(outcome, cleanup_output);
        combined.push(first_cleanup);
        for failure in cleanup {
            combined.push(failure);
        }
        combined.finish()
    }
}

///
/// # Type parameters
/// - `A`: Successful application-value type.
/// - `E`: Expected application-error type.
///
/// # Parameters
/// - `terminal` (`Exit<Vec<A>, E>`): The terminal supplied to this operation.
/// - `values` (`Results<A>`): Owned values processed in their declared order.
///
/// # Returns
/// Type: `Exit<Vec<A>, E>`.
/// Returns `Exit<Vec<A>, E>`.
fn discard_partial<A, E>(terminal: Exit<Vec<A>, E>, values: Results<A>) -> Exit<Vec<A>, E> {
    match catch_unwind(AssertUnwindSafe(|| drop(values))) {
        Ok(()) => terminal,
        Err(panic) => outcome::append_cleanup(terminal, Exit::Die(Defect::from_panic(panic))),
    }
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `HasTaskSpawner + Send + Sync + 'static`.
/// - `S`: State or store value type. Additional bound: `Source<A, E, R>`.
///
/// # Parameters
/// - `concurrency` (`NonZeroUsize`): Positive bound on independently admitted work.
/// - `source` (`S`): Immutable job descriptions shared by each execution.
///
/// # Returns
/// Type: `Effect<Vec<A>, E, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn concurrent<A, E, R, S>(
    storage: &crate::EffectConstruction<R, E>,
    execution: &crate::PreparedScopedExecution<E>,
    concurrency: NonZeroUsize,
    source: S,
) -> Effect<Vec<A>, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + Send + Sync + 'static,
    S: Source<A, E, R>,
{
    let selected = match storage.try_clone() {
        Ok(selected) => selected,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let source = match storage.capture(source) {
        Ok(source) => source,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let cleanup = match clone_parallel_cleanup(execution) {
        Ok(cleanup) => cleanup,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    effect_scope! {
        storage: storage, execution: execution,
        body: move |scope| {
        let source = match source.try_clone() {
            Ok(source) => source,
            Err(error) => return Effect::construction_refused(&selected, error),
        };
        let worker_storage = match selected.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(&selected, error),
        };
        let cleanup = match cleanup.try_clone() {
            Ok(cleanup) => cleanup,
            Err(error) => return Effect::construction_refused(&selected, error),
        };
        let on_capacity = selected.on_capacity;
        Effect::new_in(&selected, move |env, context, finish| {
            let source = match source.try_clone() {
                Ok(source) => source,
                Err(error) => return runtime::finish(finish, runtime::capacity_failure(on_capacity, error)),
            };
            let count = source.value().count();
            let workers = concurrency.get().min(count);
            if source.value().is_empty() {
                return runtime::finish(finish, Exit::Success(Vec::new()));
            }
            let cancellation = match context.reserve_linked_cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return runtime::finish(finish, runtime::capacity_failure(on_capacity, error)),
            };
            let (batch, join, vacant, cleanup_entries, cleanup_output) = match context.frames().ok_or(MemoryError::MissingRuntimeStorage)
                .and_then(|frames| Ok((
                    frames.reserve::<Batch<A, E, R, S>>()?,
                    FutureReservation::reserve(frames)?,
                    WorkerSlots::reserve(frames, workers)?,
                    cleanup.reserve_failures()?,
                    cleanup.reserve_failures()?,
                ))) {
                Ok(reserved) => reserved,
                Err(error) => return runtime::finish(finish, runtime::capacity_failure(on_capacity, error)),
            };
            let values = match Results::new(count) {
                Ok(values) => values,
                Err(error) => return runtime::finish(finish, runtime::capacity_failure(on_capacity, error)),
            };
            let batch = batch.initialize_shared(Batch {
                source,
                cancellation,
                state: Mutex::new(Collection {
                    reservations: std::iter::repeat_n((), count).enumerate(),
                    values,
                    terminal: None,
                    cleanup: cleanup_entries,
                    cleanup_first: None,
                    cleanup_output: Some(cleanup_output),
                }),
                on_capacity,
                required_environment: std::marker::PhantomData,
            });
            let worker_batch = match batch.try_clone() {
                Ok(worker_batch) => worker_batch,
                Err(error) => return runtime::finish(finish, runtime::capacity_failure(on_capacity, error)),
            };
            let scope = match scope.try_clone() {
                Ok(scope) => scope,
                Err(error) => return runtime::finish(finish, runtime::capacity_failure(on_capacity, error)),
            };
            let program = worker(&worker_storage, worker_batch);
            if let Some(error) = program.construction_error() {
                return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
            }
            submit_workers(
                scope,
                batch,
                WorkerAdmissions { vacant, admitted: WorkerSlots(None), program },
                env,
                context,
                move |submitted| match submitted {
                    Ok((batch, fibers)) => join.start(|| join_workers(batch, fibers), finish),
                    Err(failure) => {
                        drop(join);
                        runtime::finish(finish, failure)
                    }
                },
            )
        })
        },
    }
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `Send + Sync + 'static`.
/// - `S`: State or store value type. Additional bound: `Source<A, E, R>`.
///
/// # Parameters
/// - `batch` (`SharedFrameValue<Batch<A, E, R, S>>`): Ordered group of values processed together.
///
/// # Returns
/// Type: `Effect<(), E, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn worker<A, E, R, S>(
    storage: &crate::EffectConstruction<R, E>,
    batch: SharedFrameValue<Batch<A, E, R, S>>,
) -> Effect<(), E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    S: Source<A, E, R>,
{
    Effect::new_in(storage, move |env, context, finish| {
        let on_capacity = batch.value().on_capacity;
        let pending = match context
            .frames()
            .ok_or(MemoryError::MissingRuntimeStorage)
            .and_then(FutureReservation::reserve)
        {
            Ok(pending) => pending,
            Err(error) => {
                return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
            }
        };
        let batch = match batch.try_clone() {
            Ok(batch) => batch,
            Err(error) => {
                return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
            }
        };
        pending.start(
            || async move {
                let batch = batch.value();
                while let Some((index, ticket)) = batch.reserve() {
                    let origin = context
                        .frames()
                        .ok_or(MemoryError::MissingRuntimeStorage)
                        .and_then(ParallelContextReservation::reserve)
                        .and_then(|origin| Ok((origin, context.cancellation.try_clone()?)));
                    let item = match origin.and_then(|(origin, cancellation)| {
                        context.parallel_prepared(cancellation, origin)
                    }) {
                        Ok(context) => context,
                        Err(error) => {
                            batch.record(index, runtime::capacity_failure(on_capacity, error));
                            break;
                        }
                    };
                    let outcome = match catch_unwind(AssertUnwindSafe(|| {
                        ticket.and_then(|ticket| batch.source.value().job(ticket))
                    })) {
                        Ok(Some(program)) => {
                            runtime::evaluate_context(program, Arc::clone(&env), &item).await
                        }
                        Ok(None) => Exit::Die(Defect::from(LibraryDefect::ParallelResultMissing)),
                        Err(panic) => Exit::Die(Defect::from_panic(panic)),
                    };
                    batch.record(index, outcome);
                }
                Exit::Success(())
            },
            finish,
        )
    })
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `HasTaskSpawner + Send + Sync + 'static`.
/// - `S`: State or store value type. Additional bound: `Source<A, E, R>`.
///
/// # Parameters
/// - `scope` (`Scope<E>`): Owner that joins child work and releases resources at close.
/// - `batch` (`SharedFrameValue<Batch<A, E, R, S>>`): Ordered group of values processed together.
/// - `workers`: The shared recipe and the slots reserved for its submissions.
/// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
/// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
/// - `settle`: Starts the reserved join or delivers a submission failure.
///
/// # Returns
/// Type: `Step`.
/// Returns `Step`.
fn submit_workers<A, E, R, S>(
    scope: impl std::borrow::Borrow<Scope<E>>,
    batch: SharedFrameValue<Batch<A, E, R, S>>,
    mut workers: WorkerAdmissions<E, R>,
    env: Arc<R>,
    context: Context,
    settle: impl FnOnce(
        Result<(SharedFrameValue<Batch<A, E, R, S>>, WorkerSlots<E>), Exit<Vec<A>, E>>,
    ) -> Step
    + Send
    + 'static,
) -> Step
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + Send + Sync + 'static,
    S: Source<A, E, R>,
{
    let scope: &Scope<E> = std::borrow::Borrow::borrow(&scope);
    match workers.vacant.pop() {
        Some(mut slot) => {
            let retained_scope = match scope.try_clone() {
                Ok(scope) => scope,
                Err(error) => {
                    return settle(Err(runtime::capacity_failure(
                        batch.value().on_capacity,
                        error,
                    )));
                }
            };
            let program = match workers.program.try_clone_preserving_refusal() {
                Ok(program) => program,
                Err(error) => {
                    return settle(Err(runtime::capacity_failure(
                        batch.value().on_capacity,
                        error,
                    )));
                }
            };
            let cancellation = match batch.value().cancellation.try_clone() {
                Ok(cancellation) => cancellation,
                Err(error) => {
                    return settle(Err(runtime::capacity_failure(
                        batch.value().on_capacity,
                        error,
                    )));
                }
            };
            let Some(origin) = slot.as_pin_mut().get_mut().origin.take() else {
                return settle(Err(Exit::Die(Defect::from(
                    LibraryDefect::ParallelResultMissing,
                ))));
            };
            let child = match context.parallel_prepared(cancellation, origin) {
                Ok(child) => child,
                Err(error) => {
                    return settle(Err(runtime::capacity_failure(
                        batch.value().on_capacity,
                        error,
                    )));
                }
            };
            let admission_env = Arc::clone(&env);
            scope.start_parallel(
                program,
                &admission_env,
                child,
                runtime::continuation(move |fiber| match fiber.into_failure() {
                    Ok(fiber) => {
                        slot.as_pin_mut().get_mut().fiber = Some(fiber);
                        workers.admitted.push(slot);
                        submit_workers(retained_scope, batch, workers, env, context, settle)
                    }
                    Err(failure) => settle(Err(failure)),
                }),
            )
        }
        None => settle(Ok((batch, workers.admitted))),
    }
}

async fn join_workers<A, E, R, S>(
    batch: SharedFrameValue<Batch<A, E, R, S>>,
    fibers: WorkerSlots<E>,
) -> Exit<Vec<A>, E>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    S: Source<A, E, R>,
{
    let batch = batch.value();
    let mut fibers = fibers.reverse();
    while fibers.0.is_some() {
        let fiber = poll_fn(|context| {
            fibers
                .next_ready(context.waker())
                .map_or(Poll::Pending, Poll::Ready)
        })
        .await;
        let joined = fiber.take_owned().await;
        match joined.outcome.into_failure() {
            Ok(()) | Err(Exit::Interrupted) => {}
            Err(failure @ (Exit::Fail(_) | Exit::Die(_) | Exit::FinalizationFailed(_))) => {
                batch.record_worker_failure(failure);
            }
            Err(Exit::Success(_)) => {
                batch.record_worker_failure(Exit::Die(Defect::from(
                    LibraryDefect::ParallelResultMissing,
                )));
            }
        }
    }
    batch.finish()
}

#[cfg(test)]
mod result_retirement_tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Payload {
        index: usize,
        order: Arc<AtomicUsize>,
    }
    impl Drop for Payload {
        fn drop(&mut self) {
            let _ = self
                .order
                .try_update(Ordering::Relaxed, Ordering::Relaxed, |order| {
                    Some(order * 10 + self.index + 1)
                });
            if self.index != 3 {
                std::panic::resume_unwind(Box::new("result destructor panic"));
            }
        }
    }

    #[test]
    fn result_retirement_attempts_sparse_slots_in_order_and_preserves_primary_panic()
    -> Result<(), MemoryError> {
        for existing_unwind in [false, true] {
            let order = Arc::new(AtomicUsize::new(0));
            let mut results = Results::new(4)?;
            for index in [3, 0, 2] {
                assert!(
                    results
                        .insert(
                            index,
                            Payload {
                                index,
                                order: Arc::clone(&order)
                            }
                        )
                        .is_ok()
                );
            }
            let outcome = catch_unwind(AssertUnwindSafe(move || {
                if existing_unwind {
                    let _results = results;
                    std::panic::resume_unwind(Box::new("primary result unwind"));
                }
                drop(results);
            }));
            let expected = if existing_unwind {
                "primary result unwind"
            } else {
                "result destructor panic"
            };
            assert_eq!(
                outcome
                    .err()
                    .and_then(|payload| payload.downcast::<&str>().ok())
                    .as_deref(),
                Some(&expected)
            );
            assert_eq!(order.load(Ordering::Relaxed), 134);
        }
        Ok(())
    }
}
