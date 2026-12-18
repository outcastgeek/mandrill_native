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
    future::Future,
    ops::{Deref, DerefMut},
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
    },
};
use tokio::sync::{Mutex, MutexGuard};

/// Exact native result sequence retained by an owned cursor.
type OrdinaryCursorItems =
    BoxStream<'static, Result<either::Either<TursoQueryResult, TursoRow>, sqlx::Error>>;
/// Preserve ordinary versus prepared cursor error representations while traversing native results.
#[expect(
    clippy::large_enum_variant,
    reason = "prepared cursor is intentionally unboxed to avoid global-heap allocation per cursor"
)]
enum CursorItems {
    /// Execute against ordinary driver result storage and errors.
    Ordinary(
        /// The ordinary stream of native rows and ordinary driver errors.
        OrdinaryCursorItems,
    ),
    /// Retain the unboxed prepared driver cursor and its distinct backing-admission failures.
    Prepared(
        /// The unboxed cursor yielding prepared rows and typed admission errors.
        sqlx::PreparedTursoCursorStream,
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

/// Process-local monotonic configuration identity distinguishing independent `SqlKernel` instances.
static NEXT_KERNEL_IDENTITY: AtomicU64 = AtomicU64::new(1);

/// Authoritative local shared `SQLx` pool. Native stores use operation-owned transactions.
#[derive(Clone)]
#[must_use]
pub struct SqlKernel {
    /// Shared native pool and optional pending-checkout admission.
    pool: ConnectionPool,
    /// Private configuration identity retained by maintenance grants (zero heap allocation).
    identity: u64,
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
        Self {
            pool: ConnectionPool {
                provider: pool,
                pending_admission: None,
            },
            identity: NEXT_KERNEL_IDENTITY.fetch_add(1, Ordering::Relaxed),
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
    pub const fn same_configuration(&self, other: &Self) -> bool {
        self.identity == other.identity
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
                let callback = SessionLoan::try_new(&session.checkout.entry)?;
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
            Ok(NativeOperationLease::Prepared {
                state: state?,
                session,
            })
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
    /// Execute one operation-owned transaction in the explicitly selected [`crate::SqlTransactionMode`]
    /// (including native Turso MVCC `BEGIN CONCURRENT`) and await commit or rollback.
    pub fn transaction_with_mode<'k, A: Send + 'k, F>(
        &'k self,
        mode: sqlx::TursoTransactionMode,
        body: F,
    ) -> NativeFuture<'k, A>
    where
        F: for<'a> FnOnce(&'a mut TursoConnection) -> NativeFuture<'a, A> + Send + 'k,
    {
        self.transaction_operation_with_mode(mode, ClosureOperation(body))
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
        self.transaction_operation_with_mode(sqlx::TursoTransactionMode::Immediate, operation)
    }
    /// Execute one operation-owned transaction in the explicitly selected [`crate::SqlTransactionMode`]
    /// for borrowed native inputs.
    pub fn transaction_operation_with_mode<'op, A: Send + 'op, O: NativeOperation<A> + 'op>(
        &'op self,
        mode: sqlx::TursoTransactionMode,
        operation: O,
    ) -> NativeFuture<'op, A> {
        Box::pin(async move {
            self.require_authoritative()?;
            let lease = self.open_operation_lease().await?;
            run_transaction_operation_with_mode(lease, mode, operation).await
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
        run_transaction_operation_with_mode(lease, sqlx::TursoTransactionMode::Immediate, operation)
            .await
    }
}

#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
/// Begin native transaction work in `mode`, retain the lease through settlement, and join disposal failures.
async fn run_transaction_operation_with_mode<A: Send, O: NativeOperation<A>>(
    mut lease: NativeOperationLease,
    mode: sqlx::TursoTransactionMode,
    operation: O,
) -> Result<A, SqlError> {
    if let Err(error) = begin_native_with_mode(lease.connection()?, mode).await {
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
/// Actual region demand for prepared SQL sessions (zero startup global-heap `Arc` controls).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PreparedSqlSessionDemand {
    /// Region `SlotPool` and fixed frame vector storage bytes, excluding allocator headers/padding.
    pub region_bytes: Bytes,
    /// Exact partition bytes including `RegionAllocator::fresh_partition_capacity` headers/padding.
    pub partition_bytes: Bytes,
    /// Startup state `Arc` controls (always `0`; state lives in regional `SlotPool`).
    pub state_controls: usize,
    /// Prepared session state payload layout.
    pub state_payload: std::alloc::Layout,
    /// Startup cancellation/busy `Arc` controls (always `0`; signals live in regional `SlotPool`).
    pub busy_controls: usize,
    /// Prepared session signal payload layout.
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
/// Coalesced prepared session state and signals hosted directly inside a regional `SlotPool`.
struct PreparedSession {
    /// Lock-protected connection ownership and lifecycle state.
    state: Mutex<SessionState>,
    /// Shared busy, pending-savepoint, and callback loan signals.
    signals: SessionSignals,
}
/// Owned lock guard borrowing `Mutex<SessionState>` from its retained regional `SharedSlot`.
struct PreparedStateGuard {
    // Declared first so the lock guard drops before `owner` can release the `SharedSlot`.
    /// Exclusive lock guard borrowing `owner.state`.
    guard: MutexGuard<'static, SessionState>,
    /// Retained regional slot owner keeping `PreparedSession` pinned at a stable slab address.
    owner: SharedSlot<'static, PreparedSession>,
}
impl PreparedStateGuard {
    /// Acquire the prepared session's mutex while retaining its regional `SharedSlot` owner.
    async fn lock(owner: SharedSlot<'static, PreparedSession>) -> Self {
        let future = {
            // SAFETY: `SharedSlot` keeps `PreparedSession` pinned at a stable address inside
            // `SlotPool`'s backing slab until the last `SharedSlot` drops, and `guard` is
            // declared before `owner` so `guard` always drops first.
            let state: &'static Mutex<SessionState> = unsafe { &*std::ptr::from_ref(&owner.state) };
            state.lock()
        };
        let guard = future.await;
        Self { guard, owner }
    }
    #[cfg(test)]
    /// Attempt to acquire the prepared session's mutex immediately without waiting.
    fn try_lock(owner: SharedSlot<'static, PreparedSession>) -> Result<Self, MemoryError> {
        // SAFETY: `SharedSlot` keeps `PreparedSession` pinned inside `SlotPool`'s slab and
        // `guard` drops before `owner`.
        let state: &'static Mutex<SessionState> = unsafe { &*std::ptr::from_ref(&owner.state) };
        let guard = state.try_lock().map_err(|_| MemoryError::Busy)?;
        Ok(Self { guard, owner })
    }
    /// Borrow the coalesced cursor-busy flag while the lock guard is held.
    fn busy(&self) -> &AtomicBool {
        &self.owner.signals.busy
    }
}
/// Owned exclusive state guard unified across ordinary coalesced sessions and prepared controls.
enum StateGuard {
    /// Owned guard on a single-allocation ordinary session.
    Ordinary(
        /// Lock guard and retained ordinary session owner.
        OrdinaryStateGuard,
    ),
    /// Owned guard on a regional prepared session control.
    Prepared(
        /// Lock guard and retained regional slot owner.
        PreparedStateGuard,
    ),
}
impl StateGuard {
    /// Borrow the cursor-busy flag associated with this locked session.
    fn busy(&self) -> &AtomicBool {
        match self {
            Self::Ordinary(guard) => guard.busy(),
            Self::Prepared(guard) => guard.busy(),
        }
    }
}
impl Deref for StateGuard {
    type Target = SessionState;
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(guard) => &guard.guard,
            Self::Prepared(guard) => &guard.guard,
        }
    }
}
impl DerefMut for StateGuard {
    fn deref_mut(&mut self) -> &mut Self::Target {
        match self {
            Self::Ordinary(guard) => &mut guard.guard,
            Self::Prepared(guard) => &mut guard.guard,
        }
    }
}
/// Shared ownership of session state and cursor-busy flag for ordinary or regional prepared sessions.
enum SessionAuthority {
    /// Single coalesced `Arc` owning both session state and cursor-busy flag.
    Ordinary(
        /// Shared ordinary session owner.
        Arc<OrdinarySession>,
    ),
    /// Regional prepared session slot owning both state and signals with zero heap `Arc`s.
    Prepared(
        /// Retained regional slot holding `Mutex<SessionState>` and `SessionSignals`.
        SharedSlot<'static, PreparedSession>,
    ),
    /// Deferred refusal recorded only if infallible `Clone` encountered regional owner saturation.
    Refused(
        /// The exact regional ownership refusal deferred until session use.
        MemoryError,
    ),
}
impl SessionAuthority {
    /// Retain another counted authority handle fallibly without panicking or aborting.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(owner) => Ok(Self::Ordinary(Arc::clone(owner))),
            Self::Prepared(slot) => Ok(Self::Prepared(slot.try_clone()?)),
            Self::Refused(error) => Err(*error),
        }
    }
    /// Borrow the lock-protected session state, surfacing any deferred clone refusal.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn try_state(&self) -> Result<&Mutex<SessionState>, SqlError> {
        match self {
            Self::Ordinary(owner) => Ok(&owner.state),
            Self::Prepared(slot) => Ok(&slot.state),
            Self::Refused(error) => Err(SqlError::Memory(*error)),
        }
    }
    /// Borrow the atomic cursor-busy rejection flag, surfacing any deferred clone refusal.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn try_busy(&self) -> Result<&AtomicBool, SqlError> {
        match self {
            Self::Ordinary(owner) => Ok(&owner.busy),
            Self::Prepared(slot) => Ok(&slot.signals.busy),
            Self::Refused(error) => Err(SqlError::Memory(*error)),
        }
    }
    /// Acquire an owned lock guard retaining this session's authority and busy flag.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    async fn lock_owned(&self) -> Result<StateGuard, SqlError> {
        match self {
            Self::Ordinary(owner) => Ok(StateGuard::Ordinary(
                OrdinaryStateGuard::lock(Arc::clone(owner)).await,
            )),
            Self::Prepared(slot) => {
                let retained = slot.try_clone().map_err(SqlError::Memory)?;
                Ok(StateGuard::Prepared(
                    PreparedStateGuard::lock(retained).await,
                ))
            }
            Self::Refused(error) => Err(SqlError::Memory(*error)),
        }
    }
    /// Check whether a prepared loan's regional slot matches this session authority.
    fn matches_prepared_slot(&self, other: &SharedSlot<'static, PreparedSession>) -> bool {
        match self {
            Self::Ordinary(_) | Self::Refused(_) => false,
            Self::Prepared(slot) => slot.same_slot(other),
        }
    }
}
impl Clone for SessionAuthority {
    fn clone(&self) -> Self {
        self.try_clone().unwrap_or_else(Self::Refused)
    }
}
/// Region-backed registry of startup native session controls.
pub struct PreparedSqlSessionPool {
    /// Regional prepared session slots; slot return occurs automatically when all handles drop.
    slots: SlotPool<'static, PreparedSession>,
    /// Optional slot admission coupled to prepared session checkout.
    admission: Option<Admission<'static, 1>>,
    /// Optional prepared cleanup authority retained for session retirement.
    cleanup: Option<Arc<effect::PreparedCleanupConfig<SqlError>>>,
}
impl PreparedSqlSessionCapacity {
    /// Report actual storage and exact partition bytes (zero startup global-heap `Arc`s).
    ///
    /// # Errors
    /// Returns a memory error if the session control or frame storage layout overflows.
    pub fn demand(self) -> Result<PreparedSqlSessionDemand, MemoryError> {
        let frames = std::alloc::Layout::array::<u64>(self.frames_per_session)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let region_bytes = SlotPool::<PreparedSession>::storage_bytes(self.sessions)?
            .checked_add(Bytes::new(frames.size()).checked_mul(self.sessions)?)?;
        let partition_bytes =
            crate::demand_math::slot_pool_partition_bytes::<PreparedSession>(self.sessions)?
                .checked_add(
                    crate::demand_math::sequential_partition_bytes(frames)?
                        .checked_mul(self.sessions)?,
                )?;
        Ok(PreparedSqlSessionDemand {
            region_bytes,
            partition_bytes,
            state_controls: 0,
            state_payload: std::alloc::Layout::new::<Mutex<SessionState>>(),
            busy_controls: 0,
            busy_payload: std::alloc::Layout::new::<SessionSignals>(),
        })
    }

