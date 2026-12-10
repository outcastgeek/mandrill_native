//! Native async SQL kernel shared by Effect and native Identity stores.
//!
//! No method creates or invokes an Effect runtime. Tokio is the selected local
//! `SQLx` provider's reactor; every operation has an exclusive connection owner.

use crate::prepared_rows::{NativeRows, PreparedSqlRowLanes, ReservedNativeRows, RowLaneLease};
use crate::{SqlError, SqlStatement};
use effect::memory::{
    Admission, AdmissionBundle, Bytes, FixedVector, MemoryError, PreparedMemory, RegionId,
    SharedSlot, SlotPool,
};
use futures_util::{FutureExt, StreamExt, TryStreamExt, stream::BoxStream};
use sqlx::{
    Arguments, AssertSqlSafe, Connection, SqlSafeStr, Turso, TursoConnection, TursoPool,
    TursoQueryResult, TursoRow,
};
use std::{
    cell::UnsafeCell,
    future::Future,
    ops::{Deref, DerefMut},
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
};
use tokio::sync::{Mutex, MutexGuard, OwnedMutexGuard};

/// Exact native result sequence retained by an owned cursor.
type OrdinaryCursorItems =
    BoxStream<'static, Result<either::Either<TursoQueryResult, TursoRow>, sqlx::Error>>;
/// Preserve ordinary versus prepared cursor error representations while traversing native results.
enum CursorItems {
    /// Execute against ordinary driver result storage and errors.
    Ordinary(
        /// The ordinary stream of native rows and ordinary driver errors.
        OrdinaryCursorItems,
    ),
    /// Retain the prepared driver cursor and its distinct backing-admission failures.
    Prepared(
        /// The owned stream yielding prepared rows and typed admission errors.
        BoxStream<
            'static,
            Result<either::Either<TursoQueryResult, TursoRow>, sqlx::PreparedTursoCursorError>,
        >,
    ),
}

/// Native callback borrowing one exclusive connection; its output cannot borrow the lease.
pub type NativeFuture<'a, A> = Pin<Box<dyn Future<Output = Result<A, SqlError>> + Send + 'a>>;

/// A scoped native operation that may retain borrowed credentials or payload slices.
///
/// The future may borrow both the connection and the operation's inputs. `Self: 'a`
/// limits that borrow to the caller's real input lifetime; no `'static` capture,
/// payload copy, blanket Clone or nested Effect runtime is required. Implementors
/// own their `SQLx` statements while the kernel owns transaction settlement.
pub trait NativeOperation<A: Send>: Send + Sized {
    /// Consume this invocation under one exclusive connection borrow.
    fn run<'a>(
        self,
        connection: &'a mut TursoConnection,
    ) -> impl Future<Output = Result<A, SqlError>> + Send + 'a
    where
        Self: 'a,
        A: 'a;

    /// Erase the operation future at the lease lifetime before entering settlement.
    /// Existing implementations retain their scoped future and borrowed inputs.
    fn run_boxed<'a>(self, connection: &'a mut TursoConnection) -> NativeFuture<'a, A>
    where
        Self: 'a,
        A: 'a,
    {
        Box::pin(self.run(connection))
    }
}

/// Adapt the convenient owned-capture closure form to the same scoped operation path.
struct ClosureOperation<F>(
    /// The caller closure invoked with exclusive access to the native connection.
    F,
);
impl<A: Send, F> NativeOperation<A> for ClosureOperation<F>
where
    F: for<'a> FnOnce(&'a mut TursoConnection) -> NativeFuture<'a, A> + Send,
{
    /// Invoke the closure exactly once; the kernel still retains the cleanup owner.
    fn run<'a>(
        self,
        connection: &'a mut TursoConnection,
    ) -> impl Future<Output = Result<A, SqlError>> + Send + 'a
    where
        Self: 'a,
        A: 'a,
    {
        (self.0)(connection)
    }

    /// Return the closure's boxed future directly without adding a second heap allocation.
    fn run_boxed<'a>(self, connection: &'a mut TursoConnection) -> NativeFuture<'a, A>
    where
        Self: 'a,
        A: 'a,
    {
        (self.0)(connection)
    }
}

#[derive(Clone)]
/// Retain the `SQLx` pool and optional pending-acquisition admission authority.
struct ConnectionPool {
    /// `SQLx` pool retaining native connection acquisition authority.
    provider: TursoPool,
    /// Optional admission charged while a pool acquisition is pending.
    pending_admission: Option<Arc<Admission<'static, 1>>>,
}

impl ConnectionPool {
    /// Claim one pending checkout permit when the kernel has an admission policy.
    fn reserve_pending(&self) -> Result<Option<AdmissionBundle<'static, 1>>, MemoryError> {
        self.pending_admission
            .as_deref()
            .map(|admission| admission.reserve([1], [0]))
            .transpose()
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Hold the pending permit through the provider's acquisition hooks.
    async fn acquire(&self) -> Result<sqlx::pool::PoolConnection<Turso>, SqlError> {
        self.acquire_reserved(self.reserve_pending().map_err(SqlError::Memory)?)
            .await
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Acquire a native checkout while retaining the supplied pending admission.
    async fn acquire_reserved(
        &self,
        _pending: Option<AdmissionBundle<'static, 1>>,
    ) -> Result<sqlx::pool::PoolConnection<Turso>, SqlError> {
        self.provider.acquire().await.map_err(Into::into)
    }
}

/// Authoritative local shared `SQLx` pool. Native stores use operation-owned transactions.
#[derive(Clone)]
#[must_use]
pub struct SqlKernel {
    /// Shared native pool and optional pending-checkout admission.
    pool: ConnectionPool,
    /// Private configuration identity retained by maintenance grants.
    identity: Arc<dyn std::any::Any + Send + Sync>,
    /// Optional prepared session-control registry selected for kernel operations.
    session_pool: Option<Arc<PreparedSqlSessionPool>>,
    /// Optional prepared native row backing selected for this session.
    rows_pool: Option<NativeRows>,
    /// Optional prepared panic capture authority used during native lifecycle calls.
    prepared_panic_diagnostics: Option<Arc<effect::PreparedPanicPool>>,
}
impl SqlKernel {
    /// Select a pool. Replicas may perform reads but authoritative operations reject their topology.
    pub fn new(pool: TursoPool) -> Self {
        Self::with_identity(pool, Arc::new(()))
    }
    /// Bind the kernel to a private configuration identity used by maintenance grants.
    pub(crate) fn with_identity(
        pool: TursoPool,
        identity: Arc<dyn std::any::Any + Send + Sync>,
    ) -> Self {
        Self {
            pool: ConnectionPool {
                provider: pool,
                pending_admission: None,
            },
            identity,
            session_pool: None,
            rows_pool: None,
            prepared_panic_diagnostics: None,
        }
    }
    /// Select startup-prepared session controls for subsequent session acquisitions.
    pub fn with_session_pool(mut self, pool: Arc<PreparedSqlSessionPool>) -> Self {
        self.session_pool = Some(pool);
        self
    }
    /// Select retained prepared row backing for incremental cursors.
    pub fn with_rows_pool(mut self, pool: Arc<sqlx::PreparedTursoRowsPool>) -> Self {
        self.rows_pool = Some(NativeRows::Shared(pool));
        self
    }

    /// Select exclusive preprepared driver registries for incremental cursors.
    pub fn with_row_lanes(mut self, lanes: Arc<PreparedSqlRowLanes>) -> Self {
        self.rows_pool = Some(NativeRows::Lanes(lanes));
        self
    }

