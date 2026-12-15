//! Bounded buffering for scoped streams.

use crate::internal::notification::notify_all;
use crate::internal::runtime::{self, Step};
use crate::{
    Cancellation, Chunk, Defect, Effect, Exit, Fiber, HasTaskSpawner, LibraryDefect, OutcomeStatus,
    Scope, Stream, StreamReader,
};
use crate::{effect, effect_all, effect_map};
use event_listener::{Event, EventListener};
use futures_util::FutureExt;
use futures_util::future::{Either, select};
use futures_util::lock::Mutex as AsyncMutex;
use std::collections::VecDeque;
use std::num::NonZeroUsize;
use std::panic::AssertUnwindSafe;
use std::pin::pin;
use std::sync::{Arc, Mutex};

/// Explicit element capacity and maximum number of values returned per pull.
///
/// An upstream chunk already produced remains owned by its producer until
/// admitted, so the capacity bounds the added queue, not upstream chunk size.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StreamBufferOptions {
    /// The maximum admitted capacity. Type: `NonZeroUsize`.
    pub capacity: NonZeroUsize,
    /// Maximum items requested in one stream pull. Type: `NonZeroUsize`.
    pub pull_batch: NonZeroUsize,
}

/// Typed buffered used by stream internal buffer.
///
/// # Type parameters
/// - `A`: Application value type.
struct Buffered<A> {
    /// Shared queue, notifications, and reader gate for the producer fibers.
    inner: Arc<Inner<A>>,
}

impl<A> Clone for Buffered<A> {
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        Self {
            inner: Arc::clone(&self.inner),
        }
    }
}

/// Typed inner used by stream internal buffer.
///
/// # Type parameters
/// - `A`: Application value type.
struct Inner<A> {
    /// Maximum number of queued values before a producer must wait.
    capacity: NonZeroUsize,
    /// Queue and terminal-observation state protected together by the mutex.
    state: Mutex<State<A>>,
    /// Notifies blocked readers or writers after queue or producer changes.
    changed: Event,
    /// Serializes polling and terminal observation by concurrent readers.
    pull_gate: AsyncMutex<()>,
}

/// Typed state used by stream internal buffer.
///
/// # Type parameters
/// - `A`: Application value type.
struct State<A> {
    /// Pending values in their order of arrival.
    values: VecDeque<A>,
    /// Records that a reader has already consumed the terminal state.
    terminal_observed: bool,
}

