//! Scoped pull streams and effectful stream composition.

use crate::effect;
use crate::{Defect, Effect, Exit, LibraryDefect, Release, Scope};
use futures_util::future::{Either, select};
use std::pin::pin;
use std::sync::{Arc, Mutex};

mod body;
mod consumer;
mod internal;
mod prepared;
mod regional;
pub use internal::StreamBufferOptions;
pub use prepared::{
    PreparedChunk, PreparedChunkIntoIter, PreparedChunkPool, PreparedChunkValues, PreparedStream,
    PreparedStreamPull,
};

/// A batch of stream items transferred together from a reader.
///
/// # Type parameters
/// - `A`: Application value type.
pub enum Chunk<A> {
    /// One inline owned item, including a caller-funded regional payload handle.
    One(A),
    /// A batch of application values is available. Contains `Vec<A>`.
    Values(Vec<A>),
    /// The stream has no further items.
    End,
}

/// Allocation-free iteration preserving inline and vector-owned chunk storage.
pub enum ChunkIntoIter<A> {
    /// Iterator over an inline single item.
    One(std::option::IntoIter<A>),
    /// Iterator owning a vector-backed batch.
    Values(std::vec::IntoIter<A>),
    /// Empty iterator produced by the terminal chunk.
    End,
}
impl<A> Iterator for ChunkIntoIter<A> {
    type Item = A;
    fn next(&mut self) -> Option<A> {
        match self {
            Self::One(value) => value.next(),
            Self::Values(values) => values.next(),
            Self::End => None,
        }
    }
    fn size_hint(&self) -> (usize, Option<usize>) {
        match self {
            Self::One(value) => value.size_hint(),
            Self::Values(values) => values.size_hint(),
            Self::End => (0, Some(0)),
        }
    }
}
impl<A> ExactSizeIterator for ChunkIntoIter<A> {}
impl<A> IntoIterator for Chunk<A> {
    type Item = A;
    type IntoIter = ChunkIntoIter<A>;
    fn into_iter(self) -> Self::IntoIter {
        match self {
            Self::One(value) => ChunkIntoIter::One(Some(value).into_iter()),
            Self::Values(values) => ChunkIntoIter::Values(values.into_iter()),
            Self::End => ChunkIntoIter::End,
        }
    }
}

/// The scoped handle that pulls the next batch from an open stream.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
/// - `R`: Environment type. Bound or type: `Send + Sync + 'static`.
pub struct StreamReader<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    pull: Effect<Chunk<A>, E, R>,
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Clone
    for StreamReader<A, E, R>
{
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        Self {
            pull: self.pull.clone(),
        }
    }
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> StreamReader<A, E, R> {
    #[must_use]
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `pull` (`Effect<Chunk<A>, E, R>`): The pull supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub const fn new(pull: Effect<Chunk<A>, E, R>) -> Self {
        Self { pull }
    }
    /// Request the next stream chunk within the reader’s scope.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `Effect<Chunk<A>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn pull(&self) -> Effect<Chunk<A>, E, R> {
        self.pull.clone()
    }
}
/// Shared stream opener. Its callback uses trait-object dispatch, while the
/// item, error, and environment types remain checked at compilation.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `R`: Environment type.
type OrdinaryOpen<A, E, R> =
    Arc<dyn Fn(Scope<E>) -> Effect<StreamReader<A, E, R>, E, R> + Send + Sync>;