    /// Select a separate Slots admission for pending native pool checkouts.
    /// One work slot stays held while `SQLx` acquires the connection and runs its hooks.
    ///
    /// # Errors
    /// Returns `MemoryError::UnsupportedRunContract` unless the admission resource uses slot units.
    pub fn with_pending_checkout_admission(
        mut self,
        admission: Arc<Admission<'static, 1>>,
    ) -> Result<Self, MemoryError> {
        crate::prepared_rows::validate_slot_admission(&admission)?;
        self.pool.pending_admission = Some(admission);
        Ok(self)
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Acquire a checkout without publishing a session control.
    pub(crate) async fn acquire_connection(
        &self,
    ) -> Result<sqlx::pool::PoolConnection<Turso>, SqlError> {
        self.pool.acquire().await
    }
    /// Select the pool used to capture prepared lifecycle panics.
    pub(crate) fn with_prepared_panic_diagnostics(
        mut self,
        pool: Arc<effect::PreparedPanicPool>,
    ) -> Self {
        self.prepared_panic_diagnostics = Some(pool);
        self
    }
    /// Expose the selected panic pool for preflight at the operation boundary.
    pub(crate) fn prepared_panic_diagnostics(&self) -> Option<&effect::PreparedPanicPool> {
        self.prepared_panic_diagnostics.as_deref()
    }
    /// Reserve backing from the shared driver pool without starting SQL work.
    /// Exclusive lanes retain their permits inside Effect SQL cursor paths.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a prepared row reservation error, or `UnsupportedRunContract` when no shared prepared row pool is selected.
    pub fn reserve_prepared_rows(&self) -> Result<sqlx::PreparedTursoCursorReservation, SqlError> {
        match &self.rows_pool {
            Some(NativeRows::Shared(pool)) => pool.reserve_cursor().map_err(SqlError::PreparedRow),
            _ => Err(SqlError::Memory(MemoryError::UnsupportedRunContract)),
        }
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Reserve native cursor backing when a shared pool or exclusive lanes are configured.
    pub(crate) fn reserve_optional_rows(&self) -> Result<Option<ReservedNativeRows>, SqlError> {
        self.rows_pool.as_ref().map(NativeRows::reserve).transpose()
    }
    /// Borrow the exact `SQLx` pool for checked macros and independently owned native store calls.
    #[must_use]
    pub const fn pool(&self) -> &TursoPool {
        &self.pool.provider
    }
    /// Check selected configuration identity without publishing forgeable connection authority.
    #[must_use]
    pub fn same_configuration(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.identity, &other.identity)
    }
    /// Require embedded local write authority, rejecting read-only and synchronized configurations.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns `ReplicaNotAuthoritative` for synchronized pools or a configuration error for read-only pools.
    pub fn require_authoritative(&self) -> Result<(), SqlError> {
        let options = self.pool().connect_options();
        if options.sync_options().is_some() {
            return Err(SqlError::ReplicaNotAuthoritative);
        }
        if options.is_read_only() {
            return Err(SqlError::Configuration(
                "read-only pool cannot own writes".into(),
            ));
        }
        drop(options);
        Ok(())
    }
    /// Acquire one fresh exclusive operation owner through native pool admission.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a selected admission, session reservation, or native connection acquisition error.
    pub async fn session(&self) -> Result<NativeSession, SqlError> {
        if self.pool.pending_admission.is_some() {
            let connection = self.pool.acquire().await?;
            let reservation = self.reserve_optional_session().map_err(SqlError::Memory)?;
            return match reservation {
                Some(reservation) => Ok(reservation.open_acquired(connection).await),
                None => Ok(self.session_from_acquired(connection)),
            };
        }
        let reservation = self.reserve_optional_session().map_err(SqlError::Memory)?;
        if let Some(reservation) = reservation {
            return reservation.open().await;
        }
        let connection = self.pool.acquire().await?;
        Ok(self.session_from_acquired(connection))
    }
    /// Publish an already-acquired connection in an ordinary session with the kernel's selected policies.
    pub(crate) fn session_from_acquired(
        &self,
        connection: sqlx::pool::PoolConnection<Turso>,
    ) -> NativeSession {
        let mut session = NativeSession::new(ConnectionOwner::Pooled(connection));
        session.rows_pool.clone_from(&self.rows_pool);
        session
            .prepared_panic_diagnostics
            .clone_from(&self.prepared_panic_diagnostics);
        session
    }
    /// Claim the selected physical session control without opening a database connection.
    ///
    /// # Errors
    /// Returns a reservation error, or `UnsupportedRunContract` when no prepared session pool is selected.
    pub fn reserve_prepared_session(&self) -> Result<PreparedSqlSessionReservation, MemoryError> {
        self.reserve_optional_session()?
            .ok_or(MemoryError::UnsupportedRunContract)
    }
    /// Reserve the physical session control without opening a connection.
    pub(crate) fn reserve_optional_session(
        &self,
    ) -> Result<Option<PreparedSqlSessionReservation>, MemoryError> {
        self.session_pool
            .as_ref()
            .map(|pool| {
                Ok(PreparedSqlSessionReservation {
                    checkout: pool.checkout()?,
                    pool: self.pool.clone(),
                    rows_pool: self.rows_pool.clone(),
                    cleanup: pool.cleanup.clone(),
                    prepared_panic_diagnostics: self.prepared_panic_diagnostics.clone(),
                })
            })
            .transpose()
    }
    /// Retain an additional callback loan before execution can consume its inputs.
    pub(crate) fn reserve_optional_callback_session(
        &self,
    ) -> Result<Option<PreparedSqlCallbackSessionReservation>, MemoryError> {
        self.reserve_optional_session()?
            .map(|session| {
                // No session handle has been published from this checkout.
                let callback =
                    SessionLoan::try_new(&session.checkout.state, &session.checkout.signals)?;
                Ok(PreparedSqlCallbackSessionReservation { callback, session })
            })
            .transpose()
    }
    /// Reserve the cleanup tail selected by the prepared session pool.
    pub(crate) fn reserve_optional_cleanup(
        &self,
    ) -> Result<Option<effect::CleanupFailures<SqlError>>, MemoryError> {
        self.session_pool
            .as_ref()
            .and_then(|pool| pool.cleanup.as_ref())
            .map(|cleanup| cleanup.reserve_failures())
            .transpose()
    }
    /// Report whether subsequent sessions use a prepared control registry.
    pub(crate) const fn prepared_session_configured(&self) -> bool {
        self.session_pool.is_some()
    }

    /// Report whether execution must check out a connection before forming the session.
    pub(crate) const fn early_checkout_configured(&self) -> bool {
        self.prepared_session_configured() || self.pool.pending_admission.is_some()
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Reserve session and checkout admission before borrowing a native connection.
    async fn open_operation_lease(&self) -> Result<NativeOperationLease, SqlError> {
        let reservation = self.reserve_optional_session().map_err(SqlError::Memory)?;
        let pending = self.pool.reserve_pending().map_err(SqlError::Memory)?;
        self.open_reserved_operation_lease(reservation, pending)
            .await
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Use admitted storage to publish an exclusive native operation lease.
    async fn open_reserved_operation_lease(
        &self,
        reservation: Option<PreparedSqlSessionReservation>,
        pending: Option<AdmissionBundle<'static, 1>>,
    ) -> Result<NativeOperationLease, SqlError> {
        let mut connection = self.pool.acquire_reserved(pending).await?;
        // An abandoned callback can leave native state unsettled.
        connection.close_on_drop();
        if let Some(reservation) = reservation {
            let session = reservation.open_acquired(connection).await;
            let state = session.authority.lock_owned().await;
            Ok(NativeOperationLease::Prepared { state, session })
        } else {
            Ok(NativeOperationLease::Ordinary(connection))
        }
    }

    /// Execute a native callback on an independent pool lease, retaining static `SQLx` interoperability.
    pub fn with_connection<'op, A: Send + 'op, F>(&'op self, body: F) -> NativeFuture<'op, A>
    where
        F: for<'a> FnOnce(&'a mut TursoConnection) -> NativeFuture<'a, A> + Send + 'op,
    {
        crate::sql! { connection_operation; kernel: self, operation: ClosureOperation(body), }
    }
    /// Execute borrowed-input native work on one fresh lease without copying its inputs.
    pub fn connection_operation<'op, A: Send + 'op, O: NativeOperation<A> + 'op>(
        &'op self,
        operation: O,
    ) -> NativeFuture<'op, A> {
        Box::pin(async move {
            let mut lease = self.open_operation_lease().await?;
            let connection = lease.connection()?;
            let outcome =
                std::panic::AssertUnwindSafe(async { operation.run_boxed(connection).await })
                    .catch_unwind()
                    .await;
            let outcome = match outcome {
                Ok(outcome) => outcome,
                Err(panic) => Err(SqlError::NativeInvocation(Box::new(effect::Exit::Die(
                    effect::Defect::from_panic(panic),
                )))),
            };
            join_cleanup(outcome, lease.finish().await.map_or(Ok(()), Err))
        })
    }
    /// Execute one operation-owned BEGIN IMMEDIATE transaction and await commit or rollback.
    ///
    /// Cancellation by dropping this native future retires its lease. Commit errors
    /// are uncertain and never retried. The body borrows `SQLx` directly and may use
    /// checked query macros; it never enrolls in an ambient application transaction.
    /// The boxed Send future fixes this callback boundary's lifetime independently
    /// of callers lifting a whole operation into an Effect.
    pub fn transaction<'k, A: Send + 'k, F>(&'k self, body: F) -> NativeFuture<'k, A>
    where
        F: for<'a> FnOnce(&'a mut TursoConnection) -> NativeFuture<'a, A> + Send + 'k,
    {
        crate::sql! { transaction_operation; kernel: self, operation: ClosureOperation(body), }
    }
    /// Execute one operation-owned BEGIN IMMEDIATE transaction for borrowed native inputs.
    /// This is the same native settlement path used by the closure API. The kernel
    /// retains exclusive ownership through commit/rollback and acknowledged close;
    /// transaction leases are explicitly closed even after confirmed settlement,
    /// and unresolved acknowledgment is never retried as success.
    pub fn transaction_operation<'op, A: Send + 'op, O: NativeOperation<A> + 'op>(
        &'op self,
        operation: O,
    ) -> NativeFuture<'op, A> {
        Box::pin(async move {
            self.require_authoritative()?;
            let lease = self.open_operation_lease().await?;
            run_transaction_operation(lease, operation).await
        })
    }

    /// Admit the configured session control and pending checkout before producing
    /// arguments for a native transaction. Opening the native connection still occurs
    /// in `run` and is owned by `SQLx`.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns an authority validation, session reservation, or pending checkout admission error before native acquisition.
    pub fn reserve_transaction_operation(
        &self,
    ) -> Result<NativeTransactionReservation<'_>, SqlError> {
        self.require_authoritative()?;
        Ok(NativeTransactionReservation {
            kernel: self,
            session: self.reserve_optional_session().map_err(SqlError::Memory)?,
            pending: self.pool.reserve_pending().map_err(SqlError::Memory)?,
        })
    }

    /// Borrow an existing `SQLx` owner for a lifetime-bound native callback without disposing it.
    /// The Rust mutable borrow excludes simultaneous use and prevents escaping native transactions.
    pub fn with_borrowed<'op, A: Send + 'op, F>(
        connection: &'op mut TursoConnection,
        body: F,
    ) -> NativeFuture<'op, A>
    where
        F: for<'a> FnOnce(&'a mut TursoConnection) -> NativeFuture<'a, A> + Send + 'op,
    {
        Self::borrowed_operation(connection, ClosureOperation(body))
    }
    /// Borrow an existing native owner for input-scoped work; its owner remains responsible for close.
    pub fn borrowed_operation<'op, A: Send + 'op, O: NativeOperation<A> + 'op>(
        connection: &'op mut TursoConnection,
        operation: O,
    ) -> NativeFuture<'op, A> {
        Box::pin(async move {
            match std::panic::AssertUnwindSafe(async { operation.run_boxed(connection).await })
                .catch_unwind()
                .await
            {
                Ok(result) => result,
                Err(panic) => Err(SqlError::NativeInvocation(Box::new(effect::Exit::Die(
                    effect::Defect::from_panic(panic),
                )))),
            }
        })
    }
}

/// One transaction's admitted session and checkout controls.
#[must_use = "dropping the reservation returns its session and checkout controls"]
pub struct NativeTransactionReservation<'a> {
    /// Retained kernel authority needed to acquire or retire the native lease.
    kernel: &'a SqlKernel,
    /// Session ownership retained by the active operation or callback.
    session: Option<PreparedSqlSessionReservation>,
    /// Retained pending operation state awaiting lifecycle settlement.
    pending: Option<AdmissionBundle<'static, 1>>,
}
impl NativeTransactionReservation<'_> {
    /// Run the operation under the same BEGIN IMMEDIATE and settlement path as the ordinary kernel.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns an acquisition, transaction, operation, or cleanup error, preserving combined failures.
    pub async fn run<A: Send, O: NativeOperation<A>>(self, operation: O) -> Result<A, SqlError> {
        let lease = self
            .kernel
            .open_reserved_operation_lease(self.session, self.pending)
            .await?;
        run_transaction_operation(lease, operation).await
    }
}

#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
/// Begin native transaction work, retain the lease through settlement, and join disposal failures.
async fn run_transaction_operation<A: Send, O: NativeOperation<A>>(
    mut lease: NativeOperationLease,
    operation: O,
) -> Result<A, SqlError> {
    if let Err(error) = begin_native(lease.connection()?, true).await {
        return join_cleanup(Err(error), lease.finish().await.map_or(Ok(()), Err));
    }
    let outcome = match run_transaction_work(lease.connection()?, operation).await {
        std::ops::ControlFlow::Continue(value) => Ok(value),
        std::ops::ControlFlow::Break(error) => Err(error),
    };
    let close = lease.finish().await.map_or(Ok(()), Err);
    join_cleanup(outcome, close)
}

/// Run the scoped native callback, commit success or roll back failure, and retain any panic outcome.
async fn run_transaction_work<A: Send, O: NativeOperation<A>>(
    connection: &mut TursoConnection,
    operation: O,
) -> std::ops::ControlFlow<SqlError, A> {
    let result = std::panic::AssertUnwindSafe(async { operation.run_boxed(connection).await })
        .catch_unwind()
        .await;
    let outcome = match result {
        Ok(Ok(value)) => match commit_native(connection, true).await {
            Ok(()) => Ok(value),
            Err(primary) => match rollback_native(connection).await {
                Ok(()) => Err(primary),
                Err(cleanup) => Err(SqlError::Cleanup {
                    primary: Some(Box::new(primary)),
                    cleanup: Box::new(cleanup),
                }),
            },
        },
        Ok(Err(primary)) => match rollback_native(connection).await {
            Ok(()) => Err(primary),
            Err(cleanup) => Err(SqlError::Cleanup {
                primary: Some(Box::new(primary)),
                cleanup: Box::new(cleanup),
            }),
        },
        Err(panic) => {
            let cleanup = rollback_native(connection).await;
            Err(SqlError::NativeInvocation(Box::new(
                crate::client::append_cleanup(
                    effect::Exit::Die(effect::Defect::from_panic(panic)),
                    cleanup,
                ),
            )))
        }
    };
    outcome.map_or_else(
        std::ops::ControlFlow::Break,
        std::ops::ControlFlow::Continue,
    )
}

/// A lifetime-bound native callback borrows the actual pooled connection.
enum NativeOperationLease {
    /// An independent pooled connection with no prepared session-control guard.
    Ordinary(
        /// The pool checkout released when the lease is dropped.
        sqlx::pool::PoolConnection<Turso>,
    ),
    /// Exclusive prepared state and its session loan, retired in field order.
    Prepared {
        // On abandonment the guard must retire before the final session loan.
        /// Shared lock-protected connection ownership and lifecycle state.
        state: StateGuard,
        /// Session ownership retained by the active operation or callback.
        session: NativeSession,
    },
}
impl NativeOperationLease {
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Borrow the connection after checking the prepared session's current frame if applicable.
    fn connection(&mut self) -> Result<&mut TursoConnection, SqlError> {
        match self {
            Self::Ordinary(connection) => Ok(connection),
            Self::Prepared { state, session } => state.connection(session.frame, session.identity),
        }
    }

    /// Retire the operation owner and return any disposal failure; release a prepared session loan after the native owner.
    async fn finish(self) -> Option<SqlError> {
        match self {
            Self::Ordinary(connection) => finish_pool(connection).await.err(),
            Self::Prepared { state, session } => {
                let failure = finish_operation_owner(take_operation_owner(state)).await;
                drop(session);
                failure
            }
        }
    }
}

/// Close an owned session in rollback, settlement and disposal order while retaining faults from all phases.
async fn close_owned_session(
    mut owner: ConnectionOwner,
    state: &mut SessionState,
    uncertain: bool,
    rollback_diagnostic: &mut Option<effect::PreparedPanicReservation>,
    settle_diagnostic: &mut Option<effect::PreparedPanicReservation>,
    close_diagnostic: &mut Option<effect::PreparedPanicReservation>,
) -> CloseFailures {
    state.phase = Phase::Closed;
    state.frames.clear();
    let mut rollback = None;
    while state.depth > 0 {
        match rollback_fault_with(owner.connection(), rollback_diagnostic).await {
            Ok(()) => state.depth -= 1,
            Err(error) => {
                rollback = Some(error);
                break;
            }
        }
    }
    let settle = settle_fault_with(owner.connection(), settle_diagnostic)
        .await
        .err();
    if uncertain || rollback.is_some() || settle.is_some() {
        owner.retire();
    }
    // A resolved ordinary pooled lease returns to its native pool. Transferred
    // owners and any uncertain/transaction lease are explicitly closed.
    let close = match owner {
        ConnectionOwner::Pooled(connection)
            if !uncertain && !state.retired && rollback.is_none() && settle.is_none() =>
        {
            drop(connection);
            Ok(())
        }
        owner @ (ConnectionOwner::Pooled(_) | ConnectionOwner::Transferred(_)) => {
            owner.close_fault_with(close_diagnostic).await
        }
    };
    CloseFailures {
        rollback,
        settle,
        close: close.err(),
    }
}

