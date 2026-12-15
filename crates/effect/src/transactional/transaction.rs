//! Typed transactional composition, retry, and commit.

use super::internal::journal::{JournalError, ReleaseJournal, TxJournal};
use super::{HasTransactionDomain, TransactionDomain};
use crate::internal::runtime::{self, Step};
use crate::internal::runtime_storage::FutureReservation;
use crate::memory::MemoryError;
use crate::{Defect, Effect, Exit, ResourceValue, Scope};
use crate::{effect, effect_scope_acquire, service, transaction};
use futures_util::FutureExt;
use futures_util::future::{poll_fn, select};
use std::num::NonZeroUsize;
use std::panic::AssertUnwindSafe;
use std::pin::pin;
use std::sync::Arc;
use std::task::Poll;

/// Type alias for transaction step in transactional transaction.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
type TransactionStep<A, E> = dyn Fn(&mut TxJournal) -> TxStep<A, E> + Send + Sync;

enum AtomicDomain {
    Environment,
    Selected(Arc<TransactionDomain>),
    Release {
        domain: Arc<TransactionDomain>,
        journal: ReleaseJournal,
    },
}

///
/// # Returns
/// Type: `()`.
async fn yield_after_conflict() {
    let mut yielded = false;
    poll_fn(|context| {
        if std::mem::replace(&mut yielded, true) {
            Poll::Ready(())
        } else {
            context.waker().wake_by_ref();
            Poll::Pending
        }
    })
    .await;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// The caller’s bounds for optimistic conflict retries and waiting.
pub struct TransactionPolicy {
    /// Explicit finite conflict retries; no hidden spin or backoff constant.
    pub max_conflicts: NonZeroUsize,
}

#[derive(Debug)]
/// An expected failure, conflict, or domain failure during atomic execution.
///
/// # Type parameters
/// - `E`: Domain-error type.
pub enum TransactionError<E> {
    /// The application’s expected domain operation failed. Retains the `E` detail.
    Domain(E),
    /// The transaction references cells from different domains.
    MixedDomain,
    /// The required cell is missing.
    MissingCell,
    /// The supplied value type does not match the required or recorded value.
    WrongValueType,
    /// No further version can be allocated without exceeding its range.
    VersionExhausted,
    /// The configured conflict limit was reached.
    ConflictLimit,
    /// A transaction requested retry without observing any cell to await.
    RetryWithoutReads,
    /// Execution was cancelled.
    Cancelled,
    /// The prepared domain could not reserve journal or retry working storage.
    Memory(MemoryError),
}

impl<E> TransactionError<E> {
    /// # Type parameters
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `error` (`JournalError`): The error to propagate or record.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) const fn from_journal(error: JournalError) -> Self {
        match error {
            JournalError::MixedDomain => Self::MixedDomain,
            JournalError::MissingCell => Self::MissingCell,
            JournalError::WrongValueType => Self::WrongValueType,
            JournalError::VersionExhausted => Self::VersionExhausted,
            JournalError::Conflict => Self::ConflictLimit,
            JournalError::Memory(error) => Self::Memory(error),
        }
    }
}

/// Variants of tx step used by transactional transaction.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
pub enum TxStep<A, E> {
    /// The transaction body produced a success value.
    Success(A),
    /// The transaction body produced its declared domain error.
    Failure(E),
    /// The transaction must wait for an observed reference to change.
    Retry,
    /// The optimistic snapshot became stale and must be retried.
    Conflict,
    /// The transaction violated a domain or execution contract.
    Invalid(TransactionError<E>),
}

/// An inert, reusable transaction description.
///
/// Native macro bodies use the typed
/// journal bridge, and combinators admit only transactional operations; an
/// Effect/Future cannot be bound as a transaction step.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
pub struct Transaction<A: Send + 'static, E: Send + 'static> {
    evaluate: Arc<TransactionStep<A, E>>,
}

impl<A: Send + 'static, E: Send + 'static> Clone for Transaction<A, E> {
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        Self {
            evaluate: Arc::clone(&self.evaluate),
        }
    }
}

