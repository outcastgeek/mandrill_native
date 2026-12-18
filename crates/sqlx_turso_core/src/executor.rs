//! Native statement execution, batch traversal, and incremental prepared cursor capture.
//!
//! Returned streams own execution state; prepared cursors additionally retain
//! physical row backing and report capacity failures separately from native errors.

use crate::prepared_rows::metadata::ColumnStorage;
use std::{collections::HashSet, sync::Arc};

use either::Either;
use futures_core::{future::BoxFuture, stream::BoxStream};
use futures_util::{FutureExt, StreamExt, TryStreamExt, stream};
use sqlx_core::{
    column::Column,
    connection::LogSettings,
    error::Error,
    executor::{Execute, Executor},
    logger::QueryLogger,
    sql_str::{AssertSqlSafe, SqlSafeStr, SqlStr},
    statement::Statement,
};
use turso_parser::{lexer::Lexer, parser::Parser, token::TokenType};

use crate::{
    PreparedTursoCursorReservation, PreparedTursoRowError, PreparedTursoRowMemoryError,
    PreparedTursoRowsPool, Turso, TursoArguments, TursoColumn, TursoConnection, TursoQueryResult,
    TursoRow, TursoStatement, TursoValue, error::unsupported_sqlx,
};

/// Native cursor error preserving actual prepared row backing refusal.
#[derive(Debug)]
pub enum PreparedTursoCursorError {
    /// Native preparation or execution failed through the `SQLx` error boundary.
    Native(
        /// Native preparation or execution diagnostic.
        Error,
    ),
    /// Prepared cursor backing admission or row capture exceeded its physical resources.
    Memory(
        /// Reason cursor backing or captured row storage was refused.
        PreparedTursoRowMemoryError,
    ),
}
impl std::fmt::Display for PreparedTursoCursorError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Native(e) => e.fmt(f),
            Self::Memory(e) => e.fmt(f),
        }
    }
}
impl std::error::Error for PreparedTursoCursorError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Native(e) => Some(e),
            Self::Memory(e) => Some(e),
        }
    }
}
impl From<Error> for PreparedTursoCursorError {
    fn from(e: Error) -> Self {
        Self::Native(e)
    }
}
/// Map prepared backing errors into `SQLx` IO categories for the ordinary executor interface.
fn ordinary_error(e: PreparedTursoCursorError) -> Error {
    match e {
        PreparedTursoCursorError::Native(e) => e,
        PreparedTursoCursorError::Memory(error) => {
            let kind = match error {
                PreparedTursoRowMemoryError::NoSlot => std::io::ErrorKind::WouldBlock,
                PreparedTursoRowMemoryError::Capacity | PreparedTursoRowMemoryError::Allocation => {
                    std::io::ErrorKind::OutOfMemory
                }
                PreparedTursoRowMemoryError::ArithmeticOverflow => std::io::ErrorKind::InvalidData,
            };
            Error::Io(std::io::Error::from(kind))
        }
    }
}

/// Internal state of an unboxed prepared incremental cursor.
#[expect(
    clippy::large_enum_variant,
    reason = "intentionally unboxed to avoid global-heap allocation per prepared cursor"
)]
enum PreparedCursorState {
    /// Active incremental statement/row traversal retaining prepared row backing.
    Active(IncrementalState),
    /// Prepared row backing error surfaced on the first pull without heap-boxing a stream.
    DeferredError(Option<PreparedTursoCursorError>),
    /// Exhausted or settled cursor state.
    Done,
}

/// Unboxed owned prepared cursor retaining row/result state and typed backing failures.
///
/// Unlike [`BoxStream`], polling through [`Self::try_next`] requires zero heap boxing per cursor.
pub struct PreparedTursoCursorStream {
    /// Active traversal state or deferred prepared backing refusal.
    state: PreparedCursorState,
}

impl PreparedTursoCursorStream {
    /// Pull the next statement result or prepared row without boxing the stream future.
    ///
    /// # Errors
    /// Returns a native execution error or a typed prepared row backing refusal.
    pub async fn try_next(
        &mut self,
    ) -> Result<Option<Either<TursoQueryResult, TursoRow>>, PreparedTursoCursorError> {
        let state = std::mem::replace(&mut self.state, PreparedCursorState::Done);
        match state {
            PreparedCursorState::Done => Ok(None),
            PreparedCursorState::DeferredError(error) => error.map_or(Ok(None), Err),
            PreparedCursorState::Active(incremental) => match incremental.next().await? {
                Some((item, next)) => {
                    self.state = PreparedCursorState::Active(next);
                    Ok(Some(item))
                }
                None => Ok(None),
            },
        }
    }

    /// Wrap this unboxed cursor in an unboxed [`futures_core::Stream`] without heap boxing.
    pub fn into_stream(
        self,
    ) -> impl futures_core::Stream<
        Item = Result<Either<TursoQueryResult, TursoRow>, PreparedTursoCursorError>,
    > + Send
    + 'static {
        stream::try_unfold(self, |mut cursor| async move {
            Ok(cursor.try_next().await?.map(|item| (item, cursor)))
        })
    }
}

/// Return native open failures immediately while surfacing prepared capacity refusal on first pull.
fn prepared_open(
    state: Result<IncrementalState, PreparedTursoCursorError>,
) -> Result<PreparedTursoCursorStream, Error> {
    match state {
        Ok(state) => Ok(PreparedTursoCursorStream {
            state: PreparedCursorState::Active(state),
        }),
        Err(PreparedTursoCursorError::Native(error)) => Err(error),
        Err(error @ PreparedTursoCursorError::Memory(_)) => Ok(PreparedTursoCursorStream {
            state: PreparedCursorState::DeferredError(Some(error)),
        }),
    }
}

/// Single-statement preparation result versus multi-statement batch commands.
enum PreparedQuery {
    /// Prepared single statement paired with its shared column snapshot.
    Single(
        /// Prepared native Turso statement.
        turso::Statement,
        /// Shared immutable column metadata for this statement.
        ColumnStorage,
    ),
    /// Parsed multi-statement batch commands executed sequentially.
    Batch(
        /// Parsed SQL statements in execution order.
        Vec<String>,
    ),
}

/// Wrap an opened fetch state in an unboxed stream without double-boxing.
pub fn fetch_many_stream(
    state: FetchState,
) -> impl futures_core::Stream<Item = Result<Either<TursoQueryResult, TursoRow>, Error>> + Send + 'static
{
    stream::try_unfold(state, |state| async move {
        state.next(true, None, None).await.map_err(ordinary_error)
    })
}

/// Bind optional positional arguments and start executing a prepared native statement.
async fn query_statement(
    statement: &mut turso::Statement,
    arguments: Option<TursoArguments>,
) -> Result<turso::Rows, Error> {
    match arguments {
        Some(arguments) => statement
            .query(turso::params::Params::Positional(
                arguments.into_turso_values(),
            ))
            .await
            .map_err(map_turso_error),
        None => statement.query(()).await.map_err(map_turso_error),
    }
}

/// Decode every cell of a native row into ordinary adapter storage using shared columns.
fn decode_ordinary_row(row: &turso::Row, columns: ColumnStorage) -> Result<TursoRow, Error> {
    let mut values = Vec::with_capacity(columns.len());
    for (index, column) in columns.iter().enumerate() {
        values.push(
            TursoValue::from_turso(row.get_value(index).map_err(map_turso_error)?)
                .with_type_info(column.type_info().clone()),
        );
    }
    Ok(TursoRow::with_shared_columns(columns, values))
}

impl TursoConnection {
    /// Resolve a query from the statement cache, split multi-statement batches, or prepare and cache it.
    async fn resolve_query(
        &mut self,
        sql: &SqlStr,
        persistent: bool,
    ) -> Result<PreparedQuery, Error> {
        if persistent
            && let Some((statement, columns)) = self
                .cached_statement_ref(sql.as_str())
                .and_then(TursoStatement::raw_and_columns)
        {
            return Ok(PreparedQuery::Single(statement, columns));
        }

        let commands = parse_batch_commands_if_needed(sql.as_str())?;
        if commands.len() > 1 {
            return Ok(PreparedQuery::Batch(commands));
        }

        let statement = self
            .raw()
            .prepare(sql.as_str())
            .await
            .map_err(map_turso_error)?;
        let columns = ColumnStorage::ordinary(turso_columns(&statement.columns()));
        if persistent && self.statement_cache_enabled() {
            let entry = TursoStatement::with_raw(sql.clone(), columns.clone(), statement.clone());
            self.insert_cached_statement(sql.as_str(), entry);
        }

        Ok(PreparedQuery::Single(statement, columns))
    }

