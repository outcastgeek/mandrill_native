//! `SQLx` connection ownership over native Turso handles.
//!
//! Transaction depth and pending rollback state remain attached across native
//! access, pool reuse, and migration operations; deferred rollback settles before reuse.

use std::{
    fmt, future,
    marker::PhantomData,
    ops::{Deref, DerefMut},
};

#[cfg(feature = "migrate")]
use std::{
    fs,
    hash::{DefaultHasher, Hash, Hasher},
    path::PathBuf,
};

use sqlx_core::{
    common::StatementCache, connection::Connection, error::Error, statement::Statement,
    transaction::Transaction,
};

use crate::{Turso, TursoStatement, driver::TursoDriverConnection, options::TursoConnectOptions};

#[cfg(feature = "migrate")]
use crate::TursoDatabaseTarget;

/// Native `SQLx` result stream whose caller retains exclusive connection ownership.
type OwnedCursorItems = futures_core::stream::BoxStream<
    'static,
    Result<either::Either<crate::TursoQueryResult, crate::TursoRow>, Error>,
>;

/// `SQLx` connection handle for Turso databases
pub struct TursoConnection {
    /// Connection configuration retained for native error redaction and subsequent operations.
    options: TursoConnectOptions,
    /// Native connection retained under adapter transaction and pool ownership.
    raw: turso::Connection,
    #[cfg(feature = "sync")]
    /// Optional sync database owner retained for remote synchronization operations.
    sync: Option<turso::sync::Database>,
    /// Connection-local bounded prepared statement cache.
    statements: StatementCache<TursoStatement>,
    /// Reusable native statement for connection health pings without consuming statement-cache slots.
    ping_statement: Option<turso::Statement>,
    /// Logical depth and deferred rollback bookkeeping coupled to this native connection.
    transaction_state: TransactionState,
    #[cfg(feature = "migrate")]
    /// Open lock file retained for the active migration authority.
    migration_lock: Option<fs::File>,
}

impl fmt::Debug for TursoConnection {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TursoConnection")
            .field("options", &self.options)
            .field("transaction_state", &self.transaction_state)
            .finish_non_exhaustive()
    }
}

#[derive(Debug, Default)]
/// `SQLx` depth, native outer-transaction boundary, and deferred rollback/failure tracking.
struct TransactionState {
    /// Effective active transaction/savepoint depth including any native outer boundary.
    depth: usize,
    /// Depth floor owned by a native transaction rather than `SQLx`.
    native_outer_depth: usize,
    // Drops schedule consecutive depths in descending order. Every operation
    // drains this interval before beginning or explicitly settling a transaction.
    /// Deepest dropped transaction still requiring native rollback before reuse.
    pending_rollback_depth: Option<usize>,
    /// Permanent reuse refusal after failed or inconsistent native settlement.
    rollback_failed: bool,
    #[cfg(feature = "migrate")]
    /// Whether migration work currently owns the lock across native execution.
    migration_operation_active: bool,
}

impl TransactionState {
    /// Observe effective `SQLx` depth, including a native-owned outer transaction.
    const fn depth(&self) -> usize {
        self.depth
    }

    /// Advance tracking after successful native transaction or savepoint creation.
    const fn increment_depth(&mut self) {
        self.depth += 1;
    }

    /// Reduce `SQLx`-owned depth without settling a native-owned outer transaction.
    const fn decrement_depth(&mut self) {
        if self.depth > self.native_outer_depth {
            self.depth -= 1;
        }
    }

    /// Initialize tracking with depth one owned by a live native transaction.
    fn with_native_outer_transaction() -> Self {
        Self {
            depth: 1,
            native_outer_depth: 1,
            ..Self::default()
        }
    }

    /// Return the depth floor retained by the native transaction owner.
    const fn native_outer_depth(&self) -> usize {
        self.native_outer_depth
    }

