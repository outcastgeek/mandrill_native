//! Independent append children, using the existing scope close driver. Both
//! potential closers are physically admitted before the child's first open.
use super::{
    AssertUnwindSafe, Chunk, Exit, MemoryError, MetadataLock, Poll, PreparedCleanupConfig,
    PreparedPanicPool, SharedFrameValue, Stream, StreamContext, runtime,
};
use crate::internal::outcome;
use crate::internal::runtime::PreparedNestedReservation;
use crate::memory::{PreparedScopedUnitFutureReservation, PreparedUnitFuture};
use crate::{NativeContext, PreparedScope, PreparedScopeOwner};
use futures_util::task::AtomicWaker;
use std::sync::atomic::{AtomicBool, Ordering};

/// Publishes a single child close result and coordinates its retirement.
pub(super) struct Recorded<E: Send + 'static> {
    /// Result left by the canonical close future for its consumer.
    outcome: MetadataLock<Option<Exit<(), E>>>,
    /// Indicates that the inline ticket owns the canonical close future.
    inline_claimed: AtomicBool,
    /// Indicates that the canonical future and its retained locals have retired.
    future_ended: AtomicBool,
    /// Indicates that the canonical result consumer has finished or been abandoned.
    consumer_ended: AtomicBool,
    /// Wakes the current retirement trigger or acknowledgement ticket.
    acknowledgement: AtomicWaker,
}
impl<E: Send + 'static> Recorded<E> {
    // Until the serial trigger returns Ready, its acknowledgement ticket
    // cannot own this marker registration. Trigger clears it before Ready.
    /// Registers the serial trigger to observe inline closure ending.
    pub(super) fn register_trigger_waiter(&self, waker: &std::task::Waker) {
        self.acknowledgement.register(waker);
    }
    /// Removes the trigger registration before acknowledgement uses the slot.
    pub(super) fn take_trigger_waiter(&self) -> Option<std::task::Waker> {
        self.acknowledgement.take()
    }
    /// Checks whether the inline owner may still be waiting for the producer to retire.
    pub(super) fn inline_pending(&self) -> bool {
        self.inline_claimed.load(Ordering::Acquire)
            && !self.future_ended.load(Ordering::Acquire)
            && !self.consumer_ended.load(Ordering::Acquire)
    }
}
/// Publishes retirement after the prepared child close future has dropped its locals.
struct Ended<E: Send + 'static>(
    /** Shared child close record updated on future retirement. */ SharedFrameValue<Recorded<E>>,
);
impl<E: Send + 'static> Drop for Ended<E> {
    /// Marks canonical future retirement and wakes any acknowledgement waiter.
    fn drop(&mut self) {
        self.0.value().future_ended.store(true, Ordering::Release);
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| self.0.value().acknowledgement.wake());
        failures.finish();
    }
}
/// Marks the canonical result consumer ended even if it is dropped before taking the result.
struct ConsumerEnded<E: Send + 'static>(
    /** Shared child close record updated on consumer retirement. */ SharedFrameValue<Recorded<E>>,
);
impl<E: Send + 'static> Drop for ConsumerEnded<E> {
    /// Marks consumer retirement and wakes any acknowledgement waiter.
    fn drop(&mut self) {
        self.0.value().consumer_ended.store(true, Ordering::Release);
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| self.0.value().acknowledgement.wake());
        failures.finish();
    }
}
/// One of two preadmitted participants that can close the appended stream's child scope.
struct Ticket<E: Send + 'static> {
    /// Shared slot from which exactly one ticket takes the canonical close future.
    canonical: SharedFrameValue<MetadataLock<Option<PreparedUnitFuture>>>,
    /// Result and retirement state shared with the competing ticket.
    recorded: SharedFrameValue<Recorded<E>>,
    /// Prepared acknowledgement used by a ticket that cannot take the canonical future.
    acknowledgement: crate::PreparedScopeClose<(), E, ()>,
    /// Reserved nested completion storage for evaluating acknowledgement.
    terminal: PreparedNestedReservation<(), E>,
    /// Protected execution context in which cleanup may settle before interruption is published.
    protected: runtime::Context,
    /// Child scope handle used to recover its unclaimed terminal outcome.
    prepared: PreparedScope<E>,
    /// Reserved capacity for retaining cleanup failures in the combined result.
    cleanup: crate::CleanupFailures<E>,
    /// Diagnostic reservation for an unwind when publishing to the caller.
    publication_panic: crate::PreparedPanicReservation,
    /// Distinguishes the inline ticket from the parent-registered release ticket.
    inline: bool,
}
impl<E: Send + 'static> Ticket<E> {
    /// Runs canonical closure if available, otherwise awaits both retirement markers and gathers any unclaimed outcomes.
    async fn run(self, caller: NativeContext) -> Exit<(), E> {
        let canonical = self.canonical.value().lock().take();
        let outcome = if let Some(mut canonical) = canonical {
            if self.inline {
                self.recorded
                    .value()
                    .inline_claimed
                    .store(true, Ordering::Release);
            }
            let consumer = ConsumerEnded(self.recorded);
            (&mut canonical).await;
            // Its established prepared footer drops pending close locals
            // and destruction descendants before publishing future_ended.
            drop(canonical);
            let outcome = consumer.0.value().outcome.lock().take();
            drop(consumer);
            outcome.unwrap_or_else(|| {
                Exit::Die(crate::LibraryDefect::MissingInterpreterOutcome.into())
            })
        } else {
            let outcome =
                runtime::evaluate_raw_reserved(&self.protected, self.terminal, |finish| {
                    self.acknowledgement
                        .dispatch(
                            Exit::Success(()),
                            runtime::prepared_graph::Continuation(finish),
                        )
                        .0
                })
                .await;
            std::future::poll_fn(|context| {
                let ended = || {
                    self.recorded.value().future_ended.load(Ordering::Acquire)
                        && self.recorded.value().consumer_ended.load(Ordering::Acquire)
                };
                if ended() {
                    return Poll::Ready(());
                }
                self.recorded
                    .value()
                    .acknowledgement
                    .register(context.waker());
                if ended() {
                    Poll::Ready(())
                } else {
                    Poll::Pending
                }
            })
            .await;
            let unclaimed = self.recorded.value().outcome.lock().take();
            let abandoned = match self.prepared.take_unclaimed_closed_outcome() {
                Ok(outcome) => outcome,
                Err(defect) => return Exit::Die(defect.into()),
            };
            let mut result =
                crate::PreparedCleanupAccumulator::from_reserved(outcome, self.cleanup);
            if let Some(unclaimed) = unclaimed {
                result.append_cleanup(unclaimed);
            }
            if let Some(abandoned) = abandoned {
                result.append_cleanup(abandoned);
            }
            result.finish()
        };
        // Match the existing uninterruptible boundary: protected cleanup settles
        // first, then its actual caller's cancellation/failure frontier publishes.
        match std::panic::catch_unwind(AssertUnwindSafe(|| match caller.admitted() {
            Ok(context) => {
                context.record_protected_failure(&outcome);
                runtime::publish(outcome, context)
            }
            Err(error) => outcome::append_cleanup(outcome, Exit::Die(error.into())),
        })) {
            Ok(outcome) => outcome,
            Err(payload) => Exit::Die(self.publication_panic.capture(payload)),
        }
    }
}
/// Registered ticket, inline ticket, retirement tag, and shared close record.
type ChildTickets<E> = (Ticket<E>, Ticket<E>, usize, SharedFrameValue<Recorded<E>>);