    /// Clear deferred rollback and open an unboxed single-statement or batch fetch state.
    pub(crate) async fn open_fetch_many_state(
        &mut self,
        sql: SqlStr,
        persistent: bool,
        arguments: Option<TursoArguments>,
    ) -> Result<FetchState, Error> {
        self.clear_pending_rollback().await?;

        let logger = QueryLogger::new(sql.clone(), self.options().log_settings().clone());
        let (mut statement, columns) = match self.resolve_query(&sql, persistent).await? {
            PreparedQuery::Batch(commands) => {
                if arguments.is_some() {
                    return Err(unsupported_sqlx("Turso SQLx batch query arguments"));
                }

                let items = self.execute_batch_sql(commands, logger).await?;
                return Ok(FetchState::Batch(items.into_iter()));
            }
            PreparedQuery::Single(statement, columns) => (statement, columns),
        };

        let rows = query_statement(&mut statement, arguments).await?;
        let connection = self.raw().clone();

        Ok(FetchState::Rows {
            rows,
            statement,
            connection,
            columns,
            pending_row: None,
            logger,
        })
    }

    /// Clear deferred rollback and fetch at most one row without stream boxing or row lookahead.
    pub(crate) async fn fetch_optional_sql(
        &mut self,
        sql: SqlStr,
        persistent: bool,
        arguments: Option<TursoArguments>,
    ) -> Result<Option<TursoRow>, Error> {
        self.clear_pending_rollback().await?;

        let mut logger = QueryLogger::new(sql.clone(), self.options().log_settings().clone());
        let (mut statement, columns) = match self.resolve_query(&sql, persistent).await? {
            PreparedQuery::Batch(commands) => {
                if arguments.is_some() {
                    return Err(unsupported_sqlx("Turso SQLx batch query arguments"));
                }

                let items = self.execute_batch_sql(commands, logger).await?;
                return Ok(items.into_iter().find_map(Either::right));
            }
            PreparedQuery::Single(statement, columns) => (statement, columns),
        };

        let mut rows = query_statement(&mut statement, arguments).await?;
        let Some(row) = rows.next().await.map_err(map_turso_error)? else {
            logger.increase_rows_affected(statement.n_change());
            return Ok(None);
        };
        logger.increment_rows_returned();
        let result_row = decode_ordinary_row(&row, columns)?;
        drop(rows);
        let _ = statement.reset();
        drop(statement);
        drop(logger);
        Ok(Some(result_row))
    }

    /// Clear deferred rollback and open an owned stream yielding all statement results and rows.
    pub(crate) async fn fetch_many_sql(
        &mut self,
        sql: SqlStr,
        persistent: bool,
        arguments: Option<TursoArguments>,
    ) -> Result<BoxStream<'static, Result<Either<TursoQueryResult, TursoRow>, Error>>, Error> {
        let state = self
            .open_fetch_many_state(sql, persistent, arguments)
            .await?;
        Ok(fetch_many_stream(state).boxed())
    }

    /// Open the same owned cursor machinery without row lookahead or batch buffering.
    pub(crate) async fn fetch_many_incremental(
        &mut self,
        sql: SqlStr,
        arguments: Option<TursoArguments>,
    ) -> Result<BoxStream<'static, Result<Either<TursoQueryResult, TursoRow>, Error>>, Error> {
        let state = self
            .incremental_state(sql, arguments, None, None)
            .await
            .map_err(ordinary_error)?;
        Ok(stream::try_unfold(state, |state| async move {
            state.next().await.map_err(ordinary_error)
        })
        .boxed())
    }

    /// Reserve prepared backing and open an unboxed native incremental cursor against it.
    pub(crate) async fn fetch_many_incremental_prepared(
        &mut self,
        sql: SqlStr,
        arguments: Option<TursoArguments>,
        pool: Arc<PreparedTursoRowsPool>,
    ) -> Result<PreparedTursoCursorStream, Error> {
        prepared_open(
            self.incremental_state(sql, arguments, Some((*pool).clone()), None)
                .await,
        )
    }

    /// Open an unboxed incremental cursor using a reservation admitted before this call.
    pub(crate) async fn fetch_many_incremental_reserved(
        &mut self,
        sql: SqlStr,
        arguments: Option<TursoArguments>,
        reservation: PreparedTursoCursorReservation,
    ) -> Result<PreparedTursoCursorStream, Error> {
        let PreparedTursoCursorReservation { permit, pool } = reservation;
        prepared_open(
            self.incremental_state(sql, arguments, Some(pool), Some(permit))
                .await,
        )
    }

    /// Prepare owned incremental traversal state after settling pending rollback.
    async fn incremental_state(
        &mut self,
        sql: SqlStr,
        arguments: Option<TursoArguments>,
        pool: Option<PreparedTursoRowsPool>,
        mut first: Option<crate::PreparedTursoRowReservation>,
    ) -> Result<IncrementalState, PreparedTursoCursorError> {
        self.clear_pending_rollback().await?;
        let cached = self.cached_statement_ref(sql.as_str()).and_then(|stmt| {
            if pool.is_some() {
                stmt.raw().map(|raw| (raw, None))
            } else {
                stmt.raw_and_columns()
                    .map(|(raw, columns)| (raw, Some(columns)))
            }
        });
        let commands = if cached.is_some() {
            Vec::new()
        } else {
            parse_batch_commands_if_needed(sql.as_str())?
        };
        if commands.len() > 1 && arguments.is_some() {
            return Err(unsupported_sqlx("Turso SQLx batch query arguments").into());
        }
        let connection = self.raw().clone();
        let settings = self.options().log_settings().clone();
        let (current, commands) = if commands.len() <= 1 {
            let params = match arguments {
                Some(arguments) => {
                    turso::params::Params::Positional(arguments.try_into_turso_values().map_err(
                        |_| Error::Io(std::io::Error::from(std::io::ErrorKind::OutOfMemory)),
                    )?)
                }
                None => turso::params::Params::None,
            };
            let (mut statement, columns) = self
                .prepare_incremental_statement(&sql, cached, pool.as_ref(), first.as_mut())
                .await?;
            let rows = statement.query(params).await.map_err(map_turso_error)?;
            (
                Some(FetchState::Rows {
                    rows,
                    statement,
                    connection: connection.clone(),
                    columns,
                    pending_row: None,
                    logger: QueryLogger::new(sql, settings.clone()),
                }),
                Vec::new().into_iter(),
            )
        } else {
            (None, commands.into_iter())
        };
        Ok(IncrementalState {
            current,
            commands,
            connection,
            settings,
            pool,
            first,
        })
    }

    /// Reuse or prepare an incremental single statement while populating the cache for prepared rows too.
    async fn prepare_incremental_statement(
        &mut self,
        sql: &SqlStr,
        cached: Option<(turso::Statement, Option<ColumnStorage>)>,
        pool: Option<&PreparedTursoRowsPool>,
        first: Option<&mut crate::PreparedTursoRowReservation>,
    ) -> Result<(turso::Statement, ColumnStorage), PreparedTursoCursorError> {
        let (statement, cached_columns, from_cache) = match cached {
            Some((statement, columns)) => (statement, columns, true),
            None => (
                self.raw()
                    .prepare(sql.as_str())
                    .await
                    .map_err(map_turso_error)?,
                None,
                false,
            ),
        };

        if let Some(pool) = pool {
            pool.check_columns(statement.column_count())
                .map_err(PreparedTursoCursorError::Memory)?;
            let native_columns = statement.columns();
            let columns = pool
                .capture_columns(&native_columns, first)
                .map_err(PreparedTursoCursorError::Memory)?;
            // Prepared incremental cursors resolve metadata exclusively from the prepared pool
            // and never allocate ordinary heap `ColumnStorage` entries into `StatementCache`.
            return Ok((statement, columns));
        }

        let columns = cached_columns.unwrap_or_else(|| {
            let columns = ColumnStorage::ordinary(turso_columns(&statement.columns()));
            if !from_cache && self.statement_cache_enabled() {
                let entry =
                    TursoStatement::with_raw(sql.clone(), columns.clone(), statement.clone());
                self.insert_cached_statement(sql.as_str(), entry);
            }
            columns
        });
        Ok((statement, columns))
    }

    /// Execute parsed statements in order while accumulating native completion metadata.
    async fn execute_batch_sql(
        &self,
        commands: Vec<String>,
        mut logger: QueryLogger,
    ) -> Result<Vec<Either<TursoQueryResult, TursoRow>>, Error> {
        let batch = self.raw().batch(commands).await.map_err(map_turso_error)?;
        let row_count: usize = batch.iter().map(|result| result.rows().len()).sum();
        let item_count = batch.len() + row_count;
        let mut items = Vec::with_capacity(item_count);

        for result in batch {
            let rows = result.rows();
            if !rows.is_empty() {
                let columns = ColumnStorage::ordinary(turso_columns(result.columns()));
                for row in rows {
                    items.push(Either::Right(decode_ordinary_row(row, columns.clone())?));
                    logger.increment_rows_returned();
                }
            }

            logger.increase_rows_affected(result.rows_affected());
            items.push(Either::Left(TursoQueryResult::new(
                result.rows_affected(),
                result.last_insert_rowid().unwrap_or_default(),
            )));
        }

        Ok(items)
    }

    /// Prepare or reuse a native statement and capture its result-column metadata.
    async fn prepare_sql(&mut self, sql: SqlStr) -> Result<TursoStatement, Error> {
        if let Some(statement) = self.cached_statement(sql.as_str()) {
            return Ok(statement);
        }

        let raw = self
            .raw()
            .prepare(sql.as_str())
            .await
            .map_err(map_turso_error)?;
        let columns = ColumnStorage::ordinary(turso_columns(&raw.columns()));
        let statement = TursoStatement::with_raw(sql, columns, raw);
        self.cache_statement(&statement);
        Ok(statement)
    }
}

