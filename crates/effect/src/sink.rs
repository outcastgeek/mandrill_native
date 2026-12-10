//! Typed consumers for effectful stream elements.

/// Prepared fold storage retaining accumulator ownership.
mod prepared;
pub use prepared::{PreparedFoldPool, PreparedFoldValue};

use crate::effect_scope;
use crate::internal::runtime;
use crate::internal::workflow::{self, bind, success};
use crate::{Chunk, Defect, Effect, Exit, LibraryDefect, Stream, StreamReader};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;

/// Shared consumer callback dispatched through a Rust trait-object vtable.
/// Input, result, error, and environment types are still compile-time types.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `B`: Transformed value type.
/// - `E`: Domain-error type.
/// - `R`: Environment type.
type Consume<A, B, E, R> = Arc<dyn Fn(StreamReader<A, E, R>) -> Effect<B, E, R> + Send + Sync>;

/// A typed, scoped consumer of a Stream. Its result and domain-error types
/// remain attached to the source throughout execution and finalization.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `B`: Transformed value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
/// - `R`: Environment type. Bound or type: `Send + Sync + 'static`.
pub struct Sink<A: Send + 'static, B: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Reusable callback consuming one scoped stream reader.
    consume: Consume<A, B, E, R>,
}

impl<A: Send + 'static, B: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Clone
    for Sink<A, B, E, R>
{
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        Self {
            consume: Arc::clone(&self.consume),
        }
    }
}