    /// Mark a newly transferred native outer transaction as the current depth floor.
    const fn adopt_native_outer_transaction(&mut self) {
        self.depth = 1;
        self.native_outer_depth = 1;
    }

    /// Remember dropped transaction depth and decrement logical ownership without issuing SQL yet.
    fn mark_rollback_needed(&mut self) {
        if self.depth <= self.native_outer_depth {
            return;
        }

        self.pending_rollback_depth.get_or_insert(self.depth);
        self.decrement_depth();
    }

    /// Take the next deepest deferred rollback while retaining any remaining outer cleanup.
    fn pop_pending_rollback(&mut self) -> Option<usize> {
        let depth = self.pending_rollback_depth?;
        self.pending_rollback_depth = depth.checked_sub(1).filter(|next| *next > self.depth);
        Some(depth)
    }

    /// Report whether prior cleanup made the connection unsafe to reuse.
    const fn has_failed_rollback(&self) -> bool {
        self.rollback_failed
    }

    /// Permanently mark failed native settlement so later adapter operations refuse reuse.
    const fn mark_rollback_failed(&mut self) {
        self.rollback_failed = true;
        self.pending_rollback_depth = None;
    }
}

impl TursoConnection {
    /// Open an owned native cursor while the caller retains exclusive connection authority.
    ///
    /// The cursor owns native statement/row state, but does not own this `SQLx`
    /// lease. The caller must keep this connection unavailable to other work
    /// until the cursor is dropped. This is the execution kernel's scoped
    /// streaming boundary; unrestricted native handle clones remain private.
    ///
    /// # Errors
    /// Returns a native preparation, execution, binding, or pending rollback error while opening the cursor.
    pub async fn owned_cursor(
        &mut self,
        sql: sqlx_core::sql_str::SqlStr,
        arguments: Option<crate::TursoArguments>,
    ) -> Result<OwnedCursorItems, Error> {
        self.fetch_many_sql(sql, true, arguments).await
    }

    /// Open an owned cursor that yields each row before fetching the next.
    /// Argument-free multiple commands execute sequentially as the stream is
    /// consumed; a later error can follow earlier results. The caller retains
    /// exclusive connection ownership until the stream is destroyed. Native
    /// statement, row, value and parser allocations remain separate.
    ///
    /// # Errors
    /// Returns a native preparation, binding, or pending rollback error while opening the cursor. Later execution errors are yielded by the stream.
    pub async fn owned_incremental_cursor(
        &mut self,
        sql: sqlx_core::sql_str::SqlStr,
        arguments: Option<crate::TursoArguments>,
    ) -> Result<OwnedCursorItems, Error> {
        self.fetch_many_incremental(sql, arguments).await
    }

    /// Incremental cursor backed by prepared retained rows. Native SDK and VM allocations remain separate.
    ///
    /// # Errors
    /// Returns a native cursor setup or pending rollback error. Prepared row failures are yielded by the stream.
    pub async fn owned_incremental_cursor_prepared(
        &mut self,
        sql: sqlx_core::sql_str::SqlStr,
        arguments: Option<crate::TursoArguments>,
        pool: std::sync::Arc<crate::PreparedTursoRowsPool>,
    ) -> Result<
        futures_core::stream::BoxStream<
            'static,
            Result<
                either::Either<crate::TursoQueryResult, crate::TursoRow>,
                crate::PreparedTursoCursorError,
            >,
        >,
        Error,
    > {
        self.fetch_many_incremental_prepared(sql, arguments, pool)
            .await
    }

    /// Incremental cursor with its first prepared row already reserved.
    ///
    /// # Errors
    /// Returns a native cursor setup or pending rollback error. Prepared row failures are yielded by the stream.
    pub async fn owned_incremental_cursor_reserved(
        &mut self,
        sql: sqlx_core::sql_str::SqlStr,
        arguments: Option<crate::TursoArguments>,
        reservation: crate::PreparedTursoCursorReservation,
    ) -> Result<
        futures_core::stream::BoxStream<
            'static,
            Result<
                either::Either<crate::TursoQueryResult, crate::TursoRow>,
                crate::PreparedTursoCursorError,
            >,
        >,
        Error,
    > {
        self.fetch_many_incremental_reserved(sql, arguments, reservation)
            .await
    }