    /// Exact partition bytes (including `RegionAllocator::fresh_partition_capacity` headers/padding).
    ///
    /// # Errors
    /// Returns a memory error if the session control or frame storage layout overflows.
    pub fn partition_demand(self) -> Result<Bytes, MemoryError> {
        Ok(self.demand()?.partition_bytes)
    }
}
/// Exclusive prepared control checkout before a native connection is published into it.
struct SessionCheckout {
    /// Regional slot retaining connection ownership, lifecycle state, and signals.
    entry: SharedSlot<'static, PreparedSession>,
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
// Each loan owns the actual regional SharedSlot. Borrowed state guards require a live
// NativeSession; owned cursor guards are dropped before their cursor loan.
/// Callback lifetime lease keeping a prepared session slot unavailable for reuse.
pub(crate) struct SessionLoan {
    /// Regional slot retaining connection ownership, lifecycle state, and signals.
    entry: std::mem::ManuallyDrop<SharedSlot<'static, PreparedSession>>,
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
                .is_some_and(|loan| session.authority.matches_prepared_slot(&loan.entry))
    }

    /// Release the pending-savepoint signal without releasing the session loan.
    fn clear_pending(&self) {
        if let Some(loan) = &self.loan {
            loan.entry
                .signals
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
        Self::try_new(&self.entry)
    }
    /// Retain regional slot while recording one live loan atomically.
    fn try_new(entry: &SharedSlot<'static, PreparedSession>) -> Result<Self, MemoryError> {
        let entry = entry.try_clone()?;
        entry.signals.loans.try_increment()?;
        Ok(Self {
            entry: std::mem::ManuallyDrop::new(entry),
        })
    }
}
impl Drop for SessionLoan {
    /// Retire the loan and defer final control reuse or disposal while native access is busy.
    fn drop(&mut self) {
        // Declared first so unwind drops the physical state before quota.
        let quota;
        // SAFETY: every SessionLoan initializes this mandatory SharedSlot once and
        // only Drop takes it. ManuallyDrop prevents automatic second release.
        let entry = unsafe { std::mem::ManuallyDrop::take(&mut self.entry) };
        if !entry.signals.loans.decrement_is_last() {
            // Another loan owns state, so this cannot destroy its contents.
            drop(entry);
            return;
        }
        // An owned guard retains its SharedSlot. On refusal owner and quota stay
        // together until it retires or an exclusive SlotPool checkout resets it.
        let retired = entry.state.try_lock().ok().map(|mut state| {
            state.phase = Phase::Closed;
            state.depth = 0;
            state.frames.clear();
            (state.owner.take(), state.quota.take())
        });
        let Some((owner, selected_quota)) = retired else {
            drop(entry);
            return;
        };
        quota = selected_quota;
        // Keep state alive through actual native owner destruction.
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(|| drop(owner));
        failures.capture(|| drop(entry));
        failures.capture(|| drop(quota));
        failures.finish();
    }
}
impl SessionCheckout {
    /// Publish the checked-out connection, quota and active state before exposing the first session handle.
    async fn publish(mut self, owner: ConnectionOwner) -> NativeSession {
        {
            let mut state = self.entry.state.lock().await;
            state.owner = Some(owner);
            state.quota = self.quota.take();
            state.phase = Phase::Active;
        }
        match SessionLoan::try_new(&self.entry) {
            Ok(loan) => NativeSession {
                authority: SessionAuthority::Prepared(self.entry),
                frame: 0,
                identity: self.identity,
                rows_pool: None,
                cleanup: None,
                prepared_panic_diagnostics: None,
                loan: Some(loan),
            },
            Err(error) => NativeSession {
                authority: SessionAuthority::Refused(error),
                frame: 0,
                identity: self.identity,
                rows_pool: None,
                cleanup: None,
                prepared_panic_diagnostics: None,
                loan: None,
            },
        }
    }
}
impl PreparedSqlSessionPool {
    /// Checked storage bytes for `capacity`, excluding region allocator headers/padding.
    ///
    /// # Errors
    /// Returns a memory error if the session control or frame storage layout overflows.
    pub fn storage_bytes(capacity: PreparedSqlSessionCapacity) -> Result<Bytes, MemoryError> {
        Ok(capacity.demand()?.region_bytes)
    }