impl<A: Send + 'static, E: Send + 'static> Transaction<A, E> {
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `evaluate` (`impl Fn(&mut TxJournal) -> TxStep<A, E> + Send + Sync + 'static`): The evaluate supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) fn new(
        evaluate: impl Fn(&mut TxJournal) -> TxStep<A, E> + Send + Sync + 'static,
    ) -> Self {
        Self {
            evaluate: Arc::new(evaluate),
        }
    }

    /// Build a transaction from a typed journal body, reconstructing locals on each attempt.
    ///
    /// This generated-code bridge accepts only transactions in `TransactionContext::bind`.
    /// It never runs an asynchronous Effect inside a retried journal. Panics are classified
    /// by the enclosing atomic execution, and cancellation checkpoints stop native loops.
    #[doc(hidden)]
    pub fn from_body(
        body: impl Fn(&mut TransactionContext<'_, E>) -> Result<A, TransactionFailure<E>>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        Self::new(move |journal| {
            let mut context = TransactionContext {
                journal,
                error: std::marker::PhantomData,
            };
            match body(&mut context) {
                Ok(value) => TxStep::Success(value),
                Err(step) => match step {
                    TransactionFailure::Domain(error) => TxStep::Failure(error),
                    TransactionFailure::Retry => TxStep::Retry,
                    TransactionFailure::Conflict => TxStep::Conflict,
                    TransactionFailure::Invalid(error) => TxStep::Invalid(error),
                },
            }
        })
    }

    /// Produce a fresh successful value when this description is executed.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `value` (`impl Fn() -> A + Send + Sync + 'static`): Value read, transformed, encoded, or stored by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn succeed_with(value: impl Fn() -> A + Send + Sync + 'static) -> Self {
        transaction! {
            value()
        }
    }

    /// Create a fresh expected transaction error when this description runs.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `error` (`impl Fn() -> E + Send + Sync + 'static`): The error to propagate or record.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn fail_with(error: impl Fn() -> E + Send + Sync + 'static) -> Self {
        Self::new(move |_| TxStep::Failure(error()))
    }

    #[must_use]
    /// Describe another attempt under the supplied retry policy.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn retry() -> Self {
        Self::new(|_| TxStep::Retry)
    }

    /// Transform successful values while preserving other outcome channels.
    ///
    /// # Type parameters
    /// - `B`: Transformed value type. Bounds: `Send + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `map` (`impl Fn(A) -> B + Send + Sync + 'static`): The map supplied to this operation.
    ///
    /// # Returns
    /// Type: `Transaction<B, E>`.
    pub fn map<B: Send + 'static>(
        self,
        map: impl Fn(A) -> B + Send + Sync + 'static,
    ) -> Transaction<B, E> {
        Transaction::new(move |journal| match (self.evaluate)(journal) {
            TxStep::Success(value) => TxStep::Success(map(value)),
            TxStep::Failure(error) => TxStep::Failure(error),
            TxStep::Retry => TxStep::Retry,
            TxStep::Conflict => TxStep::Conflict,
            TxStep::Invalid(error) => TxStep::Invalid(error),
        })
    }

    /// Map expected journal-body errors while preserving retries, conflicts and
    /// invalid-domain failures. Evaluation still occurs in the same journal attempt;
    /// the callback cannot suspend or execute an Effect inside that attempt.
    pub fn map_error<F: Send + 'static>(
        self,
        map: impl Fn(E) -> F + Send + Sync + 'static,
    ) -> Transaction<A, F> {
        Transaction::new(move |journal| match (self.evaluate)(journal) {
            TxStep::Success(value) => TxStep::Success(value),
            TxStep::Failure(error) => TxStep::Failure(map(error)),
            TxStep::Retry => TxStep::Retry,
            TxStep::Conflict => TxStep::Conflict,
            TxStep::Invalid(error) => TxStep::Invalid(match error {
                TransactionError::Domain(error) => TransactionError::Domain(map(error)),
                TransactionError::MixedDomain => TransactionError::MixedDomain,
                TransactionError::MissingCell => TransactionError::MissingCell,
                TransactionError::WrongValueType => TransactionError::WrongValueType,
                TransactionError::VersionExhausted => TransactionError::VersionExhausted,
                TransactionError::ConflictLimit => TransactionError::ConflictLimit,
                TransactionError::RetryWithoutReads => TransactionError::RetryWithoutReads,
                TransactionError::Cancelled => TransactionError::Cancelled,
                TransactionError::Memory(error) => TransactionError::Memory(error),
            }),
        })
    }

    /// Build a dependent operation from each successful value.
    ///
    /// # Type parameters
    /// - `B`: Transformed value type. Bounds: `Send + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `next` (`impl Fn(A) -> Transaction<B, E> + Send + Sync + 'static`): Next value or state produced by the transition.
    ///
    /// # Returns
    /// Type: `Transaction<B, E>`.
    #[doc(alias = "flatMap")]
    pub fn flat_map<B: Send + 'static>(
        self,
        next: impl Fn(A) -> Transaction<B, E> + Send + Sync + 'static,
    ) -> Transaction<B, E> {
        Transaction::new(move |journal| match (self.evaluate)(journal) {
            TxStep::Success(value) => (next(value).evaluate)(journal),
            TxStep::Failure(error) => TxStep::Failure(error),
            TxStep::Retry => TxStep::Retry,
            TxStep::Conflict => TxStep::Conflict,
            TxStep::Invalid(error) => TxStep::Invalid(error),
        })
    }

    /// Try the second branch only when the first explicitly retries. Writes
    /// from the abandoned branch are rolled back; both read sets remain
    /// observed if both branches retry.
    #[must_use]
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    ///
    /// # Parameters
    /// - `other` (`Self`): Second value used for comparison or composition.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn or_else(self, other: Self) -> Self {
        Self::new(move |journal| {
            let before = match journal.branch() {
                Ok(branch) => branch,
                Err(error) => return TxStep::Invalid(TransactionError::Memory(error)),
            };
            match (self.evaluate)(journal) {
                TxStep::Retry => {
                    let first_reads = journal.rollback(before);
                    let second = (other.evaluate)(journal);
                    if matches!(&second, TxStep::Retry)
                        && let Err(error) = journal.merge_observed(first_reads)
                    {
                        return TxStep::Invalid(TransactionError::Memory(error));
                    }
                    second
                }
                result @ (TxStep::Success(_)
                | TxStep::Failure(_)
                | TxStep::Conflict
                | TxStep::Invalid(_)) => result,
            }
        })
    }

    /// Lazily validate and commit transaction writes in R's transaction domain.
    ///
    /// Each conflict retry evaluates against a fresh journal under `max_conflicts`.
    /// Cancellation during conflict/cell/permit waits remains interruption; it does not
    /// commit writes or become a typed domain error. Defects are caught and application
    /// captures are destroyed outside commit gates. Transaction composition excludes
    /// arbitrary Effect/Future bindings; this boundary is stronger than effect composition.
    pub fn atomically<R>(&self, policy: TransactionPolicy) -> Effect<A, TransactionError<E>, R>
    where
        R: HasTransactionDomain + Send + Sync + 'static,
    {
        self.atomically_with(policy, AtomicDomain::Environment)
    }

    fn atomically_with<R>(
        &self,
        policy: TransactionPolicy,
        authority: AtomicDomain,
    ) -> Effect<A, TransactionError<E>, R>
    where
        R: HasTransactionDomain + Send + Sync + 'static,
    {
        let transaction = self.clone();
        Effect::new(move |env: Arc<R>, context, finish| {
            // Scoped releases already hold a cleanup journal. Do not add a
            // suspension admission failure after the acquisition committed.
            let pending = match context
                .frames()
                .filter(|_| !context.cancellation_is_masked())
            {
                Some(pool) => match FutureReservation::reserve(pool) {
                    Ok(reservation) => Some(reservation),
                    Err(error) => {
                        return runtime::finish(
                            finish,
                            Exit::Fail(TransactionError::Memory(error)),
                        );
                    }
                },
                None => None,
            };
            let cancellation = context.cancellation;
            let transaction = transaction.clone();
            let (selected, reserved) = match &authority {
                AtomicDomain::Environment => (None, Ok(None)),
                AtomicDomain::Selected(domain) => (Some(Arc::clone(domain)), Ok(None)),
                AtomicDomain::Release { domain, journal } => {
                    (Some(Arc::clone(domain)), journal.take().map(Some))
                }
            };
            let execute = async move {
                let result = AssertUnwindSafe(async move {
                    let mut reserved = reserved.map_err(TransactionError::Memory)?;
                    let domain = selected.unwrap_or_else(|| env.transaction_domain());
                    transaction
                        .evaluate_journal(policy, &domain, &mut reserved, &cancellation)
                        .await
                })
                .catch_unwind()
                .await;
                match result {
                    Ok(Ok(value)) => Exit::Success(value),
                    Ok(Err(TransactionError::Cancelled)) => Exit::Interrupted,
                    Ok(Err(error)) => Exit::Fail(error),
                    Err(panic) => Exit::Die(Defect::from_panic(panic)),
                }
            };
            match pending {
                Some(reservation) => reservation.start(|| execute, finish),
                None => Step::suspended(Box::pin(
                    async move { runtime::finish(finish, execute.await) },
                )),
            }
        })
    }
    async fn evaluate_journal(
        &self,
        policy: TransactionPolicy,
        domain: &TransactionDomain,
        reserved: &mut Option<super::internal::journal::JournalBranch>,
        cancellation: &crate::Cancellation,
    ) -> Result<A, TransactionError<E>> {
        let is_release = reserved.is_some();
        let mut conflicts = 0usize;
        loop {
            if cancellation.is_requested() {
                return Err(TransactionError::Cancelled);
            }
            let journal_cancellation =
                cancellation.try_clone().map_err(TransactionError::Memory)?;
            let mut journal = TxJournal::new(Arc::clone(&domain.inner), reserved.take())
                .map_err(TransactionError::Memory)?;
            journal.cancellation = Some(journal_cancellation);
            match (self.evaluate)(&mut journal) {
                TxStep::Success(value) => {
                    if cancellation.is_requested() {
                        return Err(TransactionError::Cancelled);
                    }
                    match journal.commit() {
                        // No suspension follows commit: the successful value is
                        // handed to the owning continuation in this poll.
                        Ok(_) => return Ok(value),
                        Err(JournalError::Conflict) => {}
                        Err(error) => {
                            return Err(TransactionError::from_journal(error));
                        }
                    }
                }
                TxStep::Failure(error) => return Err(TransactionError::Domain(error)),
                TxStep::Invalid(error) => return Err(error),
                TxStep::Conflict => {}
                TxStep::Retry => {
                    if !journal.has_reads() {
                        return Err(TransactionError::RetryWithoutReads);
                    }
                    let observed = journal
                        .reserve_observed()
                        .map_err(TransactionError::Memory)?;
                    if is_release {
                        *reserved = Some(journal.recycle());
                    } else {
                        drop(journal);
                    }
                    let listener = domain
                        .inner
                        .reserve_retry()
                        .map_err(TransactionError::Memory)?;
                    if observed.is_stale(&domain.inner) {
                        continue;
                    }
                    if domain.inner.is_prepared() {
                        let cancelled = cancellation
                            .reserve_prepared_wait_owned()
                            .map_err(TransactionError::Memory)?;
                        let _ = select(pin!(listener), pin!(cancelled.wait())).await;
                    } else {
                        let cancelled = cancellation
                            .try_cancelled()
                            .map_err(TransactionError::Memory)?;
                        let _ = select(pin!(listener), pin!(cancelled)).await;
                    }
                    if cancellation.is_requested() {
                        return Err(TransactionError::Cancelled);
                    }
                    continue;
                }
            }
            conflicts = conflicts
                .checked_add(1)
                .ok_or(TransactionError::ConflictLimit)?;
            if conflicts > policy.max_conflicts.get() {
                return Err(TransactionError::ConflictLimit);
            }
            if is_release {
                *reserved = Some(journal.recycle());
            } else {
                drop(journal);
            }
            yield_after_conflict().await;
        }
    }
}