    /// Resolve every transaction before disposing an exclusively transferred owner.
    ///
    /// This drains `SQLx`'s pending rollback first, then awaits native rollback for
    /// any remaining transaction, including an adopted native outer transaction.
    /// Only a connection's disposing owner may call this: lifetime-bound borrowed
    /// native transactions retain their caller's outer commit/rollback authority.
    /// A failure means state is unresolved and the owner must not return to a pool.
    ///
    /// # Errors
    /// Returns a native error if pending rollback, autocommit inspection, or rollback fails.
    pub async fn settle_owned(&mut self) -> Result<(), Error> {
        self.clear_pending_rollback().await?;
        if !self
            .raw
            .is_autocommit()
            .map_err(crate::executor::map_turso_error)?
        {
            self.raw
                .execute("ROLLBACK", ())
                .await
                .map_err(crate::executor::map_turso_error)?;
        }
        self.transaction_state = TransactionState::default();
        Ok(())
    }

    /// Wrap a newly initialized native connection with empty `SQLx` transaction and cache state.
    pub(crate) fn new(options: TursoConnectOptions, connection: TursoDriverConnection) -> Self {
        Self::new_with_transaction_state(options, connection, TransactionState::default())
    }

    /// Attach supplied transaction tracking and initialize connection-local cache and migration state.
    fn new_with_transaction_state(
        options: TursoConnectOptions,
        connection: TursoDriverConnection,
        transaction_state: TransactionState,
    ) -> Self {
        Self {
            statements: StatementCache::new(options.get_statement_cache_capacity()),
            ping_statement: None,
            options,
            raw: connection.raw,
            #[cfg(feature = "sync")]
            sync: connection.sync,
            transaction_state,
            #[cfg(feature = "migrate")]
            migration_lock: None,
        }
    }

    /// Adopts an existing native Turso connection for `SQLx` use.
    ///
    /// # Errors
    /// Returns the native error if autocommit state cannot be inspected.
    pub fn from_native_connection(connection: turso::Connection) -> Result<Self, Error> {
        let transaction_state = if connection
            .is_autocommit()
            .map_err(crate::executor::map_turso_error)?
        {
            TransactionState::default()
        } else {
            TransactionState::with_native_outer_transaction()
        };
        Ok(Self::new_with_transaction_state(
            TursoConnectOptions::for_native_handle(),
            TursoDriverConnection {
                raw: connection,
                #[cfg(feature = "sync")]
                sync: None,
            },
            transaction_state,
        ))
    }

    /// Adopts an existing native sync connection together with its database owner.
    #[cfg(feature = "sync")]
    ///
    /// # Errors
    /// Returns the native error if autocommit state cannot be inspected.
    pub fn from_native_sync_parts(
        database: turso::sync::Database,
        connection: turso::Connection,
    ) -> Result<Self, Error> {
        let transaction_state = if connection
            .is_autocommit()
            .map_err(crate::executor::map_turso_error)?
        {
            TransactionState::default()
        } else {
            TransactionState::with_native_outer_transaction()
        };
        Ok(Self::new_with_transaction_state(
            TursoConnectOptions::from_native_sync_database(database.clone()),
            TursoDriverConnection {
                raw: connection,
                sync: Some(database),
            },
            transaction_state,
        ))
    }