    /// Exact partition bytes for `capacity`, including `RegionAllocator::fresh_partition_capacity`
    /// headers and alignment padding.
    ///
    /// # Errors
    /// Returns a memory error if the session control or frame storage layout overflows.
    pub fn partition_demand(capacity: PreparedSqlSessionCapacity) -> Result<Bytes, MemoryError> {
        capacity.partition_demand()
    }

    /// Prepare all session state, signal, and transaction-frame storage directly inside `region`
    /// with zero global-heap `Arc` allocations.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare the requested controls and transaction frame storage.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedSqlSessionCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = capacity.demand()?;
        let slots = memory.slots(region, capacity.sessions, |_| {
            let frames =
                FixedVector::prepare(memory.allocator(region)?, capacity.frames_per_session)?;
            Ok(PreparedSession {
                state: Mutex::new(SessionState {
                    owner: None,
                    quota: None,
                    phase: Phase::Closed,
                    depth: 0,
                    frames: FrameStorage::Prepared(frames),
                    generation: 0,
                    retired: false,
                }),
                signals: SessionSignals {
                    busy: AtomicBool::new(false),
                    pending_savepoint: AtomicBool::new(false),
                    loans: SessionLoans::new(0),
                },
            })
        })?;
        Ok(Self {
            slots,
            admission: None,
            cleanup: None,
        })
    }