/// Roll back the requested frame and explicitly release a nested native savepoint after successful rollback.
async fn rollback_frame_with(
    connection: &mut TursoConnection,
    frame: usize,
    diagnostic: &mut Option<effect::PreparedPanicReservation>,
) -> std::ops::ControlFlow<CloseFault> {
    let result = rollback_fault_with(connection, diagnostic).await;
    // SQLx rollback-to-savepoint does not RELEASE; explicitly release its native frame.
    let outcome = if result.is_ok() && frame > 1 {
        use std::io::Write as _;
        /// Native release statement prefix for savepoints named by the driver.
        const PREFIX: &str = "RELEASE SAVEPOINT _sqlx_savepoint_";
        let mut bytes = [0u8; PREFIX.len() + usize::BITS as usize];
        let length = {
            let mut cursor = std::io::Cursor::new(&mut bytes[..]);
            write!(&mut cursor, "{PREFIX}{}", frame - 1)
                .ok()
                .and_then(|()| usize::try_from(cursor.position()).ok())
        };
        match length
            .and_then(|length| bytes.get(..length))
            .and_then(|bytes| std::str::from_utf8(bytes).ok())
        {
            Some(sql) => match std::panic::AssertUnwindSafe(async {
                connection.native_execute(sql, ()).await
            })
            .catch_unwind()
            .await
            {
                Ok(result) => result
                    .map(|_| ())
                    .map_err(|error| CloseFault::Sql(SqlError::Provider(error))),
                Err(panic) => Err(CloseFault::Defect(capture_panic(diagnostic, panic))),
            },
            None => Err(CloseFault::Sql(SqlError::Memory(
                MemoryError::InvalidLayout,
            ))),
        }
    } else {
        result
    };
    outcome.map_or_else(
        std::ops::ControlFlow::Break,
        std::ops::ControlFlow::Continue,
    )
}

/// Remove the connection owner and release its state lock before asynchronous disposal.
fn take_operation_owner(mut state: StateGuard) -> Option<ConnectionOwner> {
    state.owner.take()
}

/// Dispose of the taken connection using its pool or transferred ownership policy.
async fn finish_operation_owner(owner: Option<ConnectionOwner>) -> Option<SqlError> {
    match owner {
        Some(ConnectionOwner::Pooled(connection)) => finish_pool(connection).await.err(),
        Some(owner @ ConnectionOwner::Transferred(_)) => owner.close().await.err(),
        None => Some(SqlError::InactiveSession),
    }
}

/// One retained connection owner. Only transferred owners are closed by this kernel.
enum ConnectionOwner {
    /// An exclusive `SQLx` pool checkout.
    Pooled(
        /// The checked-out connection returned to its pool on drop.
        sqlx::pool::PoolConnection<Turso>,
    ),
    /// A transferred native `SQLx` connection, including retained sync owners.
    Transferred(
        /// The transferred owner that this kernel must close.
        TursoConnection,
    ),
}
impl ConnectionOwner {
    /// Borrow native access while the session state guard excludes all other calls.
    fn connection(&mut self) -> &mut TursoConnection {
        match self {
            Self::Pooled(connection) => connection,
            Self::Transferred(connection) => connection,
        }
    }
    /// Ensure an abandoned transaction transition cannot recycle the pooled connection.
    fn retire(&mut self) {
        if let Self::Pooled(connection) = self {
            connection.close_on_drop();
        }
    }
    /// Await native close after transaction state has resolved; transferred sync retention ends here.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    async fn close(self) -> Result<(), SqlError> {
        self.close_fault().await.map_err(CloseFault::into_sql)
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Close the connection and preserve a provider error separately from a caught panic.
    async fn close_fault(self) -> Result<(), CloseFault> {
        self.close_fault_with(&mut None).await
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Close the native owner, using the reserved diagnostic slot if disposal panics.
    async fn close_fault_with(
        self,
        diagnostic: &mut Option<effect::PreparedPanicReservation>,
    ) -> Result<(), CloseFault> {
        match std::panic::AssertUnwindSafe(async move {
            match self {
                Self::Pooled(connection) => connection.close().await.map_err(SqlError::Provider),
                Self::Transferred(connection) => {
                    connection.close().await.map_err(SqlError::Provider)
                }
            }
        })
        .catch_unwind()
        .await
        {
            Ok(result) => result.map_err(CloseFault::Sql),
            Err(panic) => Err(CloseFault::Defect(capture_panic(diagnostic, panic))),
        }
    }
}

/// Private transaction frame state checked under the same lock as native access.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    /// Lease acquired with no active transaction.
    Active,
    /// A native transaction/savepoint transition is in progress.
    Finishing,
    /// An acknowledged terminal close makes retained handles unusable.
    Closed,
    /// Provider acknowledgment cannot establish the durable result.
    Uncertain,
}
/// Connection and its state form one lock-protected authority; handles never check then reacquire.
struct SessionState {
    /// Connection owned until ordered cleanup takes it.
    owner: Option<ConnectionOwner>,
    /// Admission follows the actual connection until final retirement or reuse.
    quota: Option<AdmissionBundle<'static, 1>>,
    /// Current lifecycle state; publication occurs while access remains exclusive.
    phase: Phase,
    /// Current native transaction depth; parent handles cannot execute inside child frames.
    depth: usize,
    /// Unforgeable frame identities; a reused depth never revives an old handle.
    frames: FrameStorage,
    /// Monotonic identity source preventing stale session frames from regaining authority.
    generation: u64,
    /// Transaction leases require awaited close even after confirmed settlement.
    retired: bool,
}
impl Drop for SessionState {
    /// Retire the connection before releasing its quota, even if a destructor unwinds.
    fn drop(&mut self) {
        let owner = self.owner.take();
        let quota = self.quota.take();
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(|| drop(owner));
        failures.capture(|| drop(quota));
        failures.finish();
    }
}
impl SessionState {
    /// Validate the current frame while holding the connection's exclusive guard.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn connection(
        &mut self,
        frame: usize,
        identity: u64,
    ) -> Result<&mut TursoConnection, SqlError> {
        if self.phase != Phase::Active
            || self.depth != frame
            || !self.frames.matches(frame, identity)
        {
            return Err(SqlError::InactiveSession);
        }
        self.owner
            .as_mut()
            .map(ConnectionOwner::connection)
            .ok_or(SqlError::InactiveSession)
    }
}

// A frame generation is meaningful only within the owning SessionState.
/// Inline root and first transaction frame identities with heap overflow only for deeper savepoints.
struct OrdinaryFrames {
    /// Root session (index 0) and root transaction (index 1) identities kept inline.
    inline: [u64; 2],
    /// Active frame count across inline and overflow storage.
    len: usize,
    /// Nested savepoint frame identities beyond the inline entries.
    overflow: Vec<u64>,
}
impl OrdinaryFrames {
    /// Start with the root session frame (identity 0) without any heap allocation.
    const fn new_root() -> Self {
        Self {
            inline: [0, 0],
            len: 1,
            overflow: Vec::new(),
        }
    }
    /// Check whether the requested frame index matches the expected generation identity.
    fn matches(&self, frame: usize, identity: u64) -> bool {
        if frame >= self.len {
            return false;
        }
        let stored = if frame < self.inline.len() {
            self.inline.get(frame)
        } else {
            self.overflow.get(frame - self.inline.len())
        };
        stored == Some(&identity)
    }
    /// Reserve overflow space only when pushing past inline frame storage.
    fn preflight(&mut self) -> Result<(), MemoryError> {
        if self.len >= self.inline.len() {
            self.overflow
                .try_reserve(1)
                .map_err(|_| MemoryError::CollectionReservationFailed)?;
        }
        Ok(())
    }
    /// Publish a frame identity into inline storage or overflow.
    fn push(&mut self, generation: u64) {
        let index = self.len;
        self.len += 1;
        if let Some(slot) = self.inline.get_mut(index) {
            *slot = generation;
            return;
        }
        self.overflow.push(generation);
    }
    /// Remove the innermost frame identity.
    fn pop(&mut self) {
        if self.len == 0 {
            return;
        }
        if self.len > self.inline.len() {
            self.overflow.pop();
        }
        self.len -= 1;
    }
    /// Discard all frame identities when the session closes.
    fn clear(&mut self) {
        self.len = 0;
        self.overflow.clear();
    }
}
/// Transaction frame identities held in ordinary inline/overflow storage or a prepared fixed vector.
enum FrameStorage {
    /// Inline root/transaction frame identities with growable overflow for ordinary sessions.
    Ordinary(
        /// The stack of frame identities in ordinary inline-first backing.
        OrdinaryFrames,
    ),
    /// Fixed, allocator-backed frame identities for prepared sessions.
    Prepared(
        /// The stack of frame identities in admitted fixed backing.
        FixedVector<'static, u64>,
    ),
}
impl FrameStorage {
    /// Check that the requested frame still has the handle's observed identity.
    fn matches(&self, frame: usize, identity: u64) -> bool {
        match self {
            Self::Ordinary(frames) => frames.matches(frame, identity),
            Self::Prepared(frames) => frames.as_slice().get(frame) == Some(&identity),
        }
    }

    /// Ensure room for another frame and compute the next generation without publishing it.
    fn preflight(&mut self, generation: u64) -> Result<u64, MemoryError> {
        match self {
            Self::Ordinary(frames) => frames.preflight()?,
            Self::Prepared(frames) if frames.len() == frames.capacity() => {
                return Err(MemoryError::NoSlot);
            }
            Self::Prepared(_) => {}
        }
        generation.checked_add(1).ok_or(MemoryError::OwnerLimit)
    }

    /// Publish a frame identity into the previously checked storage.
    fn push(&mut self, generation: u64) -> Result<(), MemoryError> {
        match self {
            Self::Ordinary(frames) => {
                frames.push(generation);
                Ok(())
            }
            Self::Prepared(frames) => frames.push(generation).map_err(|_| MemoryError::NoSlot),
        }
    }

    /// Remove the last frame after its native transition completes.
    fn pop(&mut self) {
        match self {
            Self::Ordinary(frames) => frames.pop(),
            Self::Prepared(frames) => {
                frames.pop();
            }
        }
    }
    /// Discard all frame identities when the connection can no longer be accessed.
    fn clear(&mut self) {
        match self {
            Self::Ordinary(frames) => frames.clear(),
            Self::Prepared(frames) => frames.clear(),
        }
    }
}

/// Explicit concurrent session controls and frame authorities per session.
#[derive(Clone, Copy, Debug)]
pub struct PreparedSqlSessionCapacity {
    /// Simultaneous checked-out sessions.
    pub sessions: usize,
    /// Frame authorities per session, including the root session frame.
    pub frames_per_session: usize,
}
/// Actual region demand and separately allocated startup `Arc` payloads.
pub struct PreparedSqlSessionDemand {
    /// Region registry, controls and fixed frame vectors, excluding rounding/overhead.
    pub region_bytes: Bytes,
    /// Startup state `Arc` controls and their payload layout (`Arc` headers excluded).
    pub state_controls: usize,
    /// Startup state `Arc` payload layout.
    pub state_payload: std::alloc::Layout,
    /// Startup cancellation/busy `Arc` controls and their payload layout.
    pub busy_controls: usize,
    /// Startup busy `Arc` payload layout.
    pub busy_payload: std::alloc::Layout,
}
/// Shared cursor busy flag, deferred savepoint indicator, and lock-free callback loan accounting.
struct SessionSignals {
    /// Atomic exclusive-cursor ownership flag.
    busy: AtomicBool,
    /// Atomic indicator that a deferred savepoint transition must be settled.
    pending_savepoint: AtomicBool,
    /// Lock-free live callback loan accounting.
    loans: SessionLoans,
}
/// Independent rollback, settlement, and disposal faults retained in native close order.
pub(crate) struct CloseFailures {
    /// Optional failure from native rollback during close.
    pub(crate) rollback: Option<CloseFault>,
    /// Optional failure from settling native transaction state.
    pub(crate) settle: Option<CloseFault>,
    /// Optional failure from disposing native connection ownership.
    pub(crate) close: Option<CloseFault>,
}
/// Typed SQL failure or panic defect produced during native lifecycle cleanup.
pub(crate) enum CloseFault {
    /// Report a native or lifecycle failure through the SQL error channel.
    Sql(
        /// The typed native close or lifecycle error.
        SqlError,
    ),
    /// Preserve a panic captured during cleanup as a defect.
    Defect(
        /// The captured cleanup panic.
        effect::Defect,
    ),
}