    /// Creates a lifetime-bound `SQLx` executor for an open native transaction.
    /// `SQLx` transactions started through this executor are savepoints; the
    /// native transaction remains the owner of the outer commit or rollback.
    #[must_use]
    pub fn from_native_transaction<'transaction>(
        transaction: &'transaction turso::transaction::Transaction<'_>,
    ) -> TursoNativeTransaction<'transaction> {
        let connection = Self::new_with_transaction_state(
            TursoConnectOptions::for_native_handle(),
            TursoDriverConnection {
                raw: turso::Connection::clone(transaction),
                #[cfg(feature = "sync")]
                sync: None,
            },
            TransactionState::with_native_outer_transaction(),
        );
        TursoNativeTransaction {
            connection,
            native_transaction: PhantomData,
        }
    }

    /// Executes one native Turso statement on this checked-out connection.
    ///
    /// The adapter completes pending `SQLx` transaction cleanup first and keeps
    /// the native handle private, so a clone or statement cannot outlive the
    /// `SQLx` connection and later race a pool borrower. Use
    /// [`Self::into_native_connection`] when unrestricted native access is
    /// required.
    ///
    /// # Errors
    /// Returns a native execution, parameter conversion, or pending rollback error.
    pub async fn native_execute(
        &mut self,
        sql: impl AsRef<str>,
        params: impl turso::IntoParams,
    ) -> Result<u64, Error> {
        self.clear_pending_rollback().await?;
        self.raw
            .execute(sql, params)
            .await
            .map_err(crate::executor::map_turso_error)
    }

    /// Executes native Turso batch SQL on this checked-out connection.
    ///
    /// # Errors
    /// Returns a native batch execution or pending rollback error.
    pub async fn native_execute_batch(&mut self, sql: impl AsRef<str>) -> Result<(), Error> {
        self.clear_pending_rollback().await?;
        self.raw
            .execute_batch(sql)
            .await
            .map_err(crate::executor::map_turso_error)
    }

    /// Executes native Turso batch statements on this checked-out connection.
    ///
    /// # Errors
    /// Returns a native batch execution, parameter conversion, or pending rollback error.
    pub async fn native_batch<I>(&mut self, statements: I) -> Result<Vec<turso::BatchResult>, Error>
    where
        I: IntoIterator,
        I::Item: turso::IntoBatchStatement,
    {
        self.clear_pending_rollback().await?;
        self.raw
            .batch(statements)
            .await
            .map_err(crate::executor::map_turso_error)
    }

    /// Executes an atomic native Turso batch on this checked-out connection.
    ///
    /// # Errors
    /// Returns a native transactional batch execution, parameter conversion, or pending rollback error.
    pub async fn native_transactional_batch<I>(
        &mut self,
        statements: I,
        behavior: turso::transaction::TransactionBehavior,
    ) -> Result<Vec<turso::BatchResult>, Error>
    where
        I: IntoIterator,
        I::Item: turso::IntoBatchStatement,
    {
        self.clear_pending_rollback().await?;
        self.raw
            .transactional_batch(statements, behavior)
            .await
            .map_err(crate::executor::map_turso_error)
    }

    /// Transfers the native connection out of this `SQLx` connection after
    /// completing pending `SQLx` transaction cleanup.
    ///
    /// # Errors
    /// Returns a pending rollback error before transferring the native connection.
    pub async fn into_native_connection(mut self) -> Result<turso::Connection, Error> {
        self.clear_pending_rollback().await?;
        Ok(self.raw)
    }

    /// Transfers a sync-backed native connection and its retained database owner together.
    #[cfg(feature = "sync")]
    ///
    /// # Errors
    /// Returns a pending rollback error, or an unsupported-operation error if this connection has no sync database.
    pub async fn into_native_sync_parts(
        mut self,
    ) -> Result<(turso::sync::Database, turso::Connection), Error> {
        self.clear_pending_rollback().await?;
        let database = self.sync.take().ok_or_else(|| {
            crate::error::unsupported_sqlx("native sync transfer from a local Turso connection")
        })?;
        Ok((database, self.raw))
    }

    /// Observe the effective `SQLx` transaction/savepoint depth.
    pub(crate) const fn transaction_depth(&self) -> usize {
        self.transaction_state.depth()
    }

    /// Record successful native begin or savepoint creation.
    pub(crate) const fn increment_transaction_depth(&mut self) {
        self.transaction_state.increment_depth();
    }

    /// Record settlement without crossing a borrowed native outer transaction boundary.
    pub(crate) const fn decrement_transaction_depth(&mut self) {
        self.transaction_state.decrement_depth();
    }

    /// Return the outer depth owned by the native transaction rather than `SQLx`.
    pub(crate) const fn native_outer_transaction_depth(&self) -> usize {
        self.transaction_state.native_outer_depth()
    }

    /// Queue rollback for a dropped `SQLx` transaction while preserving native outer ownership.
    pub(crate) fn mark_rollback_needed(&mut self) {
        self.transaction_state.mark_rollback_needed();
    }

    /// Settle deferred rollback and validate native autocommit state before further adapter operations.
    pub(crate) async fn clear_pending_rollback(&mut self) -> Result<(), Error> {
        if self.transaction_state.has_failed_rollback() {
            return Err(Error::WorkerCrashed);
        }

        #[cfg(feature = "migrate")]
        if self.migration_lock.is_some() && !self.transaction_state.migration_operation_active {
            self.release_migration_lock()?;
        }

        while let Some(depth) = self.transaction_state.pop_pending_rollback() {
            let sql = sqlx_core::transaction::rollback_ansi_transaction_sql(depth);
            if let Err(error) = self.raw().execute(sql.as_str(), ()).await {
                if depth == 1 && rollback_error_is_inactive_transaction(&error) {
                    continue;
                }

                self.transaction_state.mark_rollback_failed();
                return Err(crate::executor::map_turso_error(error));
            }
        }

        let is_autocommit = self
            .raw
            .is_autocommit()
            .map_err(crate::executor::map_turso_error)?;
        if self.transaction_state.depth() > 0 && is_autocommit {
            self.transaction_state.mark_rollback_failed();
            return Err(Error::Protocol(
                "native transaction control ended an active SQLx transaction".to_owned(),
            ));
        }
        if self.transaction_state.depth() == 0 && !is_autocommit {
            self.transaction_state.adopt_native_outer_transaction();
        }

        Ok(())
    }

    #[cfg(feature = "migrate")]
    /// Acquire the database's file lock outside a transaction using a blocking worker.
    pub(crate) async fn acquire_migration_lock(&mut self) -> Result<(), Error> {
        self.clear_pending_rollback().await?;
        if self.transaction_state.depth() != 0 {
            return Err(Error::Protocol(
                "cannot acquire the migration lock inside an active transaction".to_owned(),
            ));
        }

        let path = migration_lock_path(&self.options)?;
        let file = tokio::task::spawn_blocking(move || {
            let file = fs::OpenOptions::new()
                .create(true)
                .truncate(false)
                .read(true)
                .write(true)
                .open(path)?;
            fs::File::lock(&file)?;
            Ok::<_, std::io::Error>(file)
        })
        .await
        .map_err(|error| Error::Protocol(format!("migration lock task failed: {error}")))??;
        self.migration_lock = Some(file);
        Ok(())
    }

    #[cfg(feature = "migrate")]
    /// Unlock and retire the retained migration lock file, propagating unlock errors.
    pub(crate) fn release_migration_lock(&mut self) -> Result<(), Error> {
        if let Some(file) = self.migration_lock.take() {
            fs::File::unlock(&file).map_err(Error::Io)?;
        }
        Ok(())
    }

    #[cfg(feature = "migrate")]
    /// Mark a migration operation so deferred rollback does not release its active file lock.
    pub(crate) const fn begin_migration_operation(&mut self) {
        self.transaction_state.migration_operation_active = self.migration_lock.is_some();
    }

    #[cfg(feature = "migrate")]
    /// End the guarded migration operation while retaining explicit lock ownership.
    pub(crate) const fn end_migration_operation(&mut self) {
        self.transaction_state.migration_operation_active = false;
    }

    /// Returns the options used to create this connection
    pub const fn options(&self) -> &TursoConnectOptions {
        &self.options
    }

    /// Borrow the native connection without transferring transaction or pool ownership.
    pub(crate) const fn raw(&self) -> &turso::Connection {
        &self.raw
    }

    /// Pushes local sync changes to the configured remote
    #[cfg(feature = "sync")]
    ///
    /// # Errors
    /// Returns an unsupported-operation error for a local connection, or the native sync push error.
    pub async fn sync_push(&self) -> Result<(), Error> {
        self.sync_database()?
            .push()
            .await
            .map_err(|error| crate::executor::map_turso_error_with_options(error, &self.options))
    }

    /// Pulls remote sync changes and applies them locally
    #[cfg(feature = "sync")]
    ///
    /// # Errors
    /// Returns an unsupported-operation error for a local connection, or the native sync pull error.
    pub async fn sync_pull(&self) -> Result<bool, Error> {
        self.sync_database()?
            .pull()
            .await
            .map_err(|error| crate::executor::map_turso_error_with_options(error, &self.options))
    }

    /// Checkpoints the synced database WAL
    #[cfg(feature = "sync")]
    ///
    /// # Errors
    /// Returns an unsupported-operation error for a local connection, or the native checkpoint error.
    pub async fn sync_checkpoint(&self) -> Result<(), Error> {
        self.sync_database()?
            .checkpoint()
            .await
            .map_err(|error| crate::executor::map_turso_error_with_options(error, &self.options))
    }

    /// Returns synced database statistics
    #[cfg(feature = "sync")]
    ///
    /// # Errors
    /// Returns an unsupported-operation error for a local connection, or the native statistics error.
    pub async fn sync_stats(&self) -> Result<turso::sync::DatabaseSyncStats, Error> {
        self.sync_database()?
            .stats()
            .await
            .map_err(|error| crate::executor::map_turso_error_with_options(error, &self.options))
    }

    #[cfg(feature = "sync")]
    /// Borrow retained native sync ownership or report that this connection is local-only.
    fn sync_database(&self) -> Result<&turso::sync::Database, Error> {
        self.sync
            .as_ref()
            .ok_or_else(|| crate::error::unsupported_sqlx("non-sync Turso connections"))
    }

    /// Returns the native synced database owner used by this connection.
    #[cfg(feature = "sync")]
    pub const fn native_sync_database(&self) -> Option<&turso::sync::Database> {
        self.sync.as_ref()
    }

    /// Borrow a reusable native prepared statement from the connection-local cache.
    pub(crate) fn cached_statement_ref(&mut self, sql: &str) -> Option<&TursoStatement> {
        self.statements.get_mut(sql).map(|statement| &*statement)
    }

    /// Retrieve a reusable native prepared statement from the connection-local cache.
    pub(crate) fn cached_statement(&mut self, sql: &str) -> Option<TursoStatement> {
        self.cached_statement_ref(sql).cloned()
    }

    /// Report whether connection-local statement caching is enabled.
    pub(crate) fn statement_cache_enabled(&self) -> bool {
        self.statements.is_enabled()
    }

    /// Retain statement metadata and its native handle within the configured cache bound.
    pub(crate) fn cache_statement(&mut self, statement: &TursoStatement) {
        if self.statements.is_enabled() {
            self.statements
                .insert(statement.sql().as_str(), statement.clone());
        }
    }

    /// Store an already-constructed statement under its SQL key when caching is enabled.
    pub(crate) fn insert_cached_statement(&mut self, sql: &str, statement: TursoStatement) {
        if self.statements.is_enabled() {
            self.statements.insert(sql, statement);
        }
    }
}