impl<A: Send + 'static> Buffered<A> {
    ///
    /// # Parameters
    /// - `capacity` (`NonZeroUsize`): The caller-supplied capacity bound.
    ///
    /// # Returns
    /// Type: `Self`.
    fn new(capacity: NonZeroUsize) -> Self {
        Self {
            inner: Arc::new(Inner {
                capacity,
                state: Mutex::new(State {
                    values: VecDeque::new(),
                    terminal_observed: false,
                }),
                changed: Event::new(),
                pull_gate: AsyncMutex::new(()),
            }),
        }
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `value` (`A`): Value read, transformed, encoded, or stored by this operation.
    /// - `cancellation` (`&Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `Result<bool, LibraryDefect>`.
    async fn offer(&self, value: A, cancellation: &Cancellation) -> Result<bool, Defect> {
        let mut value = Some(value);
        loop {
            let changed = self.inner.changed.listen();
            if cancellation.is_requested() {
                return Ok(false);
            }
            {
                let mut state = self
                    .inner
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if state.values.len() < self.inner.capacity.get() {
                    let was_empty = state.values.is_empty();
                    let admitted = value
                        .take()
                        .ok_or_else(|| Defect::from(LibraryDefect::StreamBufferValueMissing))?;
                    state.values.push_back(admitted);
                    drop(state);
                    if was_empty {
                        notify_all(&self.inner.changed);
                    }
                    return Ok(true);
                }
            }
            let cancelled = pin!(cancellation.try_cancelled().map_err(Defect::from)?);
            let _ = select(changed, cancelled).await;
        }
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `batch` (`NonZeroUsize`): Ordered group of values processed together.
    ///
    /// # Returns
    /// Returns the next chunk, or a reservation failure before removing queued values.
    fn take(&self, batch: NonZeroUsize) -> Result<Option<Chunk<A>>, crate::memory::MemoryError> {
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.terminal_observed {
            return Ok(Some(Chunk::End));
        }
        if state.values.is_empty() {
            return Ok(None);
        }
        let was_full = state.values.len() == self.inner.capacity.get();
        if batch.get().min(state.values.len()) == 1 {
            let value = state.values.pop_front();
            drop(state);
            if was_full {
                notify_all(&self.inner.changed);
            }
            return Ok(value.map(Chunk::One));
        }
        let mut values = Vec::new();
        values
            .try_reserve_exact(batch.get().min(state.values.len()))
            .map_err(|_| crate::memory::MemoryError::CollectionReservationFailed)?;
        for _ in 0..batch.get() {
            let Some(value) = state.values.pop_front() else {
                break;
            };
            values.push(value);
        }
        drop(state);
        if was_full {
            notify_all(&self.inner.changed);
        }
        Ok(Some(Chunk::Values(values)))
    }

    ///
    /// # Returns
    /// Type: `()`.
    fn mark_terminal(&self) {
        self.inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .terminal_observed = true;
    }

    ///
    /// # Type parameters
    /// - `E`: Bounds: `Send + 'static`.
    /// - `R`: Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `reader` (`StreamReader<A, E, R>`): Scoped handle used to pull further items.
    ///
    /// # Returns
    /// Type: `Effect<(), E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn producer<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        reader: StreamReader<A, E, R>,
    ) -> Effect<(), E, R> {
        let buffer = self.clone();
        Effect::new(move |env, context, finish| {
            let buffer = buffer.clone();
            let reader = reader.clone();
            Step::suspended(Box::pin(async move {
                let work = async {
                    loop {
                        let pulled =
                            runtime::evaluate_context(reader.pull(), Arc::clone(&env), &context)
                                .await;
                        match pulled.into_failure::<()>() {
                            Ok(Chunk::End) => return Exit::Success(()),
                            Ok(values @ (Chunk::One(_) | Chunk::Values(_))) => {
                                for value in values {
                                    match buffer.offer(value, &context.cancellation).await {
                                        Ok(true) => {}
                                        Ok(false) => return Exit::Interrupted,
                                        Err(defect) => return Exit::Die(defect),
                                    }
                                }
                            }
                            Err(failure) => return failure,
                        }
                    }
                };
                let outcome = AssertUnwindSafe(work)
                    .catch_unwind()
                    .await
                    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                runtime::finish(finish, outcome)
            }))
        })
    }

    ///
    /// # Type parameters
    /// - `E`: Bounds: `Send + 'static`.
    /// - `R`: Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `producers` (`Vec<Fiber<(), E>>`): The producers supplied to this operation.
    /// - `batch` (`NonZeroUsize`): Ordered group of values processed together.
    ///
    /// # Returns
    /// Type: `StreamReader<A, E, R>`.
    /// Returns `StreamReader<A, E, R>`.
    fn reader<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        producers: Vec<Fiber<(), E>>,
        batch: NonZeroUsize,
    ) -> StreamReader<A, E, R> {
        let buffer = self.clone();
        let active = Arc::new(Mutex::new(
            producers.into_iter().map(Some).collect::<Vec<_>>(),
        ));
        StreamReader::new(Effect::new(move |env, context, finish| {
            let buffer = buffer.clone();
            let active = Arc::clone(&active);
            Step::suspended(Box::pin(async move {
                let work = async {
                    let _pull =
                        match acquire_pull_gate(&buffer.inner.pull_gate, &context.cancellation)
                            .await
                        {
                            Ok(guard) => guard,
                            Err(exit) => return exit,
                        };
                    loop {
                        let changed = buffer.inner.changed.listen();
                        if context.cancelled() {
                            return Exit::Interrupted;
                        }
                        let (left, right) = match retain_active_producers(&active) {
                            Ok(retained) => retained,
                            Err(error) => return runtime::frame_capacity_failure(None, error),
                        };
                        let ready =
                            settled_producer_with_peer_cancellation(left.as_ref(), right.as_ref());
                        match buffer.take(batch) {
                            Ok(Some(chunk)) => return Exit::Success(chunk),
                            Ok(None) => {}
                            Err(error) => return runtime::frame_capacity_failure(None, error),
                        }
                        if let Some((index, _)) = ready {
                            let (producer, peer) = if index == 0 {
                                (left, right)
                            } else {
                                (right, left)
                            };
                            let Some(producer) = producer else {
                                return Exit::Die(Defect::from(
                                    LibraryDefect::StreamProducerSlotMissing,
                                ));
                            };
                            let observe = producer.await_exit::<R>();
                            let protected = match context.try_protected_context() {
                                Ok(context) => context,
                                Err(error) => {
                                    return runtime::frame_capacity_failure(
                                        observe.capacity_mapper(),
                                        error,
                                    );
                                }
                            };
                            let observed =
                                runtime::evaluate_context(observe, Arc::clone(&env), &protected)
                                    .await;
                            let retired = match retire_producer(&active, index) {
                                Ok(retired) => retired,
                                Err(defect) => return Exit::Die(defect),
                            };
                            drop(retired);
                            let failure = match observed.into_failure::<Chunk<A>>() {
                                Ok(producer_outcome) => {
                                    match producer_outcome.into_failure::<Chunk<A>>() {
                                        Ok(()) => continue,
                                        Err(failure) => failure,
                                    }
                                }
                                Err(failure) => failure,
                            };
                            // The pull gate excludes another state update.
                            // Reuse the already retained peer; the canonical
                            // handle remains in active until normal retirement.
                            if let Some(producer) = peer {
                                producer.cancel();
                            }
                            buffer.mark_terminal();
                            return failure;
                        }
                        if left.is_none() && right.is_none() {
                            buffer.mark_terminal();
                            return Exit::Success(Chunk::End);
                        }
                        match wait_for_change(changed, &context.cancellation, left, right).await {
                            Wake::Data | Wake::Finished => {}
                            Wake::Cancelled => return Exit::Interrupted,
                            Wake::Failed(error) => return Exit::Fail(error),
                            Wake::Defected(defect) => return Exit::Die(defect),
                        }
                    }
                };
                let outcome = AssertUnwindSafe(work)
                    .catch_unwind()
                    .await
                    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                runtime::finish(finish, outcome)
            }))
        }))
    }
}