/// Separately admitted diagnostics for one root transaction's native work.
pub(crate) struct TransactionPanicReservations {
    /// Separately admitted panic diagnostic for native cursor work.
    pub(crate) cursor: Option<effect::PreparedPanicReservation>,
    /// Separately admitted panic diagnostic for transaction begin.
    pub(crate) begin: Option<effect::PreparedPanicReservation>,
    /// Separately admitted panic diagnostic for commit or rollback transition.
    pub(crate) transition: Option<effect::PreparedPanicReservation>,
    /// Separately admitted panic diagnostic for close-time rollback.
    pub(crate) close_rollback: Option<effect::PreparedPanicReservation>,
    /// Separately admitted panic diagnostic for close-time settlement.
    pub(crate) close_settle: Option<effect::PreparedPanicReservation>,
    /// Separately admitted panic diagnostic for connection disposal.
    pub(crate) close_dispose: Option<effect::PreparedPanicReservation>,
}

/// Capture a native panic in the admitted diagnostic slot when available.
pub(crate) fn capture_panic(
    diagnostic: &mut Option<effect::PreparedPanicReservation>,
    payload: Box<dyn std::any::Any + Send>,
) -> effect::Defect {
    match diagnostic.take() {
        Some(reservation) => reservation.capture(payload),
        None => effect::Defect::from_panic(payload),
    }
}
impl CloseFault {
    /// Represent cleanup at a native SQL boundary while preserving a recoverable defect carrier.
    fn into_sql(self) -> SqlError {
        match self {
            Self::Sql(error) => error,
            Self::Defect(defect) => SqlError::NativeInvocation(Box::new(effect::Exit::Die(defect))),
        }
    }
    /// Restore the original SQL failure or defect at the Effect boundary.
    pub(crate) fn into_exit<A>(self) -> effect::Exit<A, SqlError> {
        match self {
            Self::Sql(error) => error.into_exit(),
            Self::Defect(defect) => effect::Exit::Die(defect),
        }
    }
}
impl From<SqlError> for CloseFault {
    /// Carry an expected SQL failure through the cleanup boundary.
    fn from(error: SqlError) -> Self {
        Self::Sql(error)
    }
}
/// Commit failure distinguishing typed provider errors from defects with uncertain durability.
pub(crate) enum CommitFault {
    /// Report a typed SQL commit failure.
    Sql(
        /// The typed failure returned by the native commit operation.
        SqlError,
    ),
    /// Preserve a caught panic and the certainty of the native commit acknowledgment.
    Defect {
        /// Caught native panic preserved as an effect defect.
        defect: effect::Defect,
        /// Whether commit may have become durable before the panic was acknowledged.
        durable: bool,
    },
}
impl From<SqlError> for CommitFault {
    /// Carry an expected SQL failure through the commit boundary.
    fn from(error: SqlError) -> Self {
        Self::Sql(error)
    }
}
impl CommitFault {
    /// Retain a defect's uncertain durability as a separate finalization failure when appropriate.
    pub(crate) fn into_exit<A>(self) -> effect::Exit<A, SqlError> {
        match self {
            Self::Sql(error) => error.into_exit(),
            Self::Defect {
                defect,
                durable: false,
            } => effect::Exit::Die(defect),
            Self::Defect {
                defect,
                durable: true,
            } => effect::Exit::FinalizationFailed(effect::Finalization {
                primary: effect::PrimaryOutcome::Defected(defect),
                first: effect::CleanupFailure::ReleaseFailure(SqlError::CommitOutcomeUnknown(
                    sqlx::Error::Protocol("native commit panicked before acknowledgment".into()),
                )),
                rest: effect::CleanupFailures::default(),
            }),
        }
    }
    /// Narrow the commit outcome to a native SQL error without losing its outer Effect channels.
    fn into_sql(self) -> SqlError {
        match self {
            Self::Sql(error) => error,
            fault @ Self::Defect { .. } => SqlError::NativeInvocation(Box::new(fault.into_exit())),
        }
    }
}
/// Lock-free live callback loan count used to prevent premature prepared session control reuse.
struct SessionLoans {
    /// Live callback loans preventing prepared control reuse.
    count: AtomicUsize,
}
impl SessionLoans {
    /// Upper bound aligned with `Arc` strong-owner saturation.
    const MAX: usize = isize::MAX.cast_unsigned();
    /// Initialize a lock-free loan counter.
    const fn new(count: usize) -> Self {
        Self {
            count: AtomicUsize::new(count),
        }
    }
    /// Reset the loan count while holding exclusive ownership of an idle slot.
    fn reset(&self) {
        self.count.store(0, Ordering::Release);
    }
    /// Record one live loan when an existing owner already retains the state `Arc`.
    fn increment(&self) {
        self.count.fetch_add(1, Ordering::Relaxed);
    }
    /// Fallibly record one live loan without acquiring any lock.
    fn try_increment(&self) -> Result<(), MemoryError> {
        if self.count.fetch_add(1, Ordering::Relaxed) >= Self::MAX {
            self.count.fetch_sub(1, Ordering::Relaxed);
            return Err(MemoryError::OwnerLimit);
        }
        Ok(())
    }
    /// Release one live loan and report whether it was the last live loan.
    fn decrement_is_last(&self) -> bool {
        self.count.fetch_sub(1, Ordering::AcqRel) == 1
    }
}
/// Coalesced ordinary session state and cursor busy flag sharing one `Arc` allocation.
struct OrdinarySession {
    /// Lock-protected connection ownership and lifecycle state.
    state: Mutex<SessionState>,
    /// Atomic exclusive-cursor ownership flag checked before locking `state`.
    busy: AtomicBool,
}
/// Owned lock guard borrowing `Mutex<SessionState>` from its retained `Arc<OrdinarySession>`.
struct OrdinaryStateGuard {
    // Declared first so the lock guard drops before `owner` can release the `Arc`.
    /// Exclusive lock guard borrowing `owner.state`.
    guard: MutexGuard<'static, SessionState>,
    /// Retained session owner keeping the heap-allocated mutex pinned and live.
    owner: Arc<OrdinarySession>,
}
impl OrdinaryStateGuard {
    /// Acquire the ordinary session's mutex while retaining its `Arc` owner.
    async fn lock(owner: Arc<OrdinarySession>) -> Self {
        let future = {
            // SAFETY: `owner` keeps the heap-allocated `OrdinarySession` pinned at a
            // stable address across the await and inside `Self` (where `guard` is
            // declared before `owner` so `guard` drops first).
            let state: &'static Mutex<SessionState> = unsafe { &(*Arc::as_ptr(&owner)).state };
            state.lock()
        };
        let guard = future.await;
        Self { guard, owner }
    }
    /// Borrow the coalesced cursor-busy flag while the lock guard is held.
    fn busy(&self) -> &AtomicBool {
        &self.owner.busy
    }
}
/// Owned exclusive state guard unified across ordinary coalesced sessions and prepared controls.
enum StateGuard {
    /// Owned guard on a single-allocation ordinary session.
    Ordinary(
        /// Lock guard and retained ordinary session owner.
        OrdinaryStateGuard,
    ),
    /// Owned guard on a prepared session control together with its shared signals.
    Prepared {
        /// Owned lock guard on the prepared session state.
        guard: OwnedMutexGuard<SessionState>,
        /// Shared prepared session signals carrying cursor busy state.
        signals: Arc<SessionSignals>,
    },
}
impl StateGuard {
    /// Borrow the cursor-busy flag associated with this locked session.
    fn busy(&self) -> &AtomicBool {
        match self {
            Self::Ordinary(guard) => guard.busy(),
            Self::Prepared { signals, .. } => &signals.busy,
        }
    }
}
impl Deref for StateGuard {
    type Target = SessionState;
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(guard) => &guard.guard,
            Self::Prepared { guard, .. } => guard,
        }
    }
}
impl DerefMut for StateGuard {
    fn deref_mut(&mut self) -> &mut Self::Target {
        match self {
            Self::Ordinary(guard) => &mut guard.guard,
            Self::Prepared { guard, .. } => guard,
        }
    }
}
#[derive(Clone)]
/// Shared ownership of session state and cursor-busy flag for ordinary or prepared sessions.
enum SessionAuthority {
    /// Single coalesced `Arc` owning both session state and cursor-busy flag.
    Ordinary(
        /// Shared ordinary session owner.
        Arc<OrdinarySession>,
    ),
    /// Prepared session state and signals separately retained by the pool.
    Prepared {
        /// Shared lock-protected connection ownership and lifecycle state.
        state: Arc<Mutex<SessionState>>,
        /// Shared busy, pending-savepoint, and callback loan signals.
        signals: Arc<SessionSignals>,
    },
}
impl SessionAuthority {
    /// Borrow the lock-protected session state.
    fn state(&self) -> &Mutex<SessionState> {
        match self {
            Self::Ordinary(owner) => &owner.state,
            Self::Prepared { state, .. } => state,
        }
    }
    /// Borrow the atomic cursor-busy rejection flag.
    fn busy(&self) -> &AtomicBool {
        match self {
            Self::Ordinary(owner) => &owner.busy,
            Self::Prepared { signals, .. } => &signals.busy,
        }
    }
    /// Acquire an owned lock guard retaining this session's authority and busy flag.
    async fn lock_owned(&self) -> StateGuard {
        match self {
            Self::Ordinary(owner) => {
                StateGuard::Ordinary(OrdinaryStateGuard::lock(Arc::clone(owner)).await)
            }
            Self::Prepared { state, signals } => StateGuard::Prepared {
                guard: Arc::clone(state).lock_owned().await,
                signals: Arc::clone(signals),
            },
        }
    }
    /// Check whether a prepared loan's state `Arc` matches this session authority.
    fn matches_prepared_state(&self, other: &Arc<Mutex<SessionState>>) -> bool {
        match self {
            Self::Ordinary(_) => false,
            Self::Prepared { state, .. } => Arc::ptr_eq(state, other),
        }
    }
}
/// Reusable prepared session state and signals retained together in the registry.
struct SessionControl {
    /// Shared lock-protected connection ownership and lifecycle state.
    state: Arc<Mutex<SessionState>>,
    /// Shared busy, pending-savepoint, and callback loan signals.
    signals: Arc<SessionSignals>,
}
/// Per-slot nonblocking exclusive cell avoiding a global registry mutex on checkout.
struct SessionSlot {
    /// Nonblocking claim flag serializing checkout inspection of this slot.
    locked: AtomicBool,
    /// Reusable session control inspected and updated only while `locked` is held.
    control: UnsafeCell<SessionControl>,
}
// SAFETY: `try_lock` serializes every `&mut SessionControl` borrow via acquire/release
// on `locked`, and `SessionControl` itself is `Send`.
unsafe impl Sync for SessionSlot {}
impl SessionSlot {
    /// Wrap one prepared session control in an unlocked per-slot cell.
    const fn new(control: SessionControl) -> Self {
        Self {
            locked: AtomicBool::new(false),
            control: UnsafeCell::new(control),
        }
    }
    /// Claim exclusive inspection access to this slot without blocking.
    fn try_lock(&self) -> Option<SessionSlotGuard<'_>> {
        if self.locked.load(Ordering::Relaxed) {
            return None;
        }
        self.locked
            .compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed)
            .ok()
            .map(|_| SessionSlotGuard { slot: self })
    }
}
/// Exclusive nonblocking guard on one `SessionSlot`, released on drop.
struct SessionSlotGuard<'a> {
    /// Claimed session slot whose lock is released when this guard drops.
    slot: &'a SessionSlot,
}
impl Deref for SessionSlotGuard<'_> {
    type Target = SessionControl;
    fn deref(&self) -> &Self::Target {
        // SAFETY: `SessionSlotGuard` holds exclusive access via `slot.locked`.
        unsafe { &*self.slot.control.get() }
    }
}
impl DerefMut for SessionSlotGuard<'_> {
    fn deref_mut(&mut self) -> &mut Self::Target {
        // SAFETY: `SessionSlotGuard` holds exclusive access via `slot.locked`.
        unsafe { &mut *self.slot.control.get() }
    }
}
impl Drop for SessionSlotGuard<'_> {
    fn drop(&mut self) {
        self.slot.locked.store(false, Ordering::Release);
    }
}
/// Fixed control registry scanned with a rotating cursor for an idle prepared session slot.
struct SessionRegistry {
    /// Immutable fixed vector of independently claimable session slots.
    slots: FixedVector<'static, SessionSlot>,
    /// Rotating start index spreading concurrent checkouts across slots.
    cursor: AtomicUsize,
}
/// Region-backed registry of startup native session controls.
pub struct PreparedSqlSessionPool {
    /// Retained fixed session-control registry.
    registry: SharedSlot<'static, SessionRegistry>,
    /// Optional slot admission coupled to prepared session checkout.
    admission: Option<Admission<'static, 1>>,
    /// Optional prepared cleanup authority retained for session retirement.
    cleanup: Option<Arc<effect::PreparedCleanupConfig<SqlError>>>,
}
impl PreparedSqlSessionCapacity {
    /// Report actual storage; caller's outer `Arc` and allocator overhead are separate.
    ///
    /// # Errors
    /// Returns a memory error if the session control or frame storage layout overflows.
    pub fn demand(self) -> Result<PreparedSqlSessionDemand, MemoryError> {
        let controls = std::alloc::Layout::array::<SessionSlot>(self.sessions)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let frames = std::alloc::Layout::array::<u64>(self.frames_per_session)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let region_bytes = SlotPool::<SessionRegistry>::storage_bytes(1)?
            .checked_add(Bytes::new(controls.size()))?
            .checked_add(Bytes::new(frames.size()).checked_mul(self.sessions)?)?;
        Ok(PreparedSqlSessionDemand {
            region_bytes,
            state_controls: self.sessions,
            state_payload: std::alloc::Layout::new::<Mutex<SessionState>>(),
            busy_controls: self.sessions,
            busy_payload: std::alloc::Layout::new::<SessionSignals>(),
        })
    }
}
/// Exclusive prepared control checkout before a native connection is published into it.
struct SessionCheckout {
    /// Shared lock-protected connection ownership and lifecycle state.
    state: Arc<Mutex<SessionState>>,
    /// Shared busy, pending-savepoint, and callback loan signals.
    signals: Arc<SessionSignals>,
    /// Unforgeable generation identity validating the current frame or control checkout.
    identity: u64,
    /// Admission charges retained until the actual connection/session retires.
    quota: Option<AdmissionBundle<'static, 1>>,
}
/// Actual prepared session control tied to its selected `SQLx` pool. `open`
/// acquires a native connection; `SQLx` and VM memory remain outside this bound.
#[must_use = "the reserved session control is released if dropped unopened"]
pub struct PreparedSqlSessionReservation {
    /// Exclusive prepared session control not yet published with its connection.
    checkout: SessionCheckout,
    /// Retained native pool authority used for session acquisition.
    pool: ConnectionPool,
    /// Optional prepared native row backing selected for this session.
    rows_pool: Option<NativeRows>,
    /// Optional prepared cleanup authority retained for session retirement.
    cleanup: Option<Arc<effect::PreparedCleanupConfig<SqlError>>>,
    /// Optional prepared panic capture authority used during native lifecycle calls.
    prepared_panic_diagnostics: Option<Arc<effect::PreparedPanicPool>>,
}
impl PreparedSqlSessionReservation {
    /// Acquire a native connection from the retained pool and publish its session.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns the native pool acquisition error.
    pub async fn open(self) -> Result<NativeSession, SqlError> {
        let connection = self.pool.acquire().await?;
        Ok(self.open_acquired(connection).await)
    }
    /// Publish an already-acquired connection into this reserved session control.
    pub(crate) async fn open_acquired(
        self,
        connection: sqlx::pool::PoolConnection<Turso>,
    ) -> NativeSession {
        let Self {
            checkout,
            rows_pool,
            cleanup,
            prepared_panic_diagnostics,
            ..
        } = self;
        let mut session = checkout.publish(ConnectionOwner::Pooled(connection)).await;
        session.rows_pool = rows_pool;
        session.cleanup = cleanup;
        session.prepared_panic_diagnostics = prepared_panic_diagnostics;
        session
    }
}
/// The callback's loan is acquired before transferring a one-use input.
pub(crate) struct PreparedSqlCallbackSessionReservation {
    /// Callback loan admitted before the one-use input transfers.
    callback: SessionLoan,
    /// Session ownership retained by the active operation or callback.
    session: PreparedSqlSessionReservation,
}
impl PreparedSqlCallbackSessionReservation {
    /// Publish the connection and transfer the previously retained callback loan to the caller.
    pub(crate) async fn open_acquired(
        self,
        connection: sqlx::pool::PoolConnection<Turso>,
    ) -> (NativeSession, SessionLoan) {
        let Self { callback, session } = self;
        (session.open_acquired(connection).await, callback)
    }
}
// Each loan owns the actual state Arc. Borrowed state guards require a live
// NativeSession; owned cursor guards are dropped before their cursor loan.
/// Callback lifetime lease keeping a prepared session control unavailable for reuse.
pub(crate) struct SessionLoan {
    /// Shared lock-protected connection ownership and lifecycle state.
    state: std::mem::ManuallyDrop<Arc<Mutex<SessionState>>>,
    /// Shared busy, pending-savepoint, and callback loan signals.
    signals: Arc<SessionSignals>,
}
/// Holds the prepared session alive until the reserved transition is redeemed.
pub(crate) struct SavepointReservation {
    /// Optional callback lifetime loan preventing premature session-control reuse.
    loan: Option<SessionLoan>,
    /// Transaction/savepoint depth associated with this session handle.
    frame: usize,
    /// Unforgeable generation identity validating the current frame or control checkout.
    identity: u64,
}
impl SavepointReservation {
    /// Validate the reservation against the current frame generation and exact session control.
    fn matches(&self, session: &NativeSession, state: &SessionState) -> bool {
        self.frame == session.frame
            && state.frames.matches(self.frame, self.identity)
            && self
                .loan
                .as_ref()
                .is_some_and(|loan| session.authority.matches_prepared_state(&loan.state))
    }