/// Reserves both competing close paths and their diagnostics before the child opens.
fn tickets<E: Send + 'static>(
    owner: PreparedScopeOwner<E>,
    prepared: &PreparedScope<E>,
    native: &NativeContext,
    panics: &PreparedPanicPool,
    cleanup: &PreparedCleanupConfig<E>,
) -> Result<ChildTickets<E>, MemoryError> {
    let [Some(first_panic), Some(second_panic)] = panics.try_reserve_group()? else {
        return Err(MemoryError::UnsupportedRunContract);
    };
    let admitted = native.admitted()?;
    let frames = admitted
        .frames()
        .ok_or(MemoryError::MissingRuntimeStorage)?;
    let protected = admitted.try_protected()?;
    let closing = owner.reserve_close_ordinary::<()>(frames, &protected)?;
    let terminal = PreparedNestedReservation::reserve(frames)?;
    let recorded = frames
        .reserve::<Recorded<E>>()?
        .initialize_shared(Recorded {
            outcome: MetadataLock::new(None),
            inline_claimed: AtomicBool::new(false),
            future_ended: AtomicBool::new(false),
            consumer_ended: AtomicBool::new(false),
            acknowledgement: AtomicWaker::new(),
        });
    let output = recorded.try_clone()?;
    let context = protected.try_capture()?;
    let operation = async move {
        let outcome = runtime::evaluate_raw_reserved(&context, terminal, |finish| {
            closing
                .dispatch(
                    Exit::Success(()),
                    runtime::prepared_graph::Continuation(finish),
                )
                .0
        })
        .await;
        let previous = output.value().outcome.lock().replace(outcome);
        drop(previous);
    };
    // Reuse the established typed pinned future/footer owner. There is no new
    // erasure or pin projection here; Ended runs after actual future retirement.
    let reservation = PreparedScopedUnitFutureReservation::reserve(frames)?;
    let operation = reservation.initialize(
        operation,
        crate::prepared_provider::PlainWorker,
        Ended(recorded.try_clone()?),
    );
    let canonical = frames
        .reserve::<MetadataLock<Option<PreparedUnitFuture>>>()?
        .initialize_shared(MetadataLock::new(Some(operation)));
    let tag = std::ptr::from_ref(canonical.value()).addr();
    let first = Ticket {
        canonical: canonical.try_clone()?,
        recorded: recorded.try_clone()?,
        acknowledgement: prepared.reserve_acknowledgement(frames, &protected)?,
        terminal: PreparedNestedReservation::reserve(frames)?,
        protected: protected.try_capture()?,
        prepared: prepared.try_clone()?,
        cleanup: cleanup.reserve_failures()?,
        publication_panic: first_panic,
        inline: false,
    };
    let second = Ticket {
        canonical,
        recorded: recorded.try_clone()?,
        acknowledgement: prepared.reserve_acknowledgement(frames, &protected)?,
        terminal: PreparedNestedReservation::reserve(frames)?,
        protected,
        prepared: prepared.try_clone()?,
        cleanup: cleanup.reserve_failures()?,
        publication_panic: second_panic,
        inline: true,
    };
    Ok((first, second, tag, recorded))
}
/// Opens the source in an independent child, forwards each item, and combines source and close failures.
pub(super) async fn append<A, E, R>(
    bridge: StreamContext<A, E, R>,
    source: Stream<A, E, R>,
) -> Result<(), Exit<(), E>>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let on_capacity = bridge.storage.on_capacity;
    let prepare = (|| {
        let owner = bridge.memory.children.checkout()?;
        let prepared = owner.handle()?;
        let child = crate::effect_scope! { from_prepared; scope: prepared.try_clone()?, storage: &bridge.storage, }?;
        let (registered, inline, tag, recorded) = tickets(
            owner,
            &prepared,
            &bridge.native,
            &bridge.memory.panics,
            &bridge.memory.cleanup,
        )?;
        let cleanup = bridge.memory.cleanup.reserve_failures()?;
        let dropper = bridge.storage.capture(MetadataLock::new(Some(
            bridge.drop_body.try_clone()?.into_trigger(recorded),
        )))?;
        let drop_tag = std::ptr::from_ref(dropper.value()).addr();
        Ok::<_, MemoryError>((child, registered, inline, tag, cleanup, dropper, drop_tag))
    })();
    let (child, registered, inline, tag, cleanup, dropper, drop_tag) =
        prepare.map_err(|error| runtime::capacity_failure(on_capacity, error))?;
    let pending = MetadataLock::new(Some(registered));
    let parent = bridge
        .context
        .scope()
        .map_err(|error| runtime::capacity_failure(on_capacity, error))?;
    let (registration, retirement) = parent
        .add_release_tagged(
            &bridge.storage,
            &bridge.memory.cleanup,
            tag,
            move |_, native| {
                let ticket = pending.lock().take();
                async move {
                    match ticket {
                        Some(ticket) => ticket.run(native).await,
                        None => Exit::Die(crate::LibraryDefect::FutureFactoryConsumed.into()),
                    }
                }
            },
        )
        .map_err(|error| runtime::capacity_failure(on_capacity, error))?;
    bridge.context.bind(registration).await?;
    // This is later than the child acknowledgement in the same original
    // opening owner. It leaves normal child/local destruction order untouched;
    // only a restored pending inline closer is detached to break its wait cycle.
    let (drop_registration, drop_retirement) = parent
        .add_release_tagged(
            &bridge.storage,
            &bridge.memory.cleanup,
            drop_tag,
            move |_, _| {
                let trigger = dropper.value().lock().take();
                async move {
                    match trigger {
                        Some(trigger) => trigger.await,
                        None => Exit::Die(crate::LibraryDefect::FutureFactoryConsumed.into()),
                    }
                }
            },
        )
        .map_err(|error| runtime::capacity_failure(on_capacity, error))?;
    bridge.context.bind(drop_registration).await?;
    let result = async {
        let open = crate::stream! { open_in; stream: source, scope: child, };
        let reader = bridge.context.bind(open).await?;
        loop {
            let next = crate::stream! { pull; reader: &reader, };
            match bridge.context.bind(next).await? {
                Chunk::End => return Ok(()),
                chunk @ (Chunk::One(_) | Chunk::Values(_)) => {
                    for value in chunk {
                        bridge.emit(value).await?;
                    }
                }
            }
        }
    }
    .await;
    let closed = inline.run(bridge.native.clone()).await;
    drop_retirement.retire();
    retirement.retire();
    match (result, closed.into_failure()) {
        (Ok(()), Ok(())) => Ok(()),
        (Ok(()), Err(failure)) | (Err(failure), Ok(())) => Err(failure),
        (Err(primary), Err(closing)) => {
            let mut outcome = crate::PreparedCleanupAccumulator::from_reserved(primary, cleanup);
            outcome.append_cleanup(closing);
            outcome.finish().into_failure()
        }
    }
}