    /// Retain the same prepared session pool without allocating an outer `Arc`.
    ///
    /// # Errors
    /// Returns a retention error if the slot pool or admission handle cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            slots: self.slots.try_clone()?,
            admission: self
                .admission
                .as_ref()
                .map(Admission::try_clone)
                .transpose()?,
            cleanup: self.cleanup.clone(),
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
    /// Claim an exclusive idle prepared slot, retire any abandoned owner/quota, and advance generation.
    fn checkout(&self) -> Result<SessionCheckout, MemoryError> {
        let mut lease = self.slots.checkout()?;
        let state = lease.state.get_mut();
        let FrameStorage::Prepared(frames) = &mut state.frames else {
            return Err(MemoryError::InvalidLayout);
        };
        if frames.capacity() == 0 {
            return Err(MemoryError::NoSlot);
        }
        let generation = state
            .generation
            .checked_add(1)
            .ok_or(MemoryError::OwnerLimit)?;
        frames.clear();
        if frames.push(generation).is_err() {
            return Err(MemoryError::NoSlot);
        }
        state.generation = generation;
        let old_owner = state.owner.take();
        let old_quota = state.quota.take();
        state.phase = Phase::Closed;
        state.depth = 0;
        state.retired = false;
        lease.signals.busy.store(false, Ordering::Release);
        lease
            .signals
            .pending_savepoint
            .store(false, Ordering::Release);
        lease.signals.loans.reset();
        let entry = lease.share();
        // An abandoned former session may still have a native owner or quota. Retire them
        // after excluding old aliases and before admitting replacement quota.
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(|| drop(old_owner));
        failures.capture(|| drop(old_quota));
        failures.finish();
        let quota = self
            .admission
            .as_ref()
            .map(|admission| admission.reserve([1], [0]))
            .transpose()?;
        Ok(SessionCheckout {
            entry,
            identity: generation,
            quota,
        })
    }
}