/// Optional retained handles for both producer slots.
type ProducerPair<E> = (Option<Fiber<(), E>>, Option<Fiber<(), E>>);

/// Lock the active producer table and clone both live slots.
fn retain_active_producers<E: Send + 'static>(
    active: &Mutex<Vec<Option<Fiber<(), E>>>>,
) -> Result<ProducerPair<E>, crate::memory::MemoryError> {
    let guard = active
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    retain_producers(&guard)
}

/// Retains independent checked aliases of the live producer handles.
fn retain_producers<E: Send + 'static>(
    active: &[Option<Fiber<(), E>>],
) -> Result<ProducerPair<E>, crate::memory::MemoryError> {
    Ok((
        active
            .first()
            .and_then(Option::as_ref)
            .map(Fiber::try_clone)
            .transpose()?,
        active
            .get(1)
            .and_then(Option::as_ref)
            .map(Fiber::try_clone)
            .transpose()?,
    ))
}

/// Takes the producer in the selected slot, releasing the lock before the handle can retire.
fn retire_producer<E: Send + 'static>(
    active: &Mutex<Vec<Option<Fiber<(), E>>>>,
    index: usize,
) -> Result<Option<Fiber<(), E>>, Defect> {
    let mut active = active
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let Some(slot) = active.get_mut(index) else {
        return Err(Defect::from(LibraryDefect::StreamProducerSlotMissing));
    };
    let retired = slot.take();
    drop(active);
    Ok(retired)
}