/// Ordinary native fetch state traversing statements, rows, and completion metadata in order.
pub enum FetchState {
    /// Retain an executing native statement while it can still yield rows.
    Rows {
        /// The native row iterator for the active statement.
        rows: turso::Rows,
        /// The statement used to read the final count of affected rows.
        statement: turso::Statement,
        /// The connection used to read the last inserted row identifier.
        connection: turso::Connection,
        /// Shared result column metadata applied to each decoded row.
        columns: ColumnStorage,
        /// One prefetched native row retained for the next iteration.
        pending_row: Option<turso::Row>,
        /// Query logger accumulating row counts until the statement completes.
        logger: QueryLogger,
    },
    /// Retain completion metadata until the next poll emits it.
    QueryResult {
        /// The native changes and last row identifier for the completed statement.
        result: TursoQueryResult,
        /// Logger retired immediately before emitting the completion item.
        logger: QueryLogger,
    },
    /// Emit already-executed multi-statement batch items without an inner boxed stream.
    Batch(
        /// Pre-executed batch results and rows yielded in statement order.
        std::vec::IntoIter<Either<TursoQueryResult, TursoRow>>,
    ),
    /// Mark the statement cursor as exhausted.
    Done,
}

impl FetchState {
    /// Emit the next row or statement completion, reserving prepared backing before polling native rows.
    async fn next(
        self,
        lookahead: bool,
        pool: Option<&PreparedTursoRowsPool>,
        first: Option<crate::PreparedTursoRowReservation>,
    ) -> Result<Option<(Either<TursoQueryResult, TursoRow>, Self)>, PreparedTursoCursorError> {
        let (mut rows, statement, connection, columns, pending_row, mut logger) = match self {
            Self::Done => return Ok(None),
            Self::Batch(mut items) => {
                return Ok(items.next().map(|item| (item, Self::Batch(items))));
            }
            Self::QueryResult { result, logger } => {
                drop(logger);
                return Ok(Some((Either::Left(result), Self::Done)));
            }
            Self::Rows {
                rows,
                statement,
                connection,
                columns,
                pending_row,
                logger,
            } => (rows, statement, connection, columns, pending_row, logger),
        };

        let permit = if let Some(permit) = first {
            permit
                .check_columns(columns.len())
                .map_err(PreparedTursoCursorError::Memory)?;
            Some(permit)
        } else {
            pool.map(|pool| pool.reserve_columns(columns.len()))
                .transpose()
                .map_err(PreparedTursoCursorError::Memory)?
        };
        let row = match pending_row {
            Some(row) => Some(row),
            None => rows.next().await.map_err(map_turso_error)?,
        };

        let Some(row) = row else {
            let rows_affected = statement.n_change();
            logger.increase_rows_affected(rows_affected);
            return Ok(Some((
                Either::Left(TursoQueryResult::new(
                    rows_affected,
                    connection.last_insert_rowid(),
                )),
                Self::Done,
            )));
        };
        logger.increment_rows_returned();

        let result_row = if let Some(permit) = permit {
            permit
                .copy_native_with_metadata(&row, columns.clone())
                .map_err(|e| match e {
                    PreparedTursoRowError::Memory(e) => PreparedTursoCursorError::Memory(e),
                    PreparedTursoRowError::Native(e) => {
                        PreparedTursoCursorError::Native(map_turso_error(e))
                    }
                })?
        } else {
            decode_ordinary_row(&row, columns.clone())?
        };

        if !lookahead {
            return Ok(Some((
                Either::Right(result_row),
                Self::Rows {
                    rows,
                    statement,
                    connection,
                    columns,
                    pending_row: None,
                    logger,
                },
            )));
        }

        let pending_row = rows.next().await.map_err(map_turso_error)?;
        let next_state = if pending_row.is_some() {
            Self::Rows {
                rows,
                statement,
                connection,
                columns,
                pending_row,
                logger,
            }
        } else {
            let rows_affected = statement.n_change();
            logger.increase_rows_affected(rows_affected);
            Self::QueryResult {
                result: TursoQueryResult::new(rows_affected, connection.last_insert_rowid()),
                logger,
            }
        };

        Ok(Some((Either::Right(result_row), next_state)))
    }
}

/// Native incremental cursor owning pending commands, bindings, and optional prepared backing.
struct IncrementalState {
    /// The active statement cursor, if the command list has started.
    current: Option<FetchState>,
    /// Remaining SQL commands in execution order.
    commands: std::vec::IntoIter<String>,
    /// Native connection retained across incremental statements.
    connection: turso::Connection,
    /// Logging settings supplied to each statement cursor.
    settings: LogSettings,
    /// Optional caller-prepared pool used to admit result rows.
    pool: Option<PreparedTursoRowsPool>,
    /// The initial preadmitted row reservation, consumed by the first row state.
    first: Option<crate::PreparedTursoRowReservation>,
}
impl IncrementalState {
    /// Drain the current cursor before preparing another command and return one native item per advance.
    async fn next(
        mut self,
    ) -> Result<Option<(Either<TursoQueryResult, TursoRow>, Self)>, PreparedTursoCursorError> {
        loop {
            if let Some(current) = self.current.take() {
                let first = if matches!(&current, FetchState::Rows { .. }) {
                    self.first.take()
                } else {
                    None
                };
                if let Some((item, next)) = current.next(false, self.pool.as_ref(), first).await? {
                    if !matches!(next, FetchState::Done) {
                        self.current = Some(next);
                    }
                    return Ok(Some((item, self)));
                }
            }
            let Some(command) = self.commands.next() else {
                return Ok(None);
            };
            let sql = AssertSqlSafe(command).into_sql_str();
            let mut statement = self
                .connection
                .prepare(sql.as_str())
                .await
                .map_err(map_turso_error)?;
            if let Some(pool) = &self.pool {
                pool.check_columns(statement.column_count())
                    .map_err(PreparedTursoCursorError::Memory)?;
            }
            let native_columns = statement.columns();
            let columns = match self.pool.as_ref() {
                Some(pool) => pool
                    .capture_columns(&native_columns, None)
                    .map_err(PreparedTursoCursorError::Memory)?,
                None => ColumnStorage::ordinary(turso_columns(&native_columns)),
            };
            let rows = statement.query(()).await.map_err(map_turso_error)?;
            self.current = Some(FetchState::Rows {
                rows,
                statement,
                connection: self.connection.clone(),
                columns,
                pending_row: None,
                logger: QueryLogger::new(sql, self.settings.clone()),
            });
        }
    }
}