#[cfg(feature = "migrate")]
/// Derive the file-backed migration lock path and reject targets without a stable file location.
fn migration_lock_path(options: &TursoConnectOptions) -> Result<PathBuf, Error> {
    match options.target() {
        TursoDatabaseTarget::File(path) => {
            let canonical = fs::canonicalize(path).map_err(Error::Io)?;
            let mut lock_path = canonical.as_os_str().to_owned();
            lock_path.push(".sqlx-migrate.lock");
            Ok(PathBuf::from(lock_path))
        }
        TursoDatabaseTarget::Memory { name } => {
            let mut hasher = DefaultHasher::new();
            name.hash(&mut hasher);
            Ok(std::env::temp_dir().join(format!(
                "sqlx-turso-memory-{:016x}.migrate.lock",
                hasher.finish()
            )))
        }
    }
}

/// `SQLx` executor tied to the lifetime of an open native Turso transaction.
pub struct TursoNativeTransaction<'transaction> {
    /// Adapter connection borrowing the live native transaction.
    connection: TursoConnection,
    /// Native transaction owner whose lifetime bounds the adapter view.
    native_transaction: PhantomData<&'transaction ()>,
}

impl Deref for TursoNativeTransaction<'_> {
    type Target = TursoConnection;

    fn deref(&self) -> &Self::Target {
        &self.connection
    }
}