enum Open<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(OrdinaryOpen<A, E, R>),
    Regional(regional::StoredOpen<A, E, R>),
    Refused(
        crate::memory::MemoryError,
        fn(crate::memory::MemoryError) -> E,
    ),
}
/// A scoped stream description whose opener runs when the stream is consumed.
/// The opener's vtable is process-local and is never serialized.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
/// - `R`: Environment type. Bound or type: `Send + Sync + 'static`.
pub struct Stream<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    open: Open<A, E, R>,
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Clone for Stream<A, E, R> {
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        match &self.open {
            Open::Ordinary(open) => Self {
                open: Open::Ordinary(Arc::clone(open)),
            },
            Open::Regional(open) => match open.try_clone() {
                Ok(open) => Self {
                    open: Open::Regional(open),
                },
                Err(error) => Self {
                    open: Open::Refused(error, open.on_capacity),
                },
            },
            Open::Refused(error, mapper) => Self {
                open: Open::Refused(*error, *mapper),
            },
        }
    }
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Stream<A, E, R> {
    /// Internal refusal carries only the existing explicit policy, never an
    /// allocating opener callback or replacement backing.
    pub(crate) fn capacity_refused(
        error: crate::memory::MemoryError,
        on_capacity: fn(crate::memory::MemoryError) -> E,
    ) -> Self {
        Self {
            open: Open::Refused(error, on_capacity),
        }
    }
    /// Retain the same opener without hiding regional ownership refusal.
    ///
    /// # Errors
    /// Returns a memory error if retaining the selected regional opener fails.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            open: match &self.open {
                Open::Ordinary(open) => Open::Ordinary(Arc::clone(open)),
                Open::Regional(open) => Open::Regional(open.try_clone()?),
                Open::Refused(error, mapper) => Open::Refused(*error, *mapper),
            },
        })
    }
    #[must_use]
    /// Construct a `Stream` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `open` (`impl Fn(Scope<E>) -> Effect<StreamReader<A, E, R>, E, R> + Send + Sync + 'static`): The open supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(
        open: impl Fn(Scope<E>) -> Effect<StreamReader<A, E, R>, E, R> + Send + Sync + 'static,
    ) -> Self {
        Self {
            open: Open::Ordinary(Arc::new(open)),
        }
    }
    /// Open the resource within its declared scope and ownership boundary.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `scope` (`Scope<E>`): Owner that joins child work and releases resources at close.
    ///
    /// # Returns
    /// Type: `Effect<StreamReader<A, E, R>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn open(&self, scope: Scope<E>) -> Effect<StreamReader<A, E, R>, E, R> {
        match &self.open {
            Open::Regional(open) => open.open(scope),
            Open::Refused(error, mapper) => Effect::capacity_refused(*error, *mapper),
            Open::Ordinary(open) => {
                let open = Arc::clone(open);
                let __dsl_factory = move || {
                    scope.try_clone().map_or_else(|_| { crate::effect_die! { defect: Defect::from(crate::LibraryDefect::RuntimeStorageRefused), } }, |scope| { open(scope) })
                };
                effect! {__dsl_factory()?}
            }
        }
    }
    /// Project this stream's environment at opening and each pull, using the
    /// existing Effect provision boundary. Registered releases retain the inner
    /// environment captured at acquisition; no stream task or nested run is added.
    pub fn provide_some<Outer: Send + Sync + 'static>(
        self,
        project: impl Fn(&Outer) -> R + Send + Sync + 'static,
    ) -> Stream<A, E, Outer> {
        let project = Arc::new(project);
        Stream::new(move |scope| {
            let for_pull = Arc::clone(&project);
            let for_open = Arc::clone(&project);
            let opened = crate::effect_map! {
                program: self.open(scope),
                map: move |reader| {
                    let project = Arc::clone(&for_pull);
                    StreamReader::new(crate::effect_provide_some! {
                        program: reader.pull(), project: move |outer| project(outer),
                    })
                },
            };
            crate::effect_provide_some! { program: opened, project: move |outer| for_open(outer), }
        })
    }

    /// Map opening, pull and owned cleanup errors without changing demand or
    /// payload ownership. The outer scope registers the original scope's protected
    /// close before opening; close drains and maps retained failures exactly once.
    /// Defects/interruption remain their original channels and values need no Clone.
    pub fn map_error<F: Send + 'static>(
        self,
        storage: &crate::EffectConstruction<R, E>,
        target: &crate::EffectConstruction<R, F>,
        execution: &crate::PreparedScopedExecution<E>,
        map: impl Fn(E) -> F + Send + Sync + 'static,
    ) -> Stream<A, F, R> {
        let admitted = (|| {
            Ok::<_, crate::memory::MemoryError>((
                storage.try_clone()?,
                target.try_clone()?,
                execution.try_clone()?,
                target.capture(map)?,
            ))
        })();
        let (selected, target_selected, execution, map) = match admitted {
            Ok(admitted) => admitted,
            Err(error) => return Stream::capacity_refused(error, target.on_capacity),
        };
        regional::from_open(target, move |outer| {
            let cleanup = match outer
                .prepared_handle()
                .and_then(|scope| scope.cleanup_config().ok())
                .map(crate::PreparedCleanupConfig::try_clone)
            {
                Some(Ok(cleanup)) => cleanup,
                Some(Err(error)) => return Effect::construction_refused(&target_selected, error),
                None => {
                    return Effect::construction_refused(
                        &target_selected,
                        crate::memory::MemoryError::MissingRuntimeStorage,
                    );
                }
            };
            let child_map = match map.try_clone() {
                Ok(map) => map,
                Err(error) => return Effect::construction_refused(&target_selected, error),
            };
            let child = Scope::<E>::make_child(
                &selected,
                &target_selected,
                &execution,
                outer,
                move |error| (child_map.value())(error),
            );
            let source = self.clone();
            let storage = target_selected.try_clone();
            let map = map.try_clone();
            let (storage, map) = match (storage, map) {
                (Ok(storage), Ok(map)) => (storage, map),
                (Err(error), _) | (_, Err(error)) => {
                    return Effect::construction_refused(&target_selected, error);
                }
            };
            crate::effect! { bind; storage:&target_selected,program:child,body:move|inner| {
                let open_map=match map.try_clone(){Ok(map)=>map,Err(error)=>return Effect::construction_refused(&storage,error)};
                let pull_map=match map.try_clone(){Ok(map)=>map,Err(error)=>return Effect::construction_refused(&storage,error)};
                let opened=crate::scope::child::map_program(source.open(inner),&storage,&cleanup,move|error|(open_map.value())(error));
                let pull_storage=match storage.try_clone(){Ok(storage)=>storage,Err(error)=>return Effect::construction_refused(&storage,error)};
                let pull_cleanup=match cleanup.try_clone(){Ok(cleanup)=>cleanup,Err(error)=>return Effect::construction_refused(&storage,error)};
                crate::effect_map!{storage:&storage,program:opened,map:move|reader| {
                    let map=pull_map.try_clone();
                    StreamReader::new(match map {
                        Ok(map)=>crate::scope::child::map_program(reader.pull(),&pull_storage,&pull_cleanup,move|error|(map.value())(error)),
                        Err(error)=>Effect::construction_refused(&pull_storage,error),
                    })
                },}
            },}
        })
    }

    #[must_use]
    /// Build a stream from a callback that produces scoped chunks.
    ///
    /// # Type parameters
    /// - `T`: Value or item type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `acquire` (`Effect<T, E, R>`): Description that obtains the resource before its body runs.
    /// - `pull` (`impl Fn(crate::ResourceValue<T>) -> Effect<Chunk<A>, E, R> + Send + Sync + 'static`): The pull supplied to this operation.
    /// - `release` (`impl Fn(T) -> Release<E, R> + Send + Sync + 'static`): The release supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_pull<T: Send + Sync + 'static>(
        acquire: Effect<T, E, R>,
        pull: impl Fn(crate::ResourceValue<T>) -> Effect<Chunk<A>, E, R> + Send + Sync + 'static,
        release: impl Fn(T) -> Release<E, R> + Send + Sync + 'static,
    ) -> Self {
        let pull = Arc::new(pull);
        let release = Arc::new(release);
        Self::new(move |scope| {
            let release = Arc::clone(&release);
            let pull = Arc::clone(&pull);
            scope
                .acquire(acquire.clone(), move |value| release(value))
                .map(move |resource| StreamReader::new(pull(resource)))
        })
    }
    /// Use explicit construction authority and a concrete cleanup future. Its
    /// pending/completion/entry/settlement storage is admitted before acquisition.
    /// Pull/opener descriptions retain regional owners; the supplied scope owns
    /// acquisition and protected release through the existing scope engine.
    pub fn from_pull_future_with_storage<T, F, P>(
        storage: &crate::EffectConstruction<R, E>,
        cleanup: &crate::PreparedCleanupConfig<E>,
        acquire: Effect<T, E, R>,
        pull: impl Fn(crate::ResourceValue<T>) -> Effect<Chunk<A>, E, R> + Send + Sync + 'static,
        release: F,
    ) -> Self
    where
        T: Send + Sync + 'static,
        F: for<'a> Fn(T, crate::PrimaryOutcomeRef<'a, E>, Arc<R>, crate::NativeContext) -> P
            + Send
            + Sync
            + 'static,
        P: std::future::Future<Output = Exit<(), E>> + Send + 'static,
    {
        regional::from_pull_future(storage, cleanup, acquire, pull, release)
    }

    #[must_use]
    /// Build a stream that yields values from a fresh iterable per execution.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `I`: Input type. Bounds: `Iterator<Item = A> + Send + 'static`.
    ///
    /// # Parameters
    /// - `factory` (`impl Fn() -> I + Send + Sync + 'static`): Factory invoked to create fresh data for an execution.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_iterable<I: Iterator<Item = A> + Send + 'static>(
        factory: impl Fn() -> I + Send + Sync + 'static,
    ) -> Self {
        Self::from_pull(
            Effect::sync(move || Mutex::new(factory())),
            |resource| {
                Effect::ready(move |_, _| {
                    match resource.with(|iterator| {
                        iterator
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .next()
                    }) {
                        Ok(Some(value)) => Exit::Success(Chunk::One(value)),
                        Ok(None) => Exit::Success(Chunk::End),
                        Err(defect) => Exit::Die(defect),
                    }
                })
            },
            |iterator| Release::sync(move || drop(iterator)),
        )
    }
    #[must_use]
    /// Run an Effect for each stream item while preserving stream scope and errors.
    ///
    /// # Type parameters
    /// - `B`: Transformed value type. Bounds: `Send + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `transform` (`impl Fn(A) -> Effect<B, E, R> + Send + Sync + 'static`): Callback applied to the selected value or error.
    ///
    /// # Returns
    /// Type: `Stream<B, E, R>`.
    /// Returns a scoped stream with the declared item, error, and environment types.
    pub fn map_effect<B: Send + 'static>(
        self,
        transform: impl Fn(A) -> Effect<B, E, R> + Send + Sync + 'static,
    ) -> Stream<B, E, R> {
        let transform = Arc::new(transform);
        Stream::new(move |scope| {
            let transform = Arc::clone(&transform);
            crate::effect_map! {
                program: self.open(scope),
                map: move |reader| {
                    let transform = Arc::clone(&transform);
                    StreamReader::new(effect! {
                        bind;
                        program: reader.pull(),
                        body: move |chunk| match chunk {
                            Chunk::End => crate::effect_sync! { body: || Chunk::End, },
                            Chunk::One(value) => crate::effect_map! { program: transform(value), map: Chunk::One, },
                            Chunk::Values(values) => crate::effect_map! {
                                program: crate::effect_all! {
                                    items: values.into_iter().map(|value| transform(value)).collect(),
                                },
                                map: Chunk::Values,
                            },
                        },
                    })
                },
            }
        })
    }
    /// Collect under the caller's physical output, recipe and scoped-execution
    /// authority. `limit` is an additional logical bound; `None` leaves the
    /// physical destination as the only bound. The batch or owned iterator
    /// retains the output slot until dropped, including after this stream.
    /// Moved-out items independently retain any backing they own.
    pub fn run_collect(
        &self,
        storage: &crate::EffectConstruction<R, E>,
        execution: &crate::PreparedScopedExecution<E>,
        output: &PreparedChunkPool<A>,
        limit: Option<usize>,
    ) -> Effect<PreparedChunkValues<A>, E, R> {
        consumer::collect(self, storage, execution, output, limit)
    }
    /// Consume items in order and await actual scope cleanup before publishing
    /// the outcome. The concrete callback is retained in caller recipe storage.
    pub fn run_for_each(
        &self,
        storage: &crate::EffectConstruction<R, E>,
        execution: &crate::PreparedScopedExecution<E>,
        consume: impl Fn(A) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Effect<(), E, R> {
        consumer::for_each(self, storage, execution, consume)
    }
}