impl<E: Send + 'static> Transaction<(), E> {
    pub(crate) fn acquire_scoped<R>(
        &self,
        scope: &Scope<TransactionError<E>>,
        release: Self,
        policy: TransactionPolicy,
    ) -> Effect<ResourceValue<()>, TransactionError<E>, R>
    where
        R: HasTransactionDomain + Send + Sync + 'static,
    {
        let acquire = self.clone();
        let scope = match scope.try_clone() {
            Ok(scope) => scope,
            Err(error) => return crate::effect_fail! { error: TransactionError::Memory(error), },
        };
        effect! {
            let acquire = acquire.clone();
            let release = release.clone();
            let checked_scope = scope.try_clone().map_err(TransactionError::Memory);
            let scope = crate::effect_from_result! { once; result: checked_scope, }?;
            let domain = service! { env: |env: &R| env.transaction_domain(), }?;
            let (domain, reserved) = crate::effect_try_sync! {
                once; body: move || {
                    let journal = domain.inner.reserve_cleanup().map_err(TransactionError::Memory)?;
                    Ok((domain, journal))
                },
            }?;
            let release_domain = reserved.map_or_else(
                || AtomicDomain::Environment,
                |journal| AtomicDomain::Release { domain: Arc::clone(&domain), journal },
            );
            let release = release.atomically_with(policy, release_domain);
            effect_scope_acquire! {
                scope: scope,
                acquire: acquire.atomically_with(policy, AtomicDomain::Selected(domain)),
                release: move |()| release.clone(),
            }?
        }
    }

    /// Rebuild the input iterable for each transaction evaluation and consume its items in order.
    ///
    /// Owned items need no Clone bound. The first failure or retry request stops that
    /// attempt; a conflict retry starts with a fresh iterable and journal. The body
    /// constructs transactions, not arbitrary asynchronous effects.
    pub fn for_each<Items>(
        items: impl Fn() -> Items + Send + Sync + 'static,
        body: impl Fn(Items::Item) -> Self + Send + Sync + 'static,
    ) -> Self
    where
        Items: IntoIterator + 'static,
    {
        Self::new(move |journal| {
            for item in items() {
                match (body(item).evaluate)(journal) {
                    TxStep::Success(()) => {}
                    TxStep::Failure(error) => return TxStep::Failure(error),
                    TxStep::Retry => return TxStep::Retry,
                    TxStep::Conflict => return TxStep::Conflict,
                    TxStep::Invalid(error) => return TxStep::Invalid(error),
                }
            }
            TxStep::Success(())
        })
    }
}