impl<'c> Executor<'c> for &'c mut TursoConnection {
    type Database = Turso;

    fn fetch_many<'e, 'q: 'e, E>(
        self,
        mut query: E,
    ) -> BoxStream<'e, Result<Either<TursoQueryResult, TursoRow>, Error>>
    where
        'c: 'e,
        E: 'q + Execute<'q, Self::Database>,
    {
        let arguments = query.take_arguments().map_err(Error::Encode);
        let persistent = query.persistent();
        let sql = query.sql();

        stream::once(async move {
            self.open_fetch_many_state(sql, persistent, arguments?)
                .await
                .map(fetch_many_stream)
        })
        .try_flatten()
        .boxed()
    }

    fn fetch_optional<'e, 'q: 'e, E>(
        self,
        mut query: E,
    ) -> BoxFuture<'e, Result<Option<TursoRow>, Error>>
    where
        'c: 'e,
        E: 'q + Execute<'q, Self::Database>,
    {
        let arguments = query.take_arguments().map_err(Error::Encode);
        let persistent = query.persistent();
        let sql = query.sql();

        async move { self.fetch_optional_sql(sql, persistent, arguments?).await }.boxed()
    }

    fn prepare_with<'e>(
        self,
        sql: SqlStr,
        _parameters: &'e [<Self::Database as sqlx_core::database::Database>::TypeInfo],
    ) -> BoxFuture<'e, Result<TursoStatement, Error>>
    where
        'c: 'e,
    {
        async move { self.prepare_sql(sql).await }.boxed()
    }

    fn describe<'e>(
        self,
        sql: SqlStr,
    ) -> BoxFuture<'e, Result<sqlx_core::describe::Describe<Self::Database>, Error>>
    where
        'c: 'e,
    {
        async move {
            let statement = self.prepare_sql(sql).await?;
            let columns = statement.columns().to_vec();
            let nullable = infer_select_nullability(self, statement.sql().as_str(), &columns).await;

            Ok(sqlx_core::describe::Describe {
                columns,
                parameters: statement.parameters().map(|parameters| match parameters {
                    either::Either::Left(types) => either::Either::Left(types.to_vec()),
                    either::Either::Right(count) => either::Either::Right(count),
                }),
                nullable,
            })
        }
        .boxed()
    }
}

/// Column nullability metadata loaded from Turso `PRAGMA table_info(...)` for one table.
struct TableColumnNullability {
    /// Lowercased column name for case-insensitive SQL lookup.
    name_lower: String,
    /// `true` when the column can hold `NULL`; `false` for `NOT NULL` or `INTEGER PRIMARY KEY`.
    nullable: bool,
}

/// Table reference bound inside a `SELECT ... FROM ... JOIN ...` clause.
struct FromTableBinding {
    /// Lowercased alias (or base table name when unaliased).
    alias_lower: String,
    /// Actual base table name for `PRAGMA table_info(...)`.
    table_name: String,
    /// `true` when an outer join can produce `NULL` for all columns of this table.
    nullable_by_join: bool,
}

/// Unwrap single-element parenthesized expressions around a column reference.
fn unwrap_parens(mut expr: &turso_parser::ast::Expr) -> &turso_parser::ast::Expr {
    while let turso_parser::ast::Expr::Parenthesized(inner) = expr {
        if let [single] = inner.as_slice() {
            expr = single.as_ref();
        } else {
            break;
        }
    }
    expr
}

/// Record a base table binding from a `SelectTable` node if it references a direct table.
fn push_select_table_binding(
    table: &turso_parser::ast::SelectTable,
    nullable_by_join: bool,
    bindings: &mut Vec<FromTableBinding>,
) {
    if let turso_parser::ast::SelectTable::Table(qname, alias, _) = table {
        let table_name = qname.name.as_str().to_owned();
        let alias_lower = alias
            .as_ref()
            .map(|a| a.name().as_str().to_ascii_lowercase())
            .or_else(|| qname.alias.as_ref().map(|a| a.as_str().to_ascii_lowercase()))
            .unwrap_or_else(|| table_name.to_ascii_lowercase());
        bindings.push(FromTableBinding {
            alias_lower,
            table_name,
            nullable_by_join,
        });
    }
}

/// Query Turso `PRAGMA table_info(...)` to determine per-column `NOT NULL` status.
async fn load_table_column_nullability(
    conn: &TursoConnection,
    table_name: &str,
) -> Option<Vec<TableColumnNullability>> {
    let escaped = table_name.replace('\'', "''");
    let pragma_sql = format!("PRAGMA table_info('{escaped}')");
    let mut rows = conn.raw().query(&pragma_sql, ()).await.ok()?;
    let mut cols = Vec::new();
    while let Ok(Some(row)) = rows.next().await {
        let col_name = match row.get_value(1).ok()? {
            turso::Value::Text(name) => name,
            turso::Value::Null
            | turso::Value::Integer(_)
            | turso::Value::Real(_)
            | turso::Value::Blob(_) => return None,
        };
        let decl_type = match row.get_value(2).ok()? {
            turso::Value::Text(ty) => ty,
            turso::Value::Null
            | turso::Value::Integer(_)
            | turso::Value::Real(_)
            | turso::Value::Blob(_) => String::new(),
        };
        let notnull = match row.get_value(3).ok()? {
            turso::Value::Integer(flag) => flag != 0,
            turso::Value::Null
            | turso::Value::Real(_)
            | turso::Value::Text(_)
            | turso::Value::Blob(_) => false,
        };
        let is_pk = match row.get_value(5).ok()? {
            turso::Value::Integer(flag) => flag != 0,
            turso::Value::Null
            | turso::Value::Real(_)
            | turso::Value::Text(_)
            | turso::Value::Blob(_) => false,
        };
        let is_non_null = notnull || (is_pk && decl_type.eq_ignore_ascii_case("INTEGER"));
        cols.push(TableColumnNullability {
            name_lower: col_name.to_ascii_lowercase(),
            nullable: !is_non_null,
        });
    }
    if cols.is_empty() {
        return None;
    }
    Some(cols)
}

fn resolve_select_expr_nullability(
    expr: &turso_parser::ast::Expr,
    bindings: &[FromTableBinding],
    schemas: &[Option<Vec<TableColumnNullability>>],
) -> Option<bool> {
    use turso_parser::ast::Expr;

    let unwrapped = unwrap_parens(expr);
    if let Expr::Id(col_name) = unwrapped {
        let target_col = col_name.as_str().to_ascii_lowercase();
        let mut found: Option<bool> = None;
        for (idx, binding) in bindings.iter().enumerate() {
            if let Some(Some(table_cols)) = schemas.get(idx)
                && let Some(col) = table_cols.iter().find(|c| c.name_lower == target_col)
            {
                if found.is_some() {
                    return None;
                }
                found = Some(binding.nullable_by_join || col.nullable);
            }
        }
        return found;
    }
    if let Expr::Qualified(tbl, col_name) | Expr::DoublyQualified(_, tbl, col_name) = unwrapped {
        let target_tbl = tbl.as_str().to_ascii_lowercase();
        let target_col = col_name.as_str().to_ascii_lowercase();
        for (idx, binding) in bindings.iter().enumerate() {
            if (binding.alias_lower == target_tbl
                || binding.table_name.eq_ignore_ascii_case(&target_tbl))
                && let Some(Some(table_cols)) = schemas.get(idx)
                && let Some(col) = table_cols.iter().find(|c| c.name_lower == target_col)
            {
                return Some(binding.nullable_by_join || col.nullable);
            }
        }
    }
    None
}

fn collect_select_table_bindings(
    from: &turso_parser::ast::FromClause,
) -> Vec<FromTableBinding> {
    use turso_parser::ast::{JoinOperator, JoinType};

    let mut bindings = Vec::new();
    push_select_table_binding(from.select.as_ref(), false, &mut bindings);
    for join in &from.joins {
        let mut right_nullable = false;
        if let JoinOperator::TypedJoin(Some(jt)) = join.operator {
            if jt.contains(JoinType::RIGHT) {
                for existing in &mut bindings {
                    existing.nullable_by_join = true;
                }
            }
            if jt.contains(JoinType::LEFT)
                || (jt.contains(JoinType::OUTER) && !jt.contains(JoinType::RIGHT))
            {
                right_nullable = true;
            }
        }
        push_select_table_binding(join.table.as_ref(), right_nullable, &mut bindings);
    }
    bindings
}