    /// Release the pending-savepoint signal without releasing the session loan.
    fn clear_pending(&self) {
        if let Some(loan) = &self.loan {
            loan.signals
                .pending_savepoint
                .store(false, Ordering::Release);
        }
    }

    /// Clear transition exclusion and take the retained loan for the admitted child frame.
    fn redeem(mut self) -> Option<SessionLoan> {
        self.clear_pending();
        self.loan.take()
    }
}
impl Drop for SavepointReservation {
    /// Clear the pending signal when an unused reservation is abandoned.
    fn drop(&mut self) {
        self.clear_pending();
    }
}
impl SessionLoan {
    /// Attempt to retain another loan lock-free.
    fn try_clone_prepared(&self) -> Result<Self, MemoryError> {
        Self::try_new(&self.state, &self.signals)
    }
    /// Retain state and signals while recording one live loan atomically.
    fn try_new(
        state: &Arc<Mutex<SessionState>>,
        signals: &Arc<SessionSignals>,
    ) -> Result<Self, MemoryError> {
        let state = Arc::clone(state);
        let signals = Arc::clone(signals);
        signals.loans.try_increment()?;
        Ok(Self {
            state: std::mem::ManuallyDrop::new(state),
            signals,
        })
    }
    /// Record an ordinary loan while retaining the supplied state and signal owners.
    fn new(state: Arc<Mutex<SessionState>>, signals: Arc<SessionSignals>) -> Self {
        // Each loan already owns an Arc; Arc's strong-owner limit is reached first.
        signals.loans.increment();
        Self {
            state: std::mem::ManuallyDrop::new(state),
            signals,
        }
    }
}
impl Clone for SessionLoan {
    /// Retain another counted loan on the same prepared control.
    fn clone(&self) -> Self {
        Self::new(Arc::clone(&self.state), self.signals.clone())
    }
}
impl Drop for SessionLoan {
    /// Retire the loan and defer final control reuse or disposal while native access is busy.
    fn drop(&mut self) {
        // Declared first so unwind drops the physical state before quota.
        let quota;
        // SAFETY: every SessionLoan initializes this mandatory Arc once and
        // only Drop takes it. ManuallyDrop prevents automatic second release.
        let state_arc = unsafe { std::mem::ManuallyDrop::take(&mut self.state) };
        if !self.signals.loans.decrement_is_last() {
            // Another loan owns state, so this cannot destroy its contents.
            drop(state_arc);
            return;
        }
        // An owned guard retains its Arc. On refusal owner and quota stay
        // together until it retires or an exclusive registry checkout resets it.
        let retired = state_arc.try_lock().ok().map(|mut state| {
            state.phase = Phase::Closed;
            state.depth = 0;
            state.frames.clear();
            (state.owner.take(), state.quota.take())
        });
        let Some((owner, selected_quota)) = retired else {
            drop(state_arc);
            return;
        };
        quota = selected_quota;
        // Keep state alive through actual native owner destruction.
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(|| drop(owner));
        failures.capture(|| drop(state_arc));
        failures.capture(|| drop(quota));
        failures.finish();
    }
}
impl SessionCheckout {
    /// Publish the checked-out connection, quota and active state before exposing the first session handle.
    async fn publish(mut self, owner: ConnectionOwner) -> NativeSession {
        {
            let mut state = self.state.lock().await;
            state.owner = Some(owner);
            state.quota = self.quota.take();
            state.phase = Phase::Active;
        }
        let loan = SessionLoan::new(self.state.clone(), self.signals.clone());
        NativeSession {
            authority: SessionAuthority::Prepared {
                state: self.state,
                signals: self.signals,
            },
            frame: 0,
            identity: self.identity,
            rows_pool: None,
            cleanup: None,
            prepared_panic_diagnostics: None,
            loan: Some(loan),
        }
    }
}
impl PreparedSqlSessionPool {
    /// Prepare region backing and the existing native `Arc` controls once at startup.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare the requested controls and transaction frame storage.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedSqlSessionCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = capacity.demand()?;
        let mut controls = FixedVector::prepare(memory.allocator(region)?, capacity.sessions)?;
        for _ in 0..capacity.sessions {
            let frames =
                FixedVector::prepare(memory.allocator(region)?, capacity.frames_per_session)?;
            let slot = SessionSlot::new(SessionControl {
                state: Arc::new(Mutex::new(SessionState {
                    owner: None,
                    quota: None,
                    phase: Phase::Closed,
                    depth: 0,
                    frames: FrameStorage::Prepared(frames),
                    generation: 0,
                    retired: false,
                })),
                signals: Arc::new(SessionSignals {
                    busy: AtomicBool::new(false),
                    pending_savepoint: AtomicBool::new(false),
                    loans: SessionLoans::new(0),
                }),
            });
            if controls.push(slot).is_err() {
                return Err(MemoryError::NoSlot);
            }
        }
        let mut controls = Some(controls);
        let pool = memory.slots(region, 1, |_| {
            Ok(SessionRegistry {
                slots: controls.take().ok_or(MemoryError::NoSlot)?,
                cursor: AtomicUsize::new(0),
            })
        })?;
        Ok(Self {
            registry: pool.checkout()?.share(),
            admission: None,
            cleanup: None,
        })
    }
    /// Couple each checked-out session control to one work slot in `admission`.
    /// Native connections and their allocations are separate from this charge.
    ///
    /// # Errors
    /// Returns `MemoryError::UnsupportedRunContract` unless the admission resource uses slot units.
    pub fn with_admission(mut self, admission: Admission<'static, 1>) -> Result<Self, MemoryError> {
        crate::prepared_rows::validate_slot_admission(&admission)?;
        self.admission = Some(admission);
        Ok(self)
    }
    /// Select prepared cleanup backing for root and nested transaction and atomic SQL operations.
    #[must_use]
    pub fn with_cleanup(mut self, cleanup: Arc<effect::PreparedCleanupConfig<SqlError>>) -> Self {
        self.cleanup = Some(cleanup);
        self
    }
    /// Find an idle reusable control with per-slot atomic claiming and advance its generation before handing it out.
    fn checkout(&self) -> Result<SessionCheckout, MemoryError> {
        let slots = self.registry.slots.as_slice();
        if slots.is_empty() {
            return Err(MemoryError::NoSlot);
        }
        let start = self.registry.cursor.fetch_add(1, Ordering::Relaxed) % slots.len();
        let (head, tail) = slots.split_at_checked(start).unwrap_or((&[], slots));
        let mut found = None;
        let mut exhausted = false;
        let mut busy = false;
        for slot in tail.iter().chain(head) {
            let Some(mut control) = slot.try_lock() else {
                busy = true;
                continue;
            };
            let Some(unique) = Arc::get_mut(&mut control.state) else {
                continue;
            };
            let state = unique.get_mut();
            let FrameStorage::Prepared(frames) = &mut state.frames else {
                continue;
            };
            if frames.capacity() == 0 {
                continue;
            }
            let Some(generation) = state.generation.checked_add(1) else {
                exhausted = true;
                continue;
            };
            frames.clear();
            if frames.push(generation).is_err() {
                continue;
            }
            state.generation = generation;
            let old_owner = state.owner.take();
            let old_quota = state.quota.take();
            state.phase = Phase::Closed;
            state.depth = 0;
            state.retired = false;
            control.signals.busy.store(false, Ordering::Release);
            control
                .signals
                .pending_savepoint
                .store(false, Ordering::Release);
            control.signals.loans.reset();
            found = Some((
                SessionCheckout {
                    state: control.state.clone(),
                    signals: control.signals.clone(),
                    identity: generation,
                    quota: None,
                },
                old_owner,
                old_quota,
            ));
            break;
        }
        let (mut checkout, old_owner, old_quota) = found.ok_or(if exhausted {
            MemoryError::OwnerLimit
        } else if busy {
            MemoryError::Busy
        } else {
            MemoryError::NoSlot
        })?;
        // An abandoned former session may still have a native owner. Retire it
        // after excluding old aliases and after releasing the per-slot gate.
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(|| drop(old_owner));
        failures.capture(|| drop(old_quota));
        failures.finish();
        if let Some(admission) = &self.admission {
            checkout.quota = Some(admission.reserve([1], [0])?);
        }
        Ok(checkout)
    }
}