/// A non-success journal decision transported by generated native Rust `?`.
/// It cannot represent success or admit external Effects into the journal.
#[doc(hidden)]
pub enum TransactionFailure<E> {
    /// Expected domain failure from a bound transaction.
    Domain(E),
    /// Retry decision preserving the journal read set.
    Retry,
    /// Journal conflict requiring reconstruction of the attempt.
    Conflict,
    /// Typed invalid/cancelled journal execution.
    Invalid(TransactionError<E>),
}

/// Borrow of the journal for one attempt; it cannot escape or select a runtime.
#[doc(hidden)]
pub struct TransactionContext<'a, E> {
    /// Exclusive journal shared by all binds in this attempt.
    journal: &'a mut TxJournal,
    /// Carries the typed failure channel without storing an error.
    error: std::marker::PhantomData<fn() -> E>,
}
impl<E: Send + 'static> TransactionContext<'_, E> {
    /// Evaluate only a typed transaction in the current journal, stopping on any decision.
    /// # Errors
    /// Returns domain failure, retry, conflict, invalid transaction or cancellation observed before or while evaluating the step.
    pub fn bind<A: Send + 'static>(
        &mut self,
        program: impl std::borrow::Borrow<Transaction<A, E>>,
    ) -> Result<A, TransactionFailure<E>> {
        let program: &Transaction<A, E> = std::borrow::Borrow::borrow(&program);
        self.checkpoint()?;
        match (program.evaluate)(self.journal) {
            TxStep::Success(value) => Ok(value),
            TxStep::Failure(error) => Err(TransactionFailure::Domain(error)),
            TxStep::Retry => Err(TransactionFailure::Retry),
            TxStep::Conflict => Err(TransactionFailure::Conflict),
            TxStep::Invalid(error) => Err(TransactionFailure::Invalid(error)),
        }
    }
    /// Observe interruption between loop iterations and transaction operations.
    /// # Errors
    /// Returns `TransactionFailure::Invalid(TransactionError::Cancelled)` if cancellation has been requested.
    pub fn checkpoint(&self) -> Result<(), TransactionFailure<E>> {
        if self
            .journal
            .cancellation
            .as_ref()
            .is_some_and(crate::Cancellation::is_requested)
        {
            Err(TransactionFailure::Invalid(TransactionError::Cancelled))
        } else {
            Ok(())
        }
    }
}