/// Shared handle to one exclusive session. Sharing a handle does not duplicate transaction authority.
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
impl Clone for NativeSession {
    fn clone(&self) -> Self {
        match self.try_clone_prepared() {
            Ok(cloned) => cloned,
            Err(error) => Self {
                authority: SessionAuthority::Refused(error),
                frame: self.frame,
                identity: self.identity,
                rows_pool: self.rows_pool.clone(),
                cleanup: self.cleanup.clone(),
                prepared_panic_diagnostics: self.prepared_panic_diagnostics.clone(),
                loan: None,
            },
        }
    }
}
impl NativeSession {
    /// Fallibly retain another handle to this session, reporting regional owner saturation explicitly.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the regional session slot or loan counter is saturated.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        self.try_clone_prepared()
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Reject native access while a prepared savepoint transition is pending.
    fn check_pending(&self) -> Result<(), SqlError> {
        if self
            .loan
            .as_ref()
            .is_some_and(|loan| loan.entry.signals.pending_savepoint.load(Ordering::Acquire))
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
            .try_state()?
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
        let mut state = self.authority.try_state()?.lock().await;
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
        if loan
            .entry
            .signals
            .pending_savepoint
            .swap(true, Ordering::AcqRel)
        {
            return Err(SqlError::Memory(MemoryError::Busy));
        }
        match loan.try_clone_prepared() {
            Ok(loan) => Ok(Some(SavepointReservation {
                loan: Some(loan),
                frame: self.frame,
                identity: self.identity,
            })),
            Err(error) => {
                loan.entry
                    .signals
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
        if self.authority.try_busy()?.load(Ordering::Acquire) {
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
        let mut state = self.authority.try_state()?.lock().await;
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
        let mut state = self.authority.try_state()?.lock().await;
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
        let mut state = self.authority.try_state()?.lock().await;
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
        let mut state = self.authority.try_state()?.lock().await;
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
        let mut state = self.authority.lock_owned().await?;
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

    /// Clone the session capability only after acquiring any required regional authority and loan.
    pub(crate) fn try_clone_prepared(&self) -> Result<Self, MemoryError> {
        let authority = self.authority.try_clone()?;
        let loan = self.try_loan()?;
        Ok(Self {
            authority,
            frame: self.frame,
            identity: self.identity,
            rows_pool: self.rows_pool.clone(),
            cleanup: self.cleanup.clone(),
            prepared_panic_diagnostics: self.prepared_panic_diagnostics.clone(),
            loan,
        })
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
        let mut state = self.authority.lock_owned().await?;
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
        let mut state = self.authority.lock_owned().await?;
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
        self.begin_with_mode(sqlx::TursoTransactionMode::Immediate)
            .await
    }
    /// Start an operation-owned transaction in the explicitly selected [`crate::SqlTransactionMode`]
    /// (including native Turso MVCC `BEGIN CONCURRENT`).
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a session validation, transaction frame admission, or native begin error.
    pub async fn begin_with_mode(
        &self,
        mode: sqlx::TursoTransactionMode,
    ) -> Result<Self, SqlError> {
        self.begin_direct_with_mode(mode)
            .await
            .map_err(CloseFault::into_sql)
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Begin native root transaction work in `mode` without a dedicated panic reservation.
    pub(crate) async fn begin_direct_with_mode(
        &self,
        mode: sqlx::TursoTransactionMode,
    ) -> Result<Self, CloseFault> {
        self.begin_direct_with_mode_and_panic(mode, &mut None).await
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
        self.begin_direct_with_mode_and_panic(sqlx::TursoTransactionMode::Immediate, diagnostic)
            .await
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Validate the session and publish root transaction authority in `mode` after native begin succeeds.
    pub(crate) async fn begin_direct_with_mode_and_panic(
        &self,
        mode: sqlx::TursoTransactionMode,
        diagnostic: &mut Option<effect::PreparedPanicReservation>,
    ) -> Result<Self, CloseFault> {
        self.check_cursor()?;
        let loan;
        let mut state = self.authority.try_state()?.lock().await;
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
        let result = begin_fault_with_mode(
            state
                .owner
                .as_mut()
                .ok_or(SqlError::InactiveSession)?
                .connection(),
            mode,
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
                let authority = self.authority.try_clone().map_err(SqlError::Memory)?;
                Ok(Self {
                    authority,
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
        let mut state = self.authority.try_state()?.lock().await;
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
        let result = begin_savepoint_fault_with(
            state
                .owner
                .as_mut()
                .ok_or(SqlError::InactiveSession)?
                .connection(),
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
                let authority = self.authority.try_clone().map_err(SqlError::Memory)?;
                Ok(Self {
                    authority,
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
        let mut state = self.authority.try_state()?.lock().await;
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
        let mut state = self.authority.try_state()?.lock().await;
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
        let mut state = self.authority.try_state()?.lock().await;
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
            CursorItems::Prepared(items) => items.try_next().await.map_err(|error| match error {
                sqlx::PreparedTursoCursorError::Native(error) => SqlError::Provider(error),
                sqlx::PreparedTursoCursorError::Memory(error) => SqlError::PreparedRow(error),
            }),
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

/// Start through `SQLx`'s existing manager in `mode` while retaining native defects in an invocation-local carrier.
#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
async fn begin_native_with_mode(
    connection: &mut TursoConnection,
    mode: sqlx::TursoTransactionMode,
) -> Result<(), SqlError> {
    begin_fault_with_mode(connection, mode, &mut None)
        .await
        .map_err(CloseFault::into_sql)
}
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Begin native root transaction work in `mode` and capture a provider panic when present.
async fn begin_fault_with_mode(
    connection: &mut TursoConnection,
    mode: sqlx::TursoTransactionMode,
    diagnostic: &mut Option<effect::PreparedPanicReservation>,
) -> Result<(), CloseFault> {
    match std::panic::AssertUnwindSafe(sqlx::TursoTransactionManager::begin_owned_with_mode(
        connection, mode,
    ))
    .catch_unwind()
    .await
    {
        Ok(result) => result.map_err(|error| CloseFault::Sql(SqlError::Provider(error))),
        Err(panic) => Err(CloseFault::Defect(capture_panic(diagnostic, panic))),
    }
}
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Begin a nested savepoint and capture a provider panic when present.
async fn begin_savepoint_fault_with(
    connection: &mut TursoConnection,
    diagnostic: &mut Option<effect::PreparedPanicReservation>,
) -> Result<(), CloseFault> {
    match std::panic::AssertUnwindSafe(sqlx::TursoTransactionManager::begin_owned_savepoint(
        connection,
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
        let loan = SessionLoan::try_new(&checkout.entry)?;
        let mut state = PreparedStateGuard::try_lock(checkout.entry.try_clone()?)?;
        state.guard.quota = checkout.quota.take();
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

    #[test]
    /// Verify `PreparedSqlSessionPool::partition_demand` sizes a fresh partition exactly with zero startup `Arc`s.
    fn prepared_session_pool_partition_demand_is_exact_and_arc_free() -> Result<(), MemoryError> {
        let region = RegionId(0);
        let capacity = PreparedSqlSessionCapacity {
            sessions: 3,
            frames_per_session: 4,
        };
        let demand = capacity.demand()?;
        assert_eq!(demand.state_controls, 0);
        assert_eq!(demand.busy_controls, 0);
        assert_eq!(
            demand.partition_bytes,
            PreparedSqlSessionPool::partition_demand(capacity)?
        );
        let control = MemoryPlan::new(
            Bytes::new(0),
            &[Partition {
                id: region,
                capacity: Bytes::new(0),
            }],
        )?
        .metadata(region)?
        .control_layout_in::<std::alloc::Global>()?;
        let total = Bytes::new(control.size()).checked_add(demand.partition_bytes)?;
        let memory = MemoryPlan::new(
            total,
            &[Partition {
                id: region,
                capacity: total,
            }],
        )?
        .metadata(region)?
        .prepare()?;
        let pool = crate::sql! {
            prepared_session_pool;
            memory: memory,
            region: region,
            capacity: capacity,
        }?;
        let c1 = pool.checkout()?;
        let c2 = pool.checkout()?;
        let c3 = pool.checkout()?;
        assert!(matches!(pool.checkout(), Err(MemoryError::NoSlot)));
        drop((c1, c2, c3));
        Ok(())
    }
}