/// Shared handle to one exclusive session. Sharing a handle does not duplicate transaction authority.
#[derive(Clone)]
#[must_use]
pub struct NativeSession {
    /// Locked state and cursor-busy rejection flag retained by the session and active cursors.
    authority: SessionAuthority,
    /// Frame this handle is authorized to access.
    frame: usize,
    /// Session-local generation of the frame, invalidated when it settles.
    identity: u64,
    /// Optional prepared native row backing selected for this session.
    rows_pool: Option<NativeRows>,
    /// Optional prepared cleanup authority retained for session retirement.
    cleanup: Option<Arc<effect::PreparedCleanupConfig<SqlError>>>,
    /// Optional prepared panic capture authority used during native lifecycle calls.
    prepared_panic_diagnostics: Option<Arc<effect::PreparedPanicPool>>,
    /// Last field retires prepared authority after the handle's other owners.
    loan: Option<SessionLoan>,
}
impl NativeSession {
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Reject native access while a prepared savepoint transition is pending.
    fn check_pending(&self) -> Result<(), SqlError> {
        if self
            .loan
            .as_ref()
            .is_some_and(|loan| loan.signals.pending_savepoint.load(Ordering::Acquire))
        {
            Err(SqlError::Memory(MemoryError::Busy))
        } else {
            Ok(())
        }
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Try to reserve a prepared savepoint transition without waiting on state access.
    pub(crate) fn reserve_savepoint(&self) -> Result<Option<SavepointReservation>, SqlError> {
        if self.loan.is_none() {
            return Ok(None);
        }
        self.check_cursor()?;
        let mut state = self
            .authority
            .state()
            .try_lock()
            .map_err(|_| SqlError::Memory(MemoryError::Busy))?;
        self.reserve_savepoint_locked(&mut state)
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Wait for the prepared session-state guard before reserving a savepoint transition.
    pub(crate) async fn reserve_savepoint_wait(
        &self,
    ) -> Result<Option<SavepointReservation>, SqlError> {
        if self.loan.is_none() {
            return Ok(None);
        }
        self.check_cursor()?;
        let mut state = self.authority.state().lock().await;
        self.reserve_savepoint_locked(&mut state)
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Validate frame authority under the guard and reserve the next savepoint before publishing exclusion.
    fn reserve_savepoint_locked(
        &self,
        state: &mut SessionState,
    ) -> Result<Option<SavepointReservation>, SqlError> {
        let Some(loan) = &self.loan else {
            return Ok(None);
        };
        state.connection(self.frame, self.identity)?;
        if self.frame == 0 {
            return Err(SqlError::InactiveSession);
        }
        state
            .frames
            .preflight(state.generation)
            .map_err(SqlError::Memory)?;
        if loan.signals.pending_savepoint.swap(true, Ordering::AcqRel) {
            return Err(SqlError::Memory(MemoryError::Busy));
        }
        match loan.try_clone_prepared() {
            Ok(loan) => Ok(Some(SavepointReservation {
                loan: Some(loan),
                frame: self.frame,
                identity: self.identity,
            })),
            Err(error) => {
                loan.signals
                    .pending_savepoint
                    .store(false, Ordering::Release);
                Err(SqlError::Memory(error))
            }
        }
    }
    /// A cursor callback cannot wait for its own retained exclusive guard.
    /// The flag only rejects busy work; it never grants access. Frame/lifecycle
    /// checks still happen together with the native mutable borrow under the lock.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn check_cursor(&self) -> Result<(), SqlError> {
        if self.authority.busy().load(Ordering::Acquire) {
            Err(SqlError::InactiveSession)
        } else {
            Ok(())
        }
    }
    /// Establish private state for a transferred/acquired owner with one coalesced `Arc` and inline root frame.
    fn new(owner: ConnectionOwner) -> Self {
        Self {
            authority: SessionAuthority::Ordinary(Arc::new(OrdinarySession {
                state: Mutex::new(SessionState {
                    owner: Some(owner),
                    quota: None,
                    phase: Phase::Active,
                    depth: 0,
                    frames: FrameStorage::Ordinary(OrdinaryFrames::new_root()),
                    generation: 0,
                    retired: false,
                }),
                busy: AtomicBool::new(false),
            })),
            frame: 0,
            identity: 0,
            rows_pool: None,
            cleanup: None,
            prepared_panic_diagnostics: None,
            loan: None,
        }
    }
    /// Transfer an already owned `SQLx` connection, preserving the driver's native/sync adoption behavior.
    pub fn adopt(connection: TursoConnection) -> Self {
        Self::new(ConnectionOwner::Transferred(connection))
    }
    /// Run a lifetime-bound callback under exclusive access. Borrowed values cannot outlive the callback.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns an inactive/busy session error, the callback error, or a captured native invocation defect.
    pub async fn with_native<A: Send, F>(&self, body: F) -> Result<A, SqlError>
    where
        F: for<'a> FnOnce(&'a mut TursoConnection) -> NativeFuture<'a, A> + Send,
    {
        self.check_cursor()?;
        let mut state = self.authority.state().lock().await;
        state.connection(self.frame, self.identity)?;
        self.check_pending()?;
        state
            .owner
            .as_mut()
            .ok_or(SqlError::InactiveSession)?
            .retire();
        state.retired = true;
        let result = std::panic::AssertUnwindSafe(async {
            body(state.connection(self.frame, self.identity)?).await
        })
        .catch_unwind()
        .await;
        let outcome = match result {
            Ok(result) => result,
            Err(panic) => {
                state.phase = Phase::Uncertain;
                Err(SqlError::NativeInvocation(Box::new(effect::Exit::Die(
                    effect::Defect::from_panic(panic),
                ))))
            }
        };
        drop(state);
        outcome
    }
    /// Move one statement and its bindings into `SQLx` execution, retaining affected-row metadata.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a session state, pending operation, or native execution error.
    pub async fn execute(&self, statement: SqlStatement) -> Result<TursoQueryResult, SqlError> {
        self.check_cursor()?;
        let mut state = self.authority.state().lock().await;
        state.connection(self.frame, self.identity)?;
        self.check_pending()?;
        let (text, arguments, _statement_retention) = statement.into_retained_parts();
        sqlx::query_with(AssertSqlSafe(text), arguments)
            .execute(state.connection(self.frame, self.identity)?)
            .await
            .map_err(Into::into)
    }
    /// Buffer native owned rows. Decode failure remains separate from empty result sets.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a session, native query, row storage reservation, or cleanup error.
    pub async fn query(&self, statement: SqlStatement) -> Result<Vec<TursoRow>, SqlError> {
        self.read_query_rows(
            statement,
            Vec::<TursoRow>::new,
            |rows: &mut Vec<TursoRow>, row| {
                rows.try_reserve(1)
                    .map_err(|_| MemoryError::CollectionReservationFailed)?;
                rows.push(row);
                Ok(())
            },
        )
        .await
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Drain the native row sequence under the session lock, distinguishing retention refusal from a later native failure.
    pub(crate) async fn read_query_rows<B: Send>(
        &self,
        statement: SqlStatement,
        initialize: impl FnOnce() -> B + Send,
        mut retain: impl FnMut(&mut B, TursoRow) -> Result<(), MemoryError> + Send,
    ) -> Result<B, SqlError> {
        self.check_cursor()?;
        let mut state = self.authority.state().lock().await;
        state.connection(self.frame, self.identity)?;
        self.check_pending()?;
        let (text, arguments, _statement_retention) = statement.into_retained_parts();
        // The incremental cursor avoids an eager batch Vec and accepts None; SQLx's
        // query helpers turn even an empty argument collection into Some.
        let mut source = state
            .connection(self.frame, self.identity)?
            .owned_incremental_cursor(
                AssertSqlSafe(text).into_sql_str(),
                if arguments.len() == 0 {
                    None
                } else {
                    Some(arguments)
                },
            )
            .await?;
        let mut rows = Ok(initialize());
        while let Some(item) = source.try_next().await? {
            if let either::Either::Right(row) = item
                && let Ok(buffer) = &mut rows
                && let Err(error) = retain(buffer, row)
            {
                // Drop staged rows, then drain so a later native error stays primary.
                rows = Err(error);
            }
        }
        rows.map_err(SqlError::Memory)
    }
    /// Fetch exactly the first optional row without buffering subsequent rows.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a session state, pending operation, or native query error.
    pub async fn first(&self, statement: SqlStatement) -> Result<Option<TursoRow>, SqlError> {
        self.check_cursor()?;
        let mut state = self.authority.state().lock().await;
        state.connection(self.frame, self.identity)?;
        self.check_pending()?;
        let (text, arguments, _statement_retention) = statement.into_retained_parts();
        sqlx::query_with(AssertSqlSafe(text), arguments)
            .fetch_optional(state.connection(self.frame, self.identity)?)
            .await
            .map_err(Into::into)
    }
    /// Retain this session's exclusive lease through provider cursor consumption.
    /// Unbound multi-command SQL completes as a native batch before yielding its first item.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a session state, pending operation, prepared row reservation, loan retention, or native cursor setup error.
    pub async fn cursor(&self, statement: SqlStatement) -> Result<NativeCursor, SqlError> {
        self.check_cursor()?;
        let loan;
        let mut state = self.authority.lock_owned().await;
        state.connection(self.frame, self.identity)?;
        self.check_pending()?;
        loan = self.try_loan().map_err(SqlError::Memory)?;
        let (text, arguments, statement_retention) = statement.into_retained_parts();
        let items = state
            .connection(self.frame, self.identity)?
            .owned_cursor(
                AssertSqlSafe(text).into_sql_str(),
                if arguments.len() == 0 {
                    None
                } else {
                    Some(arguments)
                },
            )
            .await?;
        state.busy().store(true, Ordering::Release);
        Ok(NativeCursor {
            items: CursorItems::Ordinary(items),
            _row_lane: None,
            _statement_retention: statement_retention,
            state,
            _loan: loan,
        })
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Reserve cursor backing selected by this session without starting native execution.
    pub(crate) fn reserve_optional_rows(&self) -> Result<Option<ReservedNativeRows>, SqlError> {
        self.rows_pool.as_ref().map(NativeRows::reserve).transpose()
    }
    /// Reserve a cleanup failure tail from this session's prepared cleanup policy.
    pub(crate) fn reserve_optional_cleanup(
        &self,
    ) -> Result<Option<effect::CleanupFailures<SqlError>>, MemoryError> {
        self.cleanup
            .as_ref()
            .map(|cleanup| cleanup.reserve_failures())
            .transpose()
    }
    /// Borrow the panic capture policy retained by this session.
    pub(crate) fn prepared_panic_diagnostics(&self) -> Option<&effect::PreparedPanicPool> {
        self.prepared_panic_diagnostics.as_deref()
    }

    /// Report whether the session keeps a prepared control loan.
    pub(crate) const fn is_prepared(&self) -> bool {
        self.loan.is_some()
    }

    /// Attempt to retain another prepared loan, or return no loan for an ordinary session.
    fn try_loan(&self) -> Result<Option<SessionLoan>, MemoryError> {
        self.loan
            .as_ref()
            .map(SessionLoan::try_clone_prepared)
            .transpose()
    }

    /// Clone the session capability only after acquiring any required prepared loan.
    pub(crate) fn try_clone_prepared(&self) -> Result<Self, MemoryError> {
        let loan = self.try_loan()?;
        Ok(self.with_loan(loan))
    }

    /// Copy the session identity and shared policies while installing the supplied loan.
    fn with_loan(&self, loan: Option<SessionLoan>) -> Self {
        Self {
            authority: self.authority.clone(),
            frame: self.frame,
            identity: self.identity,
            rows_pool: self.rows_pool.clone(),
            cleanup: self.cleanup.clone(),
            prepared_panic_diagnostics: self.prepared_panic_diagnostics.clone(),
            loan,
        }
    }

    /// Transfer the parent loan to a body that executes with the admitted child frame's authority.
    pub(crate) const fn into_savepoint_body(mut self, nested: &Self) -> Self {
        // The owning runner derived nested from this session. Transfer its
        // existing parent loan with the newly admitted child's authority.
        self.frame = nested.frame;
        self.identity = nested.identity;
        self
    }

    /// Give the transaction body its already-admitted callback loan.
    pub(crate) fn transaction_body(&self, callback: SessionLoan) -> Self {
        self.with_loan(Some(callback))
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Open a cursor borrowing this session and transfer its guard to the cursor owner.
    pub(crate) async fn incremental_cursor_reserved(
        &self,
        statement: SqlStatement,
        reservation: Option<ReservedNativeRows>,
    ) -> Result<BorrowedNativeCursor<'_>, SqlError> {
        self.check_cursor()?;
        if self.rows_pool.is_some() && reservation.is_none() {
            return Err(SqlError::Memory(MemoryError::UnsupportedRunContract));
        }
        let mut state = self.authority.lock_owned().await;
        state.connection(self.frame, self.identity)?;
        self.check_pending()?;
        let cursor = self
            .open_incremental_cursor(statement, reservation, state, None)
            .await?;
        Ok(BorrowedNativeCursor {
            cursor,
            _session: std::marker::PhantomData,
        })
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Open the native stream under exclusive state access, retaining any prepared backing and loan.
    async fn open_incremental_cursor(
        &self,
        statement: SqlStatement,
        reservation: Option<ReservedNativeRows>,
        mut state: StateGuard,
        loan: Option<SessionLoan>,
    ) -> Result<NativeCursor, SqlError> {
        let (text, arguments, statement_retention) = statement.into_retained_parts();
        let arguments = if arguments.len() == 0 {
            None
        } else {
            Some(arguments)
        };
        let connection = state.connection(self.frame, self.identity)?;
        let (items, row_lane) = if let Some(ReservedNativeRows { permit, lane }) = reservation {
            // The provider future is retired before `lane` on refusal or cancellation.
            let items = connection
                .owned_incremental_cursor_reserved(
                    AssertSqlSafe(text).into_sql_str(),
                    arguments,
                    permit,
                )
                .await?;
            (CursorItems::Prepared(items), lane)
        } else {
            let items = connection
                .owned_incremental_cursor(AssertSqlSafe(text).into_sql_str(), arguments)
                .await?;
            (CursorItems::Ordinary(items), None)
        };
        state.busy().store(true, Ordering::Release);
        Ok(NativeCursor {
            items,
            _row_lane: row_lane,
            _statement_retention: statement_retention,
            state,
            _loan: loan,
        })
    }

    /// Open an exclusive cursor that yields before fetching the next row.
    /// Argument-free multi-command statements execute sequentially as consumed,
    /// so a later error may follow earlier results. No transaction is added;
    /// native statement and row backing remains separately allocated.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a session state, pending operation, prepared row reservation, loan retention, or native cursor setup error.
    pub async fn incremental_cursor(
        &self,
        statement: SqlStatement,
    ) -> Result<NativeCursor, SqlError> {
        self.check_cursor()?;
        let loan;
        let mut state = self.authority.lock_owned().await;
        state.connection(self.frame, self.identity)?;
        self.check_pending()?;
        let reservation = self.reserve_optional_rows()?;
        loan = self.try_loan().map_err(SqlError::Memory)?;
        self.open_incremental_cursor(statement, reservation, state, loan)
            .await
    }
    /// Start an operation-owned transaction, using BEGIN IMMEDIATE for local write coordination.
    /// State and provider acknowledgment remain under one lock; no cancellation select splits them.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a session validation, transaction frame admission, or native begin error.
    pub async fn begin(&self) -> Result<Self, SqlError> {
        self.begin_direct().await.map_err(CloseFault::into_sql)
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Begin native root transaction work without a dedicated panic reservation.
    pub(crate) async fn begin_direct(&self) -> Result<Self, CloseFault> {
        self.begin_direct_with_panic(&mut None).await
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Validate the session and publish root transaction authority only after native begin succeeds.
    pub(crate) async fn begin_direct_with_panic(
        &self,
        diagnostic: &mut Option<effect::PreparedPanicReservation>,
    ) -> Result<Self, CloseFault> {
        self.check_cursor()?;
        let loan;
        let mut state = self.authority.state().lock().await;
        state.connection(self.frame, self.identity)?;
        self.check_pending()?;
        if self.frame != 0 {
            return Err(SqlError::InactiveSession.into());
        }
        let owner = state.owner.as_mut().ok_or(SqlError::InactiveSession)?;
        if owner.connection().options().sync_options().is_some() {
            return Err(SqlError::ReplicaNotAuthoritative.into());
        }
        let generation = state.generation;
        let next = state
            .frames
            .preflight(generation)
            .map_err(SqlError::Memory)?;
        loan = self.try_loan().map_err(SqlError::Memory)?;
        state
            .owner
            .as_mut()
            .ok_or(SqlError::InactiveSession)?
            .retire();
        state.retired = true;
        state.phase = Phase::Finishing;
        let result = begin_fault_with(
            state
                .owner
                .as_mut()
                .ok_or(SqlError::InactiveSession)?
                .connection(),
            true,
            diagnostic,
        )
        .await;
        match result {
            Ok(()) => {
                state.depth = 1;
                if let Err(error) = state.frames.push(next) {
                    state.phase = Phase::Uncertain;
                    return Err(SqlError::Memory(error).into());
                }
                state.generation = next;
                state.phase = Phase::Active;
                Ok(Self {
                    authority: self.authority.clone(),
                    frame: 1,
                    identity: next,
                    rows_pool: self.rows_pool.clone(),
                    cleanup: self.cleanup.clone(),
                    prepared_panic_diagnostics: self.prepared_panic_diagnostics.clone(),
                    loan,
                })
            }
            Err(error) => {
                state.phase = Phase::Uncertain;
                Err(error)
            }
        }
    }
    /// Begin a nested `SQLx` savepoint on the same owner. Parent handles are fenced until it resolves.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a session validation, transaction frame admission, or native savepoint error.
    pub async fn begin_savepoint(&self) -> Result<Self, SqlError> {
        self.begin_savepoint_direct()
            .await
            .map_err(CloseFault::into_sql)
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Begin a nested savepoint through the session's ordinary admission path.
    pub(crate) async fn begin_savepoint_direct(&self) -> Result<Self, CloseFault> {
        self.begin_savepoint_with_admission(None).await
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Redeem the supplied prepared reservation while beginning a nested savepoint.
    pub(crate) async fn begin_savepoint_with_admission(
        &self,
        reservation: Option<SavepointReservation>,
    ) -> Result<Self, CloseFault> {
        self.begin_savepoint_with_panic(reservation, &mut None)
            .await
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Begin the next native frame with its reserved panic diagnostic and publish the new frame authority on success.
    pub(crate) async fn begin_savepoint_with_panic(
        &self,
        reservation: Option<SavepointReservation>,
        diagnostic: &mut Option<effect::PreparedPanicReservation>,
    ) -> Result<Self, CloseFault> {
        self.check_cursor()?;
        // A failed native transition retires the reserved loan after the state guard.
        let reserved_loan;
        let mut state = self.authority.state().lock().await;
        state.connection(self.frame, self.identity)?;
        match &reservation {
            Some(reservation) if !reservation.matches(self, &state) => {
                return Err(SqlError::InactiveSession.into());
            }
            Some(_) => {}
            None => self.check_pending()?,
        }
        if self.frame == 0 {
            return Err(SqlError::InactiveSession.into());
        }
        let generation = state.generation;
        let next = state
            .frames
            .preflight(generation)
            .map_err(SqlError::Memory)?;
        reserved_loan = match reservation {
            Some(reservation) => reservation.redeem(),
            None => self.try_loan().map_err(SqlError::Memory)?,
        };
        state.phase = Phase::Finishing;
        let result = begin_fault_with(
            state
                .owner
                .as_mut()
                .ok_or(SqlError::InactiveSession)?
                .connection(),
            false,
            diagnostic,
        )
        .await;
        match result {
            Ok(()) => {
                state.depth += 1;
                if let Err(error) = state.frames.push(next) {
                    state.phase = Phase::Uncertain;
                    return Err(SqlError::Memory(error).into());
                }
                state.generation = next;
                state.phase = Phase::Active;
                Ok(Self {
                    authority: self.authority.clone(),
                    frame: self.frame + 1,
                    identity: next,
                    rows_pool: self.rows_pool.clone(),
                    cleanup: self.cleanup.clone(),
                    prepared_panic_diagnostics: self.prepared_panic_diagnostics.clone(),
                    loan: reserved_loan,
                })
            }
            Err(error) => {
                state.phase = Phase::Uncertain;
                Err(error)
            }
        }
    }
    /// Await commit/savepoint release. A failed acknowledgment fences the entire owner as uncertain.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a session validation or native commit error. An uncertain outcome fences further session use.
    pub async fn commit(&self) -> Result<(), SqlError> {
        self.commit_direct().await.map_err(CommitFault::into_sql)
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Commit the current frame without a dedicated panic reservation.
    pub(crate) async fn commit_direct(&self) -> Result<(), CommitFault> {
        self.commit_direct_with_panic(&mut None).await
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Commit or release the current native frame and update durable uncertainty under the guard.
    pub(crate) async fn commit_direct_with_panic(
        &self,
        diagnostic: &mut Option<effect::PreparedPanicReservation>,
    ) -> Result<(), CommitFault> {
        self.check_cursor()?;
        let mut state = self.authority.state().lock().await;
        state.connection(self.frame, self.identity)?;
        if self.frame == 0 {
            return Err(SqlError::InactiveSession.into());
        }
        state.phase = Phase::Finishing;
        let result = commit_fault_with(
            state
                .owner
                .as_mut()
                .ok_or(SqlError::InactiveSession)?
                .connection(),
            self.frame == 1,
            diagnostic,
        )
        .await;
        let outcome = match result {
            Ok(()) => {
                state.depth -= 1;
                state.frames.pop();
                state.phase = Phase::Active;
                Ok(())
            }
            Err(error) => {
                state.phase = Phase::Uncertain;
                Err(error)
            }
        };
        drop(state);
        outcome
    }
    /// Await rollback and release a nested savepoint before restoring the parent's frame.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a session validation, native rollback, or savepoint release error.
    pub async fn rollback(&self) -> Result<(), SqlError> {
        self.rollback_direct().await.map_err(CloseFault::into_sql)
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Roll back the current frame without a dedicated panic reservation.
    pub(crate) async fn rollback_direct(&self) -> Result<(), CloseFault> {
        self.rollback_direct_with_panic(&mut None).await
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Roll back the active frame and retire its authority after the native transition.
    pub(crate) async fn rollback_direct_with_panic(
        &self,
        diagnostic: &mut Option<effect::PreparedPanicReservation>,
    ) -> Result<(), CloseFault> {
        self.check_cursor()?;
        let mut state = self.authority.state().lock().await;
        if state.depth != self.frame
            || self.frame == 0
            || state.phase == Phase::Closed
            || !state.frames.matches(self.frame, self.identity)
        {
            return Err(SqlError::InactiveSession.into());
        }
        state.phase = Phase::Finishing;
        let result = rollback_frame_with(
            state
                .owner
                .as_mut()
                .ok_or(SqlError::InactiveSession)?
                .connection(),
            self.frame,
            diagnostic,
        )
        .await;
        let outcome = match result {
            std::ops::ControlFlow::Continue(()) => {
                state.depth -= 1;
                state.frames.pop();
                state.phase = Phase::Active;
                Ok(())
            }
            std::ops::ControlFlow::Break(error) => {
                state.phase = Phase::Uncertain;
                Err(error)
            }
        };
        drop(state);
        outcome
    }
    /// Join exclusive access, resolve all active frames, then release/close ownership once.
    /// Closed handles stay fenced. Unknown commit never becomes a definitive rollback claim.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a session validation error or the composed rollback, settlement, and close failures.
    pub async fn close(&self) -> Result<(), SqlError> {
        let failures = self.close_failures().await?;
        let cleanup = match (
            failures.rollback.map(CloseFault::into_sql),
            failures.settle.map(CloseFault::into_sql),
        ) {
            (Some(primary), Some(cleanup)) => Some(SqlError::Cleanup {
                primary: Some(Box::new(primary)),
                cleanup: Box::new(cleanup),
            }),
            (Some(error), None) | (None, Some(error)) => Some(error),
            (None, None) => None,
        };
        match (cleanup, failures.close.map(CloseFault::into_sql)) {
            (Some(primary), Some(cleanup)) => Err(SqlError::Cleanup {
                primary: Some(Box::new(primary)),
                cleanup: Box::new(cleanup),
            }),
            (Some(error), None) | (None, Some(error)) => Err(error),
            (None, None) => Ok(()),
        }
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Close the session and collect all native disposal phase failures.
    pub(crate) async fn close_failures(&self) -> Result<CloseFailures, SqlError> {
        self.close_failures_with_panic(&mut None, &mut None, &mut None)
            .await
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Close the session using separate diagnostics for rollback, settlement and disposal.
    pub(crate) async fn close_failures_with_panic(
        &self,
        rollback_diagnostic: &mut Option<effect::PreparedPanicReservation>,
        settle_diagnostic: &mut Option<effect::PreparedPanicReservation>,
        close_diagnostic: &mut Option<effect::PreparedPanicReservation>,
    ) -> Result<CloseFailures, SqlError> {
        let mut state = self.authority.state().lock().await;
        if self.frame != 0 {
            return Err(SqlError::InactiveSession);
        }
        if state.phase == Phase::Closed {
            return Ok(CloseFailures {
                rollback: None,
                settle: None,
                close: None,
            });
        }
        if !state.frames.matches(0, self.identity) {
            return Err(SqlError::InactiveSession);
        }
        let uncertain = state.phase == Phase::Uncertain || state.phase == Phase::Finishing;
        let failures = close_owned_session(
            state.owner.take().ok_or(SqlError::InactiveSession)?,
            &mut state,
            uncertain,
            rollback_diagnostic,
            settle_diagnostic,
            close_diagnostic,
        )
        .await;
        drop(state);
        Ok(failures)
    }
}

/// An incremental `SQLx` cursor owning the exclusive session guard until disposal.
#[must_use]
pub struct NativeCursor {
    /// Native iterator is dropped before its exclusive guard is released.
    items: CursorItems,
    /// Exclusive lane returns only after the provider iterator has retired.
    _row_lane: Option<RowLaneLease>,
    /// Prepared source retires after the native iterator and before the session guard.
    _statement_retention: crate::statement::StatementRetention,
    /// Retained connection authority and cursor-busy flag; borrowing prevents a pool reuse race.
    state: StateGuard,
    /// The guard above must retire before the final prepared loan.
    _loan: Option<SessionLoan>,
}
impl Drop for NativeCursor {
    /// Clear busy rejection while the guard still prevents any native access.
    /// Field order then drops statement/rows before releasing the session guard.
    fn drop(&mut self) {
        self.state.busy().store(false, Ordering::Release);
    }
}
impl NativeCursor {
    /// Pull one native result item; batches preserve row/result ordering.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns the native cursor error or a prepared row backing error.
    pub async fn next_item(
        &mut self,
    ) -> Result<Option<either::Either<TursoQueryResult, TursoRow>>, SqlError> {
        match &mut self.items {
            CursorItems::Ordinary(items) => {
                items.next().await.transpose().map_err(SqlError::Provider)
            }
            CursorItems::Prepared(items) => {
                items.next().await.transpose().map_err(|error| match error {
                    sqlx::PreparedTursoCursorError::Native(error) => SqlError::Provider(error),
                    sqlx::PreparedTursoCursorError::Memory(error) => SqlError::PreparedRow(error),
                })
            }
        }
    }
    /// Pull one row while retaining result metadata internally; no row buffering occurs.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns the native cursor error or a prepared row backing error.
    pub async fn next_row(&mut self) -> Result<Option<TursoRow>, SqlError> {
        loop {
            match self.next_item().await? {
                Some(either::Either::Right(row)) => return Ok(Some(row)),
                Some(either::Either::Left(_)) => {}
                None => return Ok(None),
            }
        }
    }
    /// Dispose native statement state before releasing the connection guard.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// This method does not return an error; dropping the cursor retires its owned native state.
    pub fn close(self) -> impl Future<Output = Result<(), SqlError>> + Send {
        std::future::ready(self).map(|cursor| {
            drop(cursor);
            Ok(())
        })
    }
}

/// The atomic cursor borrows the existing session loan until its native guard retires.
pub(crate) struct BorrowedNativeCursor<'a> {
    /// Separately admitted panic diagnostic for native cursor work.
    cursor: NativeCursor,
    /// Session lifetime owner retained until the projected callback or cursor finishes.
    _session: std::marker::PhantomData<&'a NativeSession>,
}
impl BorrowedNativeCursor<'_> {
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Read the next underlying native result item, preserving driver order.
    pub(crate) async fn next_item(
        &mut self,
    ) -> Result<Option<either::Either<TursoQueryResult, TursoRow>>, SqlError> {
        self.cursor.next_item().await
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Advance through result boundaries to the next row.
    pub(crate) async fn next_row(&mut self) -> Result<Option<TursoRow>, SqlError> {
        self.cursor.next_row().await
    }
}

/// Start through `SQLx`'s existing manager while retaining native defects in an invocation-local carrier.
#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
async fn begin_native(connection: &mut TursoConnection, immediate: bool) -> Result<(), SqlError> {
    begin_fault(connection, immediate)
        .await
        .map_err(CloseFault::into_sql)
}
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Begin a native transaction without a separate panic reservation.
async fn begin_fault(connection: &mut TursoConnection, immediate: bool) -> Result<(), CloseFault> {
    begin_fault_with(connection, immediate, &mut None).await
}
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Begin native work and capture a provider panic using its admitted diagnostic when present.
async fn begin_fault_with(
    connection: &mut TursoConnection,
    immediate: bool,
    diagnostic: &mut Option<effect::PreparedPanicReservation>,
) -> Result<(), CloseFault> {
    match std::panic::AssertUnwindSafe(sqlx::TursoTransactionManager::begin_owned(
        connection, immediate,
    ))
    .catch_unwind()
    .await
    {
        Ok(result) => result.map_err(|error| CloseFault::Sql(SqlError::Provider(error))),
        Err(panic) => Err(CloseFault::Defect(capture_panic(diagnostic, panic))),
    }
}
/// Await commit and its bookkeeping together; acknowledgment failure stays uncertain.
#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
async fn commit_native(connection: &mut TursoConnection, durable: bool) -> Result<(), SqlError> {
    commit_fault(connection, durable)
        .await
        .map_err(CommitFault::into_sql)
}
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Commit the native frame without a separate panic reservation.
async fn commit_fault(connection: &mut TursoConnection, durable: bool) -> Result<(), CommitFault> {
    commit_fault_with(connection, durable, &mut None).await
}
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Commit native work and retain both the fault and uncertainty of its acknowledgment.
async fn commit_fault_with(
    connection: &mut TursoConnection,
    durable: bool,
    diagnostic: &mut Option<effect::PreparedPanicReservation>,
) -> Result<(), CommitFault> {
    match std::panic::AssertUnwindSafe(sqlx::TursoTransactionManager::commit_owned(connection))
        .catch_unwind()
        .await
    {
        Ok(result) => result.map_err(|error| {
            CommitFault::Sql(if durable {
                SqlError::CommitOutcomeUnknown(error)
            } else {
                SqlError::Provider(error)
            })
        }),
        Err(panic) => Err(CommitFault::Defect {
            defect: capture_panic(diagnostic, panic),
            durable,
        }),
    }
}
/// Await rollback through the existing manager; a dropped future is never an acknowledgment.
#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
async fn rollback_native(connection: &mut TursoConnection) -> Result<(), SqlError> {
    rollback_fault(connection)
        .await
        .map_err(CloseFault::into_sql)
}
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Roll back the native frame without dedicated panic storage.
async fn rollback_fault(connection: &mut TursoConnection) -> Result<(), CloseFault> {
    rollback_fault_with(connection, &mut None).await
}
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Roll back native work and preserve a failure or caught defect separately.
async fn rollback_fault_with(
    connection: &mut TursoConnection,
    diagnostic: &mut Option<effect::PreparedPanicReservation>,
) -> Result<(), CloseFault> {
    match std::panic::AssertUnwindSafe(sqlx::TursoTransactionManager::rollback_owned(connection))
        .catch_unwind()
        .await
    {
        Ok(result) => result.map_err(|error| CloseFault::Sql(SqlError::Provider(error))),
        Err(panic) => Err(CloseFault::Defect(capture_panic(diagnostic, panic))),
    }
}
/// Join native cleanup without replacing primary failure or claiming retry safety.
#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
fn join_cleanup<A>(
    result: Result<A, SqlError>,
    cleanup: Result<(), SqlError>,
) -> Result<A, SqlError> {
    match (result, cleanup) {
        (Ok(value), Ok(())) => Ok(value),
        (Err(error), Ok(())) => Err(error),
        (Ok(_), Err(cleanup)) => Err(SqlError::Cleanup {
            primary: None,
            cleanup: Box::new(cleanup),
        }),
        (Err(primary), Err(cleanup)) => Err(SqlError::Cleanup {
            primary: Some(Box::new(primary)),
            cleanup: Box::new(cleanup),
        }),
    }
}

/// Await pending `SQLx` rollback and any transferred native transaction before lease disposal.
#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
async fn settle_native(connection: &mut TursoConnection) -> Result<(), SqlError> {
    settle_fault(connection).await.map_err(CloseFault::into_sql)
}
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Settle native connection state without dedicated panic storage.
async fn settle_fault(connection: &mut TursoConnection) -> Result<(), CloseFault> {
    settle_fault_with(connection, &mut None).await
}
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Settle pending native state while retaining a provider error or caught defect.
async fn settle_fault_with(
    connection: &mut TursoConnection,
    diagnostic: &mut Option<effect::PreparedPanicReservation>,
) -> Result<(), CloseFault> {
    match std::panic::AssertUnwindSafe(connection.settle_owned())
        .catch_unwind()
        .await
    {
        Ok(result) => result.map_err(|error| CloseFault::Sql(SqlError::Provider(error))),
        Err(panic) => Err(CloseFault::Defect(capture_panic(diagnostic, panic))),
    }
}
/// Resolve native state, then await disposal of an independently owned pooled lease.
#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
async fn finish_pool(mut connection: sqlx::pool::PoolConnection<Turso>) -> Result<(), SqlError> {
    let settlement = settle_native(&mut connection).await;
    let close = ConnectionOwner::Pooled(connection).close().await;
    join_cleanup(settlement, close)
}

#[cfg(test)]
/// Exercise prepared session-loan and quota retirement under contention.
mod session_loan_tests {
    use super::*;
    use effect::memory::{CapacityUnit, MemoryPlan, Partition, ResourceCapacity};

    #[test]
    /// Verify that a busy final loan keeps quota held until the next checkout can retire the state.
    fn busy_final_loan_defers_quota_until_checkout_can_retire_state() -> Result<(), MemoryError> {
        let region = RegionId(0);
        let bytes = Bytes::new(64 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = MemoryPlan::new(bytes, &partitions)?
            .metadata(region)?
            .prepare()?;
        let admission = Admission::prepare(
            &memory,
            region,
            [ResourceCapacity {
                unit: CapacityUnit::Slots,
                work: 1,
                control: 0,
            }],
        )?;
        let pool = crate::sql! {
            prepared_session_pool;
            memory: memory,
            region: region,
            capacity: PreparedSqlSessionCapacity { sessions: 1, frames_per_session: 1 },
        }?
        .with_admission(admission.try_clone()?)?;
        let mut checkout = pool.checkout()?;
        let loan = SessionLoan::try_new(&checkout.state, &checkout.signals)?;
        let mut state = Arc::clone(&checkout.state)
            .try_lock_owned()
            .map_err(|_| MemoryError::Busy)?;
        state.quota = checkout.quota.take();
        drop(checkout);

        drop(loan);
        assert_eq!(admission.usage().available_work, [0]);
        assert!(matches!(pool.checkout(), Err(MemoryError::NoSlot)));
        drop(state);

        // Successful readmission with one work slot proves checkout retired
        // the old quota before reserving the replacement quota.
        let checkout = pool.checkout()?;
        assert_eq!(admission.usage().available_work, [0]);
        drop(checkout);
        assert_eq!(admission.usage().available_work, [1]);
        Ok(())
    }
}