impl<A: Send + 'static, E: Send + 'static, R: crate::HasTaskSpawner + Send + Sync + 'static>
    Stream<A, E, R>
{
    /// Prefetch through a child owned by the opening scope. `capacity` bounds
    /// queued values, while `pull_batch` controls each downstream chunk.
    /// Values drain before the source's terminal outcome; scope cancellation
    /// interrupts the child and discards unread buffered values.
    #[must_use]
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `crate::HasTaskSpawner + Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `options` (`StreamBufferOptions`): Caller-selected bounds and behavior for this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn buffer(self, options: StreamBufferOptions) -> Self {
        internal::buffered(self, options)
    }

    /// Merge two scoped sources. Arrival order across sources is deliberately
    /// unspecified; each source retains its own order. Queued values drain
    /// before a terminal failure, which cancels the other producer. Both
    /// sources must end successfully before the merged reader ends.
    #[must_use]
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `crate::HasTaskSpawner + Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `other` (`Self`): Second value used for comparison or composition.
    /// - `options` (`StreamBufferOptions`): Caller-selected bounds and behavior for this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn merge(self, other: Self, options: StreamBufferOptions) -> Self {
        internal::merged(self, other, options)
    }
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Stream<A, E, R> {
    #[must_use]
    /// A cancellation request interrupts a blocked lock or next-item wait and
    /// releases the scoped source. Whether a partially polled item can be
    /// replayed depends on the supplied async stream's own contract.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `X`: Bounds: `Send + 'static`.
    /// - `S`: Service or storage type. Bounds: `futures_util::stream::Stream<Item = Result<A, X>> + Unpin + Send + 'static`.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `factory` (`impl Fn() -> S + Send + Sync + 'static`): Factory invoked to create fresh data for an execution.
    /// - `on_error` (`impl Fn(X) -> E + Send + Sync + 'static`): Callback that maps a source error into the declared error type.
    /// - `dispose` (`impl Fn(S) -> Release<E, R> + Send + Sync + 'static`): The dispose supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_async_iterable<
        X: Send + 'static,
        S: futures_util::stream::Stream<Item = Result<A, X>> + Unpin + Send + 'static,
    >(
        factory: impl Fn() -> S + Send + Sync + 'static,
        on_error: impl Fn(X) -> E + Send + Sync + 'static,
        dispose: impl Fn(S) -> Release<E, R> + Send + Sync + 'static,
    ) -> Self {
        let factory = Arc::new(factory);
        Self::from_async_iterable_effect(
            move || {
                let factory = Arc::clone(&factory);
                Effect::sync(move || factory())
            },
            on_error,
            dispose,
        )
    }

    /// Acquire a fresh owned asynchronous iterator effect for each scoped stream opening.
    ///
    /// `factory` runs lazily in `R` and may fail or suspend. Pulls map iterator errors
    /// through `on_error` and remain cancellation-aware. Once acquired, `dispose`
    /// receives ownership exactly once through scope release, including interrupted
    /// consumption; cleanup failures retain the existing release outcome semantics.
    /// No runtime is selected and the iterator need not be Clone.
    pub fn from_async_iterable_effect<
        X: Send + 'static,
        S: futures_util::stream::Stream<Item = Result<A, X>> + Unpin + Send + 'static,
    >(
        factory: impl Fn() -> Effect<S, E, R> + Send + Sync + 'static,
        on_error: impl Fn(X) -> E + Send + Sync + 'static,
        dispose: impl Fn(S) -> Release<E, R> + Send + Sync + 'static,
    ) -> Self {
        let on_error = Arc::new(on_error);
        let dispose = Arc::new(dispose);
        Self::from_pull(
            Effect::defer(factory).map(|stream| Arc::new(futures_util::lock::Mutex::new(stream))),
            move |resource| {
                let on_error = Arc::clone(&on_error);
                Effect::new(move |env, context, finish| {
                    let stream = match resource.with(Arc::clone) {
                        Ok(stream) => stream,
                        Err(defect) => {
                            return crate::internal::runtime::finish(finish, Exit::Die(defect));
                        }
                    };
                    let on_error = Arc::clone(&on_error);
                    crate::internal::runtime::Step::suspended(Box::pin(async move {
                        let work = async {
                            use futures_util::StreamExt;

                            let next = {
                                let cancelled = match context.cancellation.try_cancelled() {
                                    Ok(cancelled) => cancelled,
                                    Err(error) => return Exit::Die(Defect::from(error)),
                                };
                                let mut stream = {
                                    let lock = pin!(stream.lock());
                                    match select(lock, pin!(cancelled)).await {
                                        Either::Left((stream, _)) => stream,
                                        Either::Right(_) => return Exit::Interrupted,
                                    }
                                };
                                let next = {
                                    let next = pin!(stream.next());
                                    let cancelled = match context.cancellation.try_cancelled() {
                                        Ok(cancelled) => cancelled,
                                        Err(error) => return Exit::Die(Defect::from(error)),
                                    };
                                    match select(next, pin!(cancelled)).await {
                                        Either::Left((next, _)) => next,
                                        Either::Right(_) => return Exit::Interrupted,
                                    }
                                };
                                drop(stream);
                                next
                            };
                            match next {
                                Some(Ok(value)) => Exit::Success(Chunk::One(value)),
                                Some(Err(error)) => Exit::Fail(on_error(error)),
                                None => Exit::Success(Chunk::End),
                            }
                        };
                        let result = futures_util::FutureExt::catch_unwind(
                            std::panic::AssertUnwindSafe(work),
                        )
                        .await
                        .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                        drop(env);
                        crate::internal::runtime::finish(
                            finish,
                            crate::internal::runtime::publish(result, &context),
                        )
                    }))
                })
            },
            move |stream| {
                Arc::try_unwrap(stream).map_or_else(
                    |_| {
                        Release::from_effect(Effect::die(Defect::from(
                            LibraryDefect::StreamReaderStillOwned,
                        )))
                    },
                    |stream| dispose(stream.into_inner()),
                )
            },
        )
    }
}

/// Native body suspension and sequential stream composition.
mod composition;
#[doc(hidden)]
pub use body::{StreamBodyMemory, StreamContext};