/// Infer per-column nullability for `SELECT` projections from Turso table schema metadata.
///
/// Returns `Some(false)` for `NOT NULL` / `INTEGER PRIMARY KEY` columns from non-outer-joined
/// tables, `Some(true)` for nullable or outer-joined columns, and `None` for expressions or
/// compound/subquery projections where nullability cannot be proven statically from table metadata.
async fn infer_select_nullability(
    conn: &TursoConnection,
    sql: &str,
    columns: &[TursoColumn],
) -> Vec<Option<bool>> {
    use turso_parser::ast::{Cmd, OneSelect, ResultColumn, Stmt};

    let fallback = || vec![None; columns.len()];
    if columns.is_empty() {
        return Vec::new();
    }

    let mut parser = Parser::new(sql.as_bytes());
    let Ok(Some(Cmd::Stmt(Stmt::Select(select)))) = parser.next().transpose() else {
        return fallback();
    };
    if !select.body.compounds.is_empty() {
        return fallback();
    }
    let OneSelect::Select {
        columns: select_cols,
        from: Some(from),
        ..
    } = select.body.select
    else {
        return fallback();
    };

    let bindings = collect_select_table_bindings(&from);
    if bindings.is_empty() {
        return fallback();
    }

    let mut schemas: Vec<Option<Vec<TableColumnNullability>>> = Vec::with_capacity(bindings.len());
    for binding in &bindings {
        schemas.push(load_table_column_nullability(conn, &binding.table_name).await);
    }

    let mut inferred = Vec::with_capacity(columns.len());
    for result_col in &select_cols {
        match result_col {
            ResultColumn::Star => {
                for (idx, binding) in bindings.iter().enumerate() {
                    let Some(Some(table_cols)) = schemas.get(idx) else {
                        return fallback();
                    };
                    for col in table_cols {
                        inferred.push(Some(binding.nullable_by_join || col.nullable));
                    }
                }
            }
            ResultColumn::TableStar(tbl) => {
                let target = tbl.as_str().to_ascii_lowercase();
                let mut matched = false;
                for (idx, binding) in bindings.iter().enumerate() {
                    if binding.alias_lower == target
                        || binding.table_name.eq_ignore_ascii_case(&target)
                    {
                        let Some(Some(table_cols)) = schemas.get(idx) else {
                            return fallback();
                        };
                        for col in table_cols {
                            inferred.push(Some(binding.nullable_by_join || col.nullable));
                        }
                        matched = true;
                        break;
                    }
                }
                if !matched {
                    return fallback();
                }
            }
            ResultColumn::Expr(expr, _) => {
                inferred.push(resolve_select_expr_nullability(
                    expr.as_ref(),
                    &bindings,
                    &schemas,
                ));
            }
        }
    }

    if inferred.len() == columns.len() {
        inferred
    } else {
        fallback()
    }
}

/// Skip batch parsing when SQL contains no semicolon byte; otherwise parse every command.
fn parse_batch_commands_if_needed(sql: &str) -> Result<Vec<String>, Error> {
    if !sql.as_bytes().contains(&b';') {
        return Ok(Vec::new());
    }
    parse_batch_commands(sql)
}

/// Validates every command; zero or one command returns an empty batch marker.
/// Parse native SQL commands without splitting semicolons embedded in literals.
fn parse_batch_commands(sql: &str) -> Result<Vec<String>, Error> {
    let mut commands = Parser::new(sql.as_bytes());
    let Some(first) = commands
        .next()
        .transpose()
        .map_err(|error| Error::Protocol(error.to_string()))?
    else {
        return Ok(Vec::new());
    };
    let Some(second) = commands
        .next()
        .transpose()
        .map_err(|error| Error::Protocol(error.to_string()))?
    else {
        return Ok(Vec::new());
    };
    let mut result = vec![first.to_string(), second.to_string()];
    for command in commands {
        result.push(
            command
                .map_err(|error| Error::Protocol(error.to_string()))?
                .to_string(),
        );
    }
    Ok(result)
}

/// Compute native parameter slot demand from parsed SQL, preserving numbered and repeated slots.
pub fn parameter_count(sql: &str) -> Result<usize, Error> {
    let mut last_id = 0_usize;
    let mut first_name = None;
    let mut additional_names = HashSet::new();

    for token in Lexer::new(sql.as_bytes()) {
        let token = token.map_err(|error| Error::Protocol(error.to_string()))?;
        if token.token_type != TokenType::TK_VARIABLE {
            continue;
        }

        let value = token.value;
        if value == b"?" {
            last_id += 1;
        } else if value.first() == Some(&b'?') {
            let digits = value
                .strip_prefix(b"?")
                .ok_or_else(|| Error::Protocol("invalid positional parameter".to_owned()))?;
            let index = std::str::from_utf8(digits)
                .map_err(Error::config)?
                .parse::<usize>()
                .map_err(Error::config)?;
            last_id = last_id.max(index);
        } else {
            // A single distinct name needs only the borrowed slice, even when repeated.
            match first_name {
                None => {
                    first_name = Some(value);
                    last_id += 1;
                }
                Some(first) if first != value && additional_names.insert(value) => {
                    last_id += 1;
                }
                Some(_) => {}
            }
        }
    }

    Ok(last_id)
}

/// Copy native column descriptors into ordinary adapter metadata.
fn turso_columns(columns: &[turso::Column]) -> Vec<TursoColumn> {
    columns
        .iter()
        .enumerate()
        .map(|(ordinal, column)| TursoColumn::from_turso(ordinal, column))
        .collect()
}

/// Translate a structured native failure into a `SQLx` database error.
pub fn map_turso_error(error: turso::Error) -> Error {
    crate::error::TursoDatabaseError::from_turso(error)
}

/// Translate a native failure while redacting credentials supplied in connection options.
pub fn map_turso_error_with_options(
    error: turso::Error,
    options: &crate::TursoConnectOptions,
) -> Error {
    crate::error::TursoDatabaseError::from_turso_with_redactions(error, options.secret_values())
}

#[cfg(test)]
#[expect(
    clippy::significant_drop_tightening,
    reason = "test fixtures retain connections until assertions finish"
)]
/// Native query execution, binding, metadata, logging, and prepared cache contracts.
mod tests {
    #[cfg(feature = "json")]
    use serde_json::json;

    use std::sync::Mutex;

    use either::Either;
    use futures_util::TryStreamExt;
    use sqlx_core::{
        column::Column,
        connection::{ConnectOptions, Connection},
        error::{Error, ErrorKind},
        executor::Executor,
        row::Row,
        sql_str::{AssertSqlSafe, SqlSafeStr, SqlStr},
        statement::Statement,
        value::ValueRef,
    };

    use crate::{TursoConnectOptions, TursoRow};

    /// Process logger used by the fixture to inspect SQL query messages.
    static QUERY_LOGGER: CapturingLogger = CapturingLogger(Mutex::new(Vec::new()));

    /// Fixture logger that captures emitted SQL query messages.
    struct CapturingLogger(
        /// Mutex-protected captured messages in emission order.
        Mutex<Vec<String>>,
    );

    impl log::Log for CapturingLogger {
        fn enabled(&self, metadata: &log::Metadata<'_>) -> bool {
            metadata.target() == "sqlx::query"
        }

        fn log(&self, record: &log::Record<'_>) {
            if self.enabled(record.metadata()) {
                self.0
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .push(record.args().to_string());
            }
        }

        fn flush(&self) {}
    }

    #[tokio::test]
    /// Verify ordinary literal execution returns values and completion metadata through `SQLx`.
    async fn executes_literal_sql_and_fetches_rows() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        (&mut connection)
            .execute("CREATE TABLE test (id INTEGER PRIMARY KEY, name TEXT)")
            .await?;
        let result = (&mut connection)
            .execute("INSERT INTO test (name) VALUES ('alice')")
            .await?;
        assert_eq!(result.rows_affected(), 1);

        let rows = (&mut connection)
            .fetch_all("SELECT id, name FROM test")
            .await?;
        assert_eq!(rows.len(), 1);
        let row = rows
            .first()
            .ok_or_else(|| Error::Protocol("query returned no row".to_owned()))?;
        let column = row
            .columns()
            .first()
            .ok_or_else(|| Error::Protocol("row returned no column".to_owned()))?;
        assert_eq!(column.name(), "id");
        assert!(!row.try_get_raw(0)?.is_null());