impl DerefMut for TursoNativeTransaction<'_> {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.connection
    }
}

/// Recognize native errors indicating an already inactive outer transaction during deferred cleanup.
fn rollback_error_is_inactive_transaction(error: &turso::Error) -> bool {
    error
        .to_string()
        .contains("cannot rollback - no transaction is active")
}

impl Connection for TursoConnection {
    type Database = Turso;
    type Options = TursoConnectOptions;

    fn close(self) -> impl std::future::Future<Output = Result<(), Error>> + Send {
        futures_util::FutureExt::map(std::future::ready(self), |connection| {
            drop(connection);
            Ok(())
        })
    }

    fn close_hard(self) -> impl std::future::Future<Output = Result<(), Error>> + Send {
        futures_util::FutureExt::map(std::future::ready(self), |connection| {
            drop(connection);
            Ok(())
        })
    }

    async fn ping(&mut self) -> Result<(), Error> {
        self.clear_pending_rollback().await?;
        let mut statement = match self.ping_statement.take() {
            Some(statement) if statement.reset().is_ok() => statement,
            Some(_) | None => self
                .raw
                .prepare("SELECT 1")
                .await
                .map_err(crate::executor::map_turso_error)?,
        };
        let mut rows = statement
            .query(())
            .await
            .map_err(crate::executor::map_turso_error)?;
        let _ = rows
            .next()
            .await
            .map_err(crate::executor::map_turso_error)?;
        drop(rows);
        statement
            .reset()
            .map_err(crate::executor::map_turso_error)?;
        self.ping_statement = Some(statement);
        Ok(())
    }

    async fn begin(&mut self) -> Result<Transaction<'_, Self::Database>, Error> {
        Transaction::begin(self, None).await
    }

    fn shrink_buffers(&mut self) {}

    async fn flush(&mut self) -> Result<(), Error> {
        self.clear_pending_rollback().await?;
        self.raw
            .cacheflush()
            .map_err(crate::executor::map_turso_error)
    }

    fn should_flush(&self) -> bool {
        false
    }

    fn cached_statements_size(&self) -> usize
    where
        Self::Database: sqlx_core::database::HasStatementCache,
    {
        self.statements.len()
    }

    fn clear_cached_statements(&mut self) -> impl Future<Output = Result<(), Error>> + Send + '_
    where
        Self::Database: sqlx_core::database::HasStatementCache,
    {
        self.statements.clear();
        self.ping_statement = None;
        future::ready(Ok(()))
    }
}

impl AsRef<TursoConnectOptions> for TursoConnection {
    fn as_ref(&self) -> &TursoConnectOptions {
        &self.options
    }
}