impl<A: Send + 'static, B: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>
    Sink<A, B, E, R>
{
    #[must_use]
    /// Construct a `Sink` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `B`: Transformed output type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `consume` (`impl Fn(StreamReader<A, E, R>) -> Effect<B, E, R> + Send + Sync + 'static`): The consume supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(
        consume: impl Fn(StreamReader<A, E, R>) -> Effect<B, E, R> + Send + Sync + 'static,
    ) -> Self {
        Self {
            consume: Arc::new(consume),
        }
    }

    /// Execute or describe one run using the supplied environment and inputs.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `B`: Transformed output type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `stream` (`Stream<A, E, R>`): Scoped source of ordered chunks or events.
    ///
    /// # Returns
    /// Type: `Effect<B, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn run(
        &self,
        storage: &crate::EffectConstruction<R, E>,
        execution: &crate::PreparedScopedExecution<E>,
        stream: Stream<A, E, R>,
    ) -> Effect<B, E, R> {
        let retained = match storage.try_clone() {
            Ok(retained) => retained,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let sink = self.clone();
        effect_scope! {
            storage: storage, execution: execution,
            body: move |scope| {
                let sink = sink.clone();
                crate::effect! { bind; storage: &retained, program: stream.open(scope),
                    body: move |reader| (sink.consume)(reader), }
            },
        }
    }

    #[must_use]
    /// Consume stream items into an accumulator under the sink’s ownership.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `B`: Transformed output type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `initial` (`impl Fn() -> B + Send + Sync + 'static`): Initial value used before any state transition.
    /// - `step` (`impl Fn(B, A) -> Effect<B, E, R> + Send + Sync + 'static`): The step supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn fold(
        initial: impl Fn() -> B + Send + Sync + 'static,
        step: impl Fn(B, A) -> Effect<B, E, R> + Send + Sync + 'static,
    ) -> Self {
        let initial = Arc::new(initial);
        let step = Arc::new(step);
        Self::new(move |reader| {
            let initial = Arc::clone(&initial);
            let step = Arc::clone(&step);
            Effect::new(move |env, context, finish| {
                let state = match catch_unwind(AssertUnwindSafe(|| initial())) {
                    Ok(state) => state,
                    Err(panic) => {
                        return runtime::finish(finish, Exit::Die(Defect::from_panic(panic)));
                    }
                };
                fold_reader(reader.clone(), state, step.clone()).execute(env, context, finish)
            })
        })
    }
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `S`: State or store value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `Send + Sync + 'static`.
/// - `F`: Callback or field-definition type. Additional bound: `Fn(S, A) -> Effect<S, E, R> + Send + Sync + 'static`.
///
/// # Parameters
/// - `reader` (`StreamReader<A, E, R>`): Scoped handle used to pull further items.
/// - `state` (`S`): Current or replacement state owned by this operation.
/// - `step` (`Arc<F>`): The step supplied to this operation.
///
/// # Returns
/// Type: `workflow::Workflow<S, E, R>`.
/// Returns `workflow::Workflow<S, E, R>`.
fn fold_reader<A, S, E, R, F>(
    reader: StreamReader<A, E, R>,
    state: S,
    step: Arc<F>,
) -> workflow::Workflow<S, E, R>
where
    A: Send + 'static,
    S: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(S, A) -> Effect<S, E, R> + Send + Sync + 'static,
{
    bind(reader.pull(), move |chunk| match chunk {
        Chunk::End => success(state),
        values @ (Chunk::One(_) | Chunk::Values(_)) => {
            fold_chunk(reader, state, values.into_iter(), step)
        }
    })
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `S`: State or store value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `Send + Sync + 'static`.
/// - `F`: Callback or field-definition type. Additional bound: `Fn(S, A) -> Effect<S, E, R> + Send + Sync + 'static`.
///
/// # Parameters
/// - `reader` (`StreamReader<A, E, R>`): Scoped handle used to pull further items.
/// - `state` (`S`): Current or replacement state owned by this operation.
/// - `values` (`std::vec::IntoIter<A>`): Owned values processed in their declared order.
/// - `step` (`Arc<F>`): The step supplied to this operation.
///
/// # Returns
/// Type: `workflow::Workflow<S, E, R>`.
/// Returns `workflow::Workflow<S, E, R>`.
fn fold_chunk<A, S, E, R, F>(
    reader: StreamReader<A, E, R>,
    state: S,
    mut values: <Chunk<A> as IntoIterator>::IntoIter,
    step: Arc<F>,
) -> workflow::Workflow<S, E, R>
where
    A: Send + 'static,
    S: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(S, A) -> Effect<S, E, R> + Send + Sync + 'static,
{
    match values.next() {
        Some(value) => bind(step(state, value), move |state| {
            fold_chunk(reader, state, values, step)
        }),
        None => fold_reader(reader, state, step),
    }
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Sink<A, Vec<A>, E, R> {
    #[must_use]
    /// Collect consumed stream items under the declared collection bound.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `limit` (`Option<usize>`): The caller-supplied limit.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn collect(limit: Option<usize>) -> Self {
        Self {
            consume: Arc::new(move |reader| {
                collect_reader(reader, Arc::new(std::sync::Mutex::new(Vec::new())), limit)
            }),
        }
    }
}

/// Append one pulled chunk into the collection vector, returning `false` on limit overflow.
fn append_collected_chunk<A>(
    values: &std::sync::Mutex<Vec<A>>,
    chunk: Chunk<A>,
    limit: Option<usize>,
) -> Option<bool> {
    match chunk {
        Chunk::End => None,
        Chunk::One(value) => {
            let mut guard = values
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if limit.is_some_and(|limit| guard.len() >= limit) {
                drop(guard);
                return Some(false);
            }
            guard.push(value);
            drop(guard);
            Some(true)
        }
        Chunk::Values(chunk) => {
            let mut guard = values
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if limit.is_some_and(|limit| chunk.len() > limit.saturating_sub(guard.len())) {
                drop(guard);
                return Some(false);
            }
            if guard.is_empty() {
                *guard = chunk;
            } else {
                guard.extend(chunk);
            }
            drop(guard);
            Some(true)
        }
    }
}

/// Pull whole chunks into a collection vector while enforcing the optional item bound.
fn collect_reader<A, E, R>(
    reader: StreamReader<A, E, R>,
    values: Arc<std::sync::Mutex<Vec<A>>>,
    limit: Option<usize>,
) -> Effect<Vec<A>, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    crate::effect! {
        let next_reader = reader.clone();
        let next_values = Arc::clone(&values);
        let chunk = next_reader.pull()?;
        match append_collected_chunk(&next_values, chunk, limit) {
            None => std::mem::take(
                &mut *next_values
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner),
            ),
            Some(false) => crate::effect_die! {
                defect: Defect::from(LibraryDefect::StreamCollectionLimitExceeded),
            }?,
            Some(true) => collect_reader(next_reader, next_values, limit)?,
        }
    }
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Sink<A, (), E, R> {
    #[must_use]
    /// Apply the supplied callback to each consumed item in order.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `consume` (`impl Fn(A) -> Effect<(), E, R> + Send + Sync + 'static`): The consume supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn for_each(consume: impl Fn(A) -> Effect<(), E, R> + Send + Sync + 'static) -> Self {
        Self::fold(|| (), move |(), value| consume(value))
    }
}