        Ok(())
    }

    #[tokio::test]
    /// Verify native row IDs are exposed and unsigned bindings reject values outside signed INTEGER range.
    async fn reports_last_insert_rowid_and_checked_u64_encoding() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;
        (&mut connection)
            .execute("CREATE TABLE test (id INTEGER PRIMARY KEY, value INTEGER)")
            .await?;

        let result =
            sqlx_core::query::query::<crate::Turso>("INSERT INTO test (id, value) VALUES (?, ?)")
                .bind(41_u64)
                .bind(u64::try_from(i64::MAX).map_err(sqlx_core::Error::config)?)
                .execute(&mut connection)
                .await?;
        assert_eq!(result.rows_affected(), 1);
        assert_eq!(result.last_insert_rowid(), 41);

        let Err(overflow) =
            sqlx_core::query::query::<crate::Turso>("INSERT INTO test (id, value) VALUES (42, ?)")
                .bind(u64::MAX)
                .execute(&mut connection)
                .await
        else {
            return Err(Error::Protocol("oversized u64 was encoded".to_owned()));
        };
        assert!(matches!(overflow, sqlx_core::Error::Encode(_)));
        let count: (i64,) = sqlx_core::query_as::query_as("SELECT COUNT(*) FROM test")
            .fetch_one(&mut connection)
            .await?;
        assert_eq!(count.0, 1);

        Ok(())
    }

    #[tokio::test]
    /// Verify floating-point decoders accept native INTEGER storage as numeric input.
    async fn decodes_integer_storage_as_real() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;
        let row = (&mut connection).fetch_one("SELECT 7 AS value").await?;
        assert_eq!(row.try_get::<f64, _>("value")?, 7.0);
        Ok(())
    }

    #[tokio::test]
    /// Verify native batch execution traverses every statement in source order.
    async fn executes_multi_statement_batch() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        (&mut connection)
            .execute(
                "CREATE TABLE test (id INTEGER PRIMARY KEY, name TEXT); \
                 INSERT INTO test (name) VALUES ('alice'); \
                 INSERT INTO test (name) VALUES ('bob')",
            )
            .await?;

        let rows = (&mut connection)
            .fetch_all("SELECT name FROM test ORDER BY id")
            .await?;
        assert_eq!(rows.len(), 2);

        Ok(())
    }

    #[tokio::test]
    /// Verify rows and completion results remain interleaved in native statement order.
    async fn streams_every_batch_row_and_statement_result_in_order() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        let items = (&mut connection)
            .fetch_many(
                "CREATE TABLE test (id INTEGER PRIMARY KEY, name TEXT); \
                 INSERT INTO test (name) VALUES ('alice'); \
                 SELECT id, name FROM test WHERE id = -1; \
                 SELECT id, name FROM test; \
                 INSERT INTO test (name) VALUES ('bob') RETURNING id, name",
            )
            .try_collect::<Vec<_>>()
            .await?;

        let result_count = items
            .iter()
            .filter(|item| matches!(item, Either::Left(_)))
            .count();
        let rows = items
            .iter()
            .filter_map(|item| match item {
                Either::Right(row) => Some(row),
                Either::Left(_) => None,
            })
            .collect::<Vec<_>>();
        assert_eq!(result_count, 5);
        assert!(matches!(
            items.as_slice(),
            [
                Either::Left(_),
                Either::Left(_),
                Either::Left(_),
                Either::Right(_),
                Either::Left(_),
                Either::Right(_),
                Either::Left(_),
            ]
        ));
        assert_eq!(rows.len(), 2);

        let mut rows = rows.into_iter();
        let selected = rows
            .next()
            .ok_or_else(|| Error::Protocol("batch SELECT returned no row".to_owned()))?;
        let returned = rows
            .next()
            .ok_or_else(|| Error::Protocol("batch RETURNING returned no row".to_owned()))?;
        assert_eq!(selected.try_get::<i64, _>("id")?, 1);
        assert_eq!(selected.try_get::<String, _>("name")?, "alice");
        assert_eq!(returned.try_get::<i64, _>("id")?, 2);
        assert_eq!(returned.try_get::<String, _>("name")?, "bob");

        Ok(())
    }

    #[tokio::test]
    /// Verify a failing batch stops later SQL while retaining earlier nontransactional changes.
    async fn batch_stops_at_failure_and_preserves_prior_effects() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        let Err(error) = (&mut connection)
            .execute(
                "CREATE TABLE test (id INTEGER PRIMARY KEY, name TEXT); \
                 INSERT INTO test (name) VALUES ('alice'); \
                 INSERT INTO missing_table (name) VALUES ('failure'); \
                 INSERT INTO test (name) VALUES ('skipped')",
            )
            .await
        else {
            return Err(Error::Protocol("failing batch succeeded".to_owned()));
        };
        assert!(error.to_string().contains("statement 2"));

        let row = (&mut connection)
            .fetch_one("SELECT COUNT(*) AS count FROM test")
            .await?;
        assert_eq!(row.try_get::<i64, _>("count")?, 1);

        Ok(())
    }

    #[tokio::test]
    /// Verify optional fetch distinguishes empty results from provider failure.
    async fn optional_fetch_returns_none_for_no_rows() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        let row = (&mut connection)
            .fetch_optional("SELECT 1 WHERE false")
            .await?;
        assert!(row.is_none());

        Ok(())
    }

    #[tokio::test]
    /// Verify batch parsing preserves semicolons inside SQL string literals.
    async fn semicolon_inside_string_stays_single_statement() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        let rows = (&mut connection).fetch_all("SELECT ';'").await?;
        assert_eq!(rows.len(), 1);

        Ok(())
    }

    #[tokio::test]
    /// Verify anonymous and explicit numbered placeholders use native parameter ordering.
    async fn binds_anonymous_and_numbered_arguments() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        let row = sqlx_core::query::query::<crate::Turso>(
            "SELECT ? AS anonymous, ?2 AS numbered_question, $3 AS numbered_dollar",
        )
        .bind(11_i64)
        .bind(22_i64)
        .bind(33_i64)
        .fetch_one(&mut connection)
        .await?;

        assert_eq!(row.try_get::<i64, _>("anonymous")?, 11);
        assert_eq!(row.try_get::<i64, _>("numbered_question")?, 22);
        assert_eq!(row.try_get::<i64, _>("numbered_dollar")?, 33);

        Ok(())
    }

    #[tokio::test]
    /// Verify repeated named placeholders reuse their native binding slot.
    async fn binds_named_and_repeated_placeholders_by_native_slot() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        let row = sqlx_core::query::query::<crate::Turso>(
            "SELECT $name AS first, $name AS repeated, :other AS other",
        )
        .bind(11_i64)
        .bind(22_i64)
        .fetch_one(&mut connection)
        .await?;
        assert_eq!(row.try_get::<i64, _>("first")?, 11);
        assert_eq!(row.try_get::<i64, _>("repeated")?, 11);
        assert_eq!(row.try_get::<i64, _>("other")?, 22);

        Ok(())
    }

    #[tokio::test]
    /// Verify NULL, INTEGER, REAL, TEXT, and BLOB preserve their adapter representations.
    async fn round_trips_basic_storage_classes() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        let row = sqlx_core::query::query::<crate::Turso>(
            "SELECT ? AS int_value, ? AS bool_value, ? AS real_value, \
             ? AS text_value, ? AS blob_value, ? AS null_value",
        )
        .bind(42_i64)
        .bind(true)
        .bind(3.5_f64)
        .bind("hello")
        .bind(vec![1_u8, 2, 3])
        .bind(Option::<i64>::None)
        .fetch_one(&mut connection)
        .await?;

        assert_eq!(row.try_get::<u32, _>("int_value")?, 42);
        assert!(row.try_get::<bool, _>("bool_value")?);
        assert_eq!(row.try_get::<f64, _>("real_value")?, 3.5);
        assert_eq!(row.try_get::<String, _>("text_value")?, "hello");
        assert_eq!(row.try_get::<Vec<u8>, _>("blob_value")?, [1, 2, 3]);
        assert_eq!(row.try_get::<Option<i64>, _>("null_value")?, None);

        Ok(())
    }

    #[tokio::test]
    /// Verify negative native INTEGER values cannot wrap into unsigned Rust outputs.
    async fn checked_unsigned_decode_rejects_negative_values() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        let row = (&mut connection).fetch_one("SELECT -1 AS value").await?;
        assert!(row.try_get::<u32, _>("value").is_err());

        Ok(())
    }

    #[tokio::test]
    /// Verify declared type names influence Rust compatibility beyond raw storage classes.
    async fn declared_type_affinity_drives_decode_compatibility() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        (&mut connection)
            .execute(
                "CREATE TABLE test (\
                 id BIGINT, \
                 flag BOOLEAN, \
                 label VARCHAR(20), \
                 payload BLOB, \
                 score DOUBLE PRECISION\
                 )",
            )
            .await?;

        sqlx_core::query::query::<crate::Turso>(
            "INSERT INTO test (id, flag, label, payload, score) VALUES (?, ?, ?, ?, ?)",
        )
        .bind(7_i64)
        .bind(true)
        .bind("alice")
        .bind(vec![9_u8, 8, 7])
        .bind(4.25_f64)
        .execute(&mut connection)
        .await?;

        let row = (&mut connection)
            .fetch_one("SELECT id, flag, label, payload, score FROM test")
            .await?;

        assert_eq!(row.try_get::<i64, _>("id")?, 7);
        assert!(row.try_get::<bool, _>("flag")?);
        assert_eq!(row.try_get::<String, _>("label")?, "alice");
        assert_eq!(row.try_get::<Vec<u8>, _>("payload")?, [9, 8, 7]);
        assert_eq!(row.try_get::<f64, _>("score")?, 4.25);

        Ok(())
    }

    #[tokio::test]
    /// Verify query description reports native parameter slots for checked macro use.
    async fn describe_uses_native_parameter_slot_metadata() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        let describe = (&mut connection)
            .describe(SqlStr::from_static("SELECT ? AS value"))
            .await?;

        assert_eq!(describe.parameters(), Some(either::Either::Right(1)));
        assert_eq!(describe.columns().len(), 1);

        let sparse = (&mut connection)
            .prepare(SqlStr::from_static(
                "SELECT '?' AS literal, ?3 AS sparse, :named AS named, :named AS repeated -- ?99",
            ))
            .await?;
        assert_eq!(sparse.parameters(), Some(either::Either::Right(4)));

        let mixed = (&mut connection)
            .prepare(SqlStr::from_static(
                "SELECT :named, @named, ?7, :named, @named, $named, $named, ?",
            ))
            .await?;
        assert_eq!(mixed.parameters(), Some(either::Either::Right(9)));

        Ok(())
    }

    #[tokio::test]
    /// Verify row and prepared statement lookup agree on captured column names.
    async fn row_and_statement_name_lookup_use_same_metadata() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        (&mut connection)
            .execute("CREATE TABLE test (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
            .await?;
        (&mut connection)
            .execute("INSERT INTO test (id, name) VALUES (1, 'alice')")
            .await?;

        let sql = SqlStr::from_static("SELECT id, name FROM test WHERE id = 1");
        let statement = (&mut connection).prepare(sql.clone()).await?;
        assert_eq!(statement.column("name").ordinal(), 1);
        assert!(statement.try_column("missing").is_err());

        let row = (&mut connection).fetch_one(sql).await?;
        assert_eq!(row.try_get::<String, _>("name")?, "alice");
        assert!(row.try_get_raw("missing").is_err());

        Ok(())
    }

    #[tokio::test]
    /// Verify missing names and out-of-range ordinals remain distinguishable indexing failures.
    async fn row_and_statement_indexing_returns_precise_errors() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;
        let sql = SqlStr::from_static("SELECT 1 AS duplicate, 2 AS duplicate");
        let statement = (&mut connection).prepare(sql.clone()).await?;

        assert!(matches!(
            statement.try_column(2),
            Err(Error::ColumnIndexOutOfBounds { len: 2, index: 2 })
        ));
        assert_eq!(statement.try_column("duplicate")?.ordinal(), 1);

        let row = (&mut connection).fetch_one(sql).await?;
        assert!(matches!(
            row.try_get_raw(2),
            Err(Error::ColumnIndexOutOfBounds { len: 2, index: 2 })
        ));
        assert_eq!(row.try_get::<i64, _>("duplicate")?, 2);
        assert!(matches!(
            row.try_get_raw("missing"),
            Err(Error::ColumnNotFound(name)) if name == "missing"
        ));

        let empty_row = TursoRow::new(Vec::new(), Vec::new());
        assert!(matches!(
            empty_row.try_get_raw(0),
            Err(Error::ColumnIndexOutOfBounds { len: 0, index: 0 })
        ));

        Ok(())
    }

    #[tokio::test]
    /// Verify the native regexp operator remains available through ordinary `SQLx` queries.
    async fn supports_builtin_regexp_operator() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        let row = (&mut connection)
            .fetch_one("SELECT 'alphabet' REGEXP '^alpha' AS matched")
            .await?;
        assert_eq!(row.try_get::<i64, _>("matched")?, 1);

        Ok(())
    }

    #[tokio::test]
    /// Verify structured native failures cross the `SQLx` database-error boundary.
    async fn maps_turso_database_errors_to_sqlx_database_errors() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        (&mut connection)
            .execute("CREATE TABLE test (id INTEGER PRIMARY KEY)")
            .await?;
        (&mut connection)
            .execute("INSERT INTO test (id) VALUES (1)")
            .await?;

        let Err(error) = (&mut connection)
            .execute("INSERT INTO test (id) VALUES (1)")
            .await
        else {
            return Err(Error::Protocol(
                "duplicate primary key succeeded".to_owned(),
            ));
        };

        let database_error = error
            .as_database_error()
            .ok_or_else(|| Error::Protocol("Turso error was not a database error".to_owned()))?;

        assert_eq!(database_error.code().as_deref(), Some("SQLITE_CONSTRAINT"));
        assert_eq!(database_error.kind(), ErrorKind::UniqueViolation);

        Ok(())
    }

    #[tokio::test]
    /// Verify constraint failures map to `SQLx`'s precise constraint categories.
    async fn classifies_all_sqlite_constraint_kinds() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        (&mut connection)
            .execute(
                "PRAGMA foreign_keys = ON;
                 CREATE TABLE parent (id INTEGER PRIMARY KEY);
                 CREATE TABLE child (
                     id INTEGER PRIMARY KEY,
                     required TEXT NOT NULL,
                     positive INTEGER CHECK (positive > 0),
                     parent_id INTEGER REFERENCES parent(id),
                     UNIQUE(required)
                 );
                 INSERT INTO parent (id) VALUES (1);
                 INSERT INTO child (id, required, positive, parent_id)
                 VALUES (1, 'present', 1, 1)",
            )
            .await?;

        let cases = [
            (
                "INSERT INTO child (id, required, positive, parent_id) VALUES (2, NULL, 1, 1)",
                ErrorKind::NotNullViolation,
            ),
            (
                "INSERT INTO child (id, required, positive, parent_id) VALUES (2, 'check', 0, 1)",
                ErrorKind::CheckViolation,
            ),
            (
                "INSERT INTO child (id, required, positive, parent_id) VALUES (2, 'foreign', 1, 999)",
                ErrorKind::ForeignKeyViolation,
            ),
            (
                "INSERT INTO child (id, required, positive, parent_id) VALUES (2, 'present', 1, 1)",
                ErrorKind::UniqueViolation,
            ),
        ];

        for (sql, expected_kind) in cases {
            let error = (&mut connection).execute(sql).await.err().ok_or_else(|| {
                Error::Protocol(format!(
                    "constraint statement unexpectedly succeeded: {sql}"
                ))
            })?;
            let database_error = error.as_database_error().ok_or_else(|| {
                Error::Protocol(format!("constraint was not a database error: {error}"))
            })?;
            assert_eq!(database_error.code().as_deref(), Some("SQLITE_CONSTRAINT"));
            assert_eq!(database_error.kind(), expected_kind);
        }

        Ok(())
    }

    #[tokio::test]
    /// Verify query logging reports rows, duration, and configured slow-query classification.
    async fn logs_query_counts_latency_and_slow_classification() -> sqlx_core::Result<()> {
        log::set_logger(&QUERY_LOGGER).map_err(Error::config)?;
        log::set_max_level(log::LevelFilter::Trace);
        QUERY_LOGGER
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clear();

        let options = TursoConnectOptions::new()
            .log_statements(log::LevelFilter::Info)
            .log_slow_statements(log::LevelFilter::Warn, std::time::Duration::ZERO);
        let mut connection = options.connect().await?;

        let rows = (&mut connection)
            .fetch_all(
                "SELECT 1 AS sqlx_turso_logging_probe UNION ALL SELECT 2 AS sqlx_turso_logging_probe",
            )
            .await?;
        assert_eq!(rows.len(), 2);

        let records = QUERY_LOGGER
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();
        let record = records
            .iter()
            .find(|record| record.contains("sqlx_turso_logging_probe"))
            .ok_or_else(|| Error::Protocol(format!("query log was not emitted: {records:?}")))?;
        assert!(record.contains("rows_returned=2"), "{record}");
        assert!(record.contains("rows_affected=0"), "{record}");
        assert!(record.contains("elapsed"), "{record}");
        assert!(record.contains("slow statement"), "{record}");

        Ok(())
    }

    #[cfg(feature = "offline")]
    #[tokio::test]
    /// Verify captured metadata survives the offline representation consumed by query macros.
    async fn serializes_describe_metadata_for_offline_mode() -> sqlx_core::Result<()> {
        use sqlx_core::sql_str::SqlSafeStr;

        let mut connection = TursoConnectOptions::new().connect().await?;

        (&mut connection)
            .execute("CREATE TABLE test (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
            .await?;

        let describe = (&mut connection)
            .describe("SELECT id, name FROM test ORDER BY id".into_sql_str())
            .await?;
        let serialized = serde_json::to_string(&describe).map_err(sqlx_core::Error::config)?;
        let deserialized: sqlx_core::describe::Describe<crate::Turso> =
            serde_json::from_str(&serialized).map_err(sqlx_core::Error::config)?;

        assert_eq!(deserialized.columns().len(), 2);
        let id = deserialized
            .columns()
            .first()
            .ok_or_else(|| Error::Protocol("describe omitted id column".to_owned()))?;
        let name = deserialized
            .columns()
            .get(1)
            .ok_or_else(|| Error::Protocol("describe omitted name column".to_owned()))?;
        assert_eq!(id.name(), "id");
        assert_eq!(
            sqlx_core::type_info::TypeInfo::name(name.type_info()),
            "TEXT"
        );

        Ok(())
    }

    #[cfg(feature = "uuid")]
    #[tokio::test]
    /// Verify enabled UUID bindings and decoders preserve their native stored payload.
    async fn round_trips_uuid_values() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;
        let id =
            uuid::Uuid::parse_str("67e55044-10b1-426f-9247-bb680e5fe0c8").map_err(Error::config)?;

        let row = sqlx_core::query::query::<crate::Turso>("SELECT ? AS id")
            .bind(id)
            .fetch_one(&mut connection)
            .await?;

        assert_eq!(row.try_get::<uuid::Uuid, _>("id")?, id);

        Ok(())
    }

    #[cfg(feature = "json")]
    #[tokio::test]
    /// Verify enabled JSON bindings and decoders preserve structured content through TEXT storage.
    async fn round_trips_json_values() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;
        let value = json!({"name": "alice", "count": 2});

        let row = sqlx_core::query::query::<crate::Turso>("SELECT ? AS value")
            .bind(sqlx_core::types::Json(value.clone()))
            .fetch_one(&mut connection)
            .await?;

        let decoded = row.try_get::<sqlx_core::types::Json<serde_json::Value>, _>("value")?;
        assert_eq!(decoded.0, value);

        Ok(())
    }

    #[cfg(feature = "chrono")]
    #[tokio::test]
    /// Verify enabled chrono types round-trip through native temporal representations.
    async fn round_trips_chrono_values() -> sqlx_core::Result<()> {
        use chrono::{NaiveDate, NaiveDateTime, NaiveTime};

        let mut connection = TursoConnectOptions::new().connect().await?;
        let date = NaiveDate::from_ymd_opt(2026, 5, 26)
            .ok_or_else(|| Error::Protocol("test date is invalid".to_owned()))?;
        let time = NaiveTime::from_hms_micro_opt(14, 30, 15, 123_000)
            .ok_or_else(|| Error::Protocol("test time is invalid".to_owned()))?;
        let datetime = NaiveDateTime::new(date, time);

        let row = sqlx_core::query::query::<crate::Turso>(
            "SELECT ? AS date_value, ? AS time_value, ? AS datetime_value",
        )
        .bind(date)
        .bind(time)
        .bind(datetime)
        .fetch_one(&mut connection)
        .await?;

        assert_eq!(row.try_get::<NaiveDate, _>("date_value")?, date);
        assert_eq!(row.try_get::<NaiveTime, _>("time_value")?, time);
        assert_eq!(row.try_get::<NaiveDateTime, _>("datetime_value")?, datetime);

        Ok(())
    }

    #[cfg(feature = "time")]
    #[tokio::test]
    /// Verify enabled time types round-trip through native temporal representations.
    async fn round_trips_time_values() -> sqlx_core::Result<()> {
        use time::{Date, Month, PrimitiveDateTime, Time};

        let mut connection = TursoConnectOptions::new().connect().await?;
        let date = Date::from_calendar_date(2026, Month::May, 26).map_err(Error::config)?;
        let time = Time::from_hms_micro(14, 30, 15, 123_000).map_err(Error::config)?;
        let datetime = PrimitiveDateTime::new(date, time);

        let row = sqlx_core::query::query::<crate::Turso>(
            "SELECT ? AS date_value, ? AS time_value, ? AS datetime_value",
        )
        .bind(date)
        .bind(time)
        .bind(datetime)
        .fetch_one(&mut connection)
        .await?;

        assert_eq!(row.try_get::<Date, _>("date_value")?, date);
        assert_eq!(row.try_get::<Time, _>("time_value")?, time);
        assert_eq!(
            row.try_get::<PrimitiveDateTime, _>("datetime_value")?,
            datetime
        );

        Ok(())
    }

    #[tokio::test]
    /// Verify abandoning a fetch stream retires enough native state for subsequent queries.
    async fn dropped_stream_allows_connection_reuse() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        (&mut connection)
            .execute(
                "CREATE TABLE test (id INTEGER PRIMARY KEY); \
                 INSERT INTO test (id) VALUES (1); \
                 INSERT INTO test (id) VALUES (2)",
            )
            .await?;

        let mut rows = (&mut connection).fetch("SELECT id FROM test ORDER BY id");
        assert!(rows.try_next().await?.is_some());
        drop(rows);

        let row = (&mut connection).fetch_one("SELECT 3").await?;
        assert!(!row.try_get_raw(0)?.is_null());

        Ok(())
    }

    #[tokio::test]
    /// Verify construction and abandonment without polling leave SQL effects unapplied.
    async fn dropped_unpolled_stream_does_not_execute_sql() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;

        let rows = (&mut connection).fetch("CREATE TABLE test (id INTEGER PRIMARY KEY)");
        drop(rows);

        (&mut connection)
            .execute("CREATE TABLE test (id INTEGER PRIMARY KEY)")
            .await?;

        Ok(())
    }

    #[tokio::test]
    /// Verify persistent preparation respects configured capacity and explicit cache clearing.
    async fn bounds_and_clears_statement_cache() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new()
            .statement_cache_capacity(2)
            .connect()
            .await?;

        let literal = SqlStr::from_static("SELECT 1");
        let literal_address = literal.as_str().as_ptr();
        let first = (&mut connection).prepare(literal).await?;
        assert_eq!(first.sql().as_str().as_ptr(), literal_address);

        let dynamic = AssertSqlSafe(String::from("SELECT 2")).into_sql_str();
        let dynamic_address = dynamic.as_str().as_ptr();
        let second = (&mut connection).prepare(dynamic).await?;
        assert_eq!(second.sql().as_str().as_ptr(), dynamic_address);
        assert_eq!(connection.cached_statements_size(), 2);

        (&mut connection)
            .prepare(SqlStr::from_static("SELECT 3"))
            .await?;
        assert_eq!(connection.cached_statements_size(), 2);

        connection.clear_cached_statements().await?;
        assert_eq!(connection.cached_statements_size(), 0);

        Ok(())
    }

    #[tokio::test]
    /// Verify `Executor::describe` infers `NOT NULL` vs nullable columns from Turso table metadata.
    async fn describe_infers_column_nullability_from_schema() -> sqlx_core::Result<()> {
        let mut connection = TursoConnectOptions::new().connect().await?;
        (&mut connection)
            .execute(
                "CREATE TABLE drinks (id INTEGER PRIMARY KEY, slug TEXT NOT NULL, notes TEXT)",
            )
            .await?;

        let described = (&mut connection)
            .describe(SqlStr::from_static(
                "SELECT id, slug, notes, LENGTH(slug) AS slug_len FROM drinks",
            ))
            .await?;
        assert_eq!(
            described.nullable,
            vec![Some(false), Some(false), Some(true), None]
        );

        let star = (&mut connection)
            .describe(SqlStr::from_static("SELECT * FROM drinks"))
            .await?;
        assert_eq!(star.nullable, vec![Some(false), Some(false), Some(true)]);
        Ok(())
    }
}