/// Finds a settled producer and interrupts its peer when its status indicates failure.
fn settled_producer_with_peer_cancellation<E: Send + 'static>(
    left: Option<&Fiber<(), E>>,
    right: Option<&Fiber<(), E>>,
) -> Option<(usize, OutcomeStatus)> {
    let ready = left
        .and_then(|fiber| fiber.settled_status().map(|status| (0, status)))
        .or_else(|| right.and_then(|fiber| fiber.settled_status().map(|status| (1, status))));
    if let Some((index, status)) = ready
        && status != OutcomeStatus::Succeeded
    {
        let peer = if index == 0 { right } else { left };
        if let Some(peer) = peer {
            peer.cancel();
        }
    }
    ready
}

/// Acquire the shared pull gate while racing cancellation without fallback.
async fn acquire_pull_gate<'a, A, E>(
    gate: &'a AsyncMutex<()>,
    cancellation: &Cancellation,
) -> Result<futures_util::lock::MutexGuard<'a, ()>, Exit<Chunk<A>, E>> {
    let lock = pin!(gate.lock());
    let cancelled = match cancellation.try_cancelled() {
        Ok(cancelled) => cancelled,
        Err(error) => return Err(Exit::Die(Defect::from(error))),
    };
    match select(lock, pin!(cancelled)).await {
        Either::Left((guard, _)) => Ok(guard),
        Either::Right(_) => Err(Exit::Interrupted),
    }
}

/// Variants of wake used by stream internal buffer.
enum Wake<E> {
    /// A buffer notification arrived, or no producer handles remain.
    Data,
    /// At least one retained producer settled and its status can be inspected.
    Finished,
    /// The reader's cancellation won the wait.
    Cancelled,
    /// A producer settlement wait returned a domain error.
    Failed(/** The typed error returned by the settlement wait. */ E),
    /// Waiting encountered a prepared cancellation or runtime storage defect.
    Defected(/** The exact runtime defect preventing observation. */ Defect),
}

///
/// # Type parameters
/// - `E`: Bounds: `Send + 'static`.
///
/// # Parameters
/// - `changed` (`EventListener`): The changed supplied to this operation.
/// - `cancellation` (`&Cancellation`): The cancellation token for this operation.
/// - `left` (`Option<Fiber<(), E>>`): The left supplied to this operation.
/// - `right` (`Option<Fiber<(), E>>`): Right-hand operation composed with this one.
///
/// # Returns
/// Type: `Wake`.
/// Returns `Wake`.
async fn wait_for_change<E: Send + 'static>(
    changed: EventListener,
    cancellation: &Cancellation,
    left: Option<Fiber<(), E>>,
    right: Option<Fiber<(), E>>,
) -> Wake<E> {
    match (left, right) {
        (Some(left), Some(right)) => {
            let left_wait = pin!(left.settled());
            let right_wait = pin!(right.settled());
            let finished = pin!(select(left_wait, right_wait));
            let wake = pin!(select(changed, finished));
            let cancelled = match cancellation.try_cancelled() {
                Ok(cancelled) => cancelled,
                Err(error) => return Wake::Defected(Defect::from(error)),
            };
            match select(wake, pin!(cancelled)).await {
                Either::Left((Either::Left(_), _)) => Wake::Data,
                Either::Left((
                    Either::Right((Either::Left((status, _)) | Either::Right((status, _)), _)),
                    _,
                )) => status.map_or_else(Wake::Failed, |_| Wake::Finished),
                Either::Right(_) => Wake::Cancelled,
            }
        }
        (Some(fiber), None) | (None, Some(fiber)) => {
            let settled = pin!(fiber.settled());
            let wake = pin!(select(changed, settled));
            let cancelled = match cancellation.try_cancelled() {
                Ok(cancelled) => cancelled,
                Err(error) => return Wake::Defected(Defect::from(error)),
            };
            match select(wake, pin!(cancelled)).await {
                Either::Left((Either::Left(_), _)) => Wake::Data,
                Either::Left((Either::Right((status, _)), _)) => {
                    status.map_or_else(Wake::Failed, |_| Wake::Finished)
                }
                Either::Right(_) => Wake::Cancelled,
            }
        }
        (None, None) => Wake::Data,
    }
}

/// Reports ownership refusal using the scope's capacity policy when available.
fn scope_refusal<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    scope: &Scope<E>,
    error: crate::memory::MemoryError,
) -> Effect<A, E, R> {
    match scope.authority() {
        Some((_, mapper)) => Effect::capacity_refused(error, mapper),
        None => Effect::ready(move |_, _| runtime::frame_capacity_failure(None, error)),
    }
}

/// # Type parameters
/// - `A`: Application value type. Additional bound: `Send + 'static`.
/// - `E`: Domain-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type. Additional bound: `HasTaskSpawner + Send + Sync + 'static`.
///
/// # Parameters
/// - `upstream` (`Stream<A, E, R>`): The upstream supplied to this operation.
/// - `options` (`StreamBufferOptions`): Caller-selected bounds and behavior for this operation.
///
/// # Returns
/// Type: `Stream<A, E, R>`.
/// Returns a scoped stream with the declared item, error, and environment types.
pub fn buffered<A, E, R>(upstream: Stream<A, E, R>, options: StreamBufferOptions) -> Stream<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + Send + Sync + 'static,
{
    Stream::new(move |scope: Scope<E>| {
        let fork_scope = match scope.try_clone() {
            Ok(scope) => scope,
            Err(error) => return scope_refusal(&scope, error),
        };
        let buffer = Buffered::new(options.capacity);
        let opened = upstream.open(scope);
        effect! { bind; program: opened, body: move |reader| {
            let producer = buffer.producer(reader);
            let buffer = buffer.clone();
            effect_map! {
                program: crate::effect_scope! { fork; scope: fork_scope, program: producer, },
                map: move |fiber| buffer.reader(vec![fiber], options.pull_batch),
            }
        }, }
    })
}

/// # Type parameters
/// - `A`: Application value type. Additional bound: `Send + 'static`.
/// - `E`: Domain-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type. Additional bound: `HasTaskSpawner + Send + Sync + 'static`.
///
/// # Parameters
/// - `left` (`Stream<A, E, R>`): The left supplied to this operation.
/// - `right` (`Stream<A, E, R>`): Right-hand operation composed with this one.
/// - `options` (`StreamBufferOptions`): Caller-selected bounds and behavior for this operation.
///
/// # Returns
/// Type: `Stream<A, E, R>`.
/// Returns a scoped stream with the declared item, error, and environment types.
pub fn merged<A, E, R>(
    left: Stream<A, E, R>,
    right: Stream<A, E, R>,
    options: StreamBufferOptions,
) -> Stream<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + Send + Sync + 'static,
{
    Stream::new(move |scope: Scope<E>| {
        let right_scope = match scope.try_clone() {
            Ok(scope) => scope,
            Err(error) => return scope_refusal(&scope, error),
        };
        let fork_scope = match scope.try_clone() {
            Ok(scope) => scope,
            Err(error) => return scope_refusal(&scope, error),
        };
        let buffer = Buffered::new(options.capacity);
        let right_open = right.open(right_scope);
        let left_open = left.open(scope);
        effect! { bind; program: left_open, body: move |left_reader| {
            let retained_scope = match fork_scope.try_clone() {
                Ok(scope) => scope,
                Err(error) => return scope_refusal(&fork_scope, error),
            };
            let buffer = buffer.clone();
            effect! { bind; program: right_open.clone(), body: move |right_reader| {
                let producers = effect_all! { items: vec![
                    crate::effect_scope! { fork; scope: retained_scope, program: buffer.producer(left_reader.clone()), },
                    crate::effect_scope! { fork; scope: retained_scope, program: buffer.producer(right_reader), },
                ], };
                let buffer = buffer.clone();
                effect_map! { program: producers, map: move |fibers| buffer.reader(fibers, options.pull_batch), }
            }, }
        }, }
    })
}
