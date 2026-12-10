//! Lazy Effect SQL adapters over the shared native async kernel.

use crate::prepared_rows::ReservedNativeRows;
use crate::{
    NativeSession, PreparedSqlRows, PreparedSqlRowsBuilder, PreparedSqlRowsPool, RowDecoder,
    SqlError, SqlKernel, SqlStartupError, SqlStatement,
};
use crate::{PreparedSqlBatch, PreparedSqlBatchItem, PreparedSqlRowLanes};
use crate::{
    effect_fail, effect_from_result, effect_future, effect_provide_some, effect_resource, sql,
};
use effect::__private::prepared_graph::{Description, Environment, FutureContext};
use effect::memory::{FramePool, MemoryError, MemoryPolicy, MetadataLock, SharedFrameValue};
use effect::{
    CleanupFailure, Defect, Effect, Exit, Finalization, NativeContext, PrimaryOutcome, effect,
};
use effect::{sink, stream};
use futures_util::FutureExt;
use futures_util::lock::Mutex as InputMutex;
use sqlx::{Decode, Row, Turso, TursoPool, Type};
use std::{
    borrow::Borrow,
    future::Future,
    panic::{AssertUnwindSafe, catch_unwind},
    sync::{Arc, Mutex},
};

/// Borrowed or owned infallible cancellation probe hoisted before a row loop or connection wait.
trait SqlCancellationProbe: Send {
    /// Report whether cooperative cancellation has been requested.
    fn is_requested(&self) -> bool;
}
impl SqlCancellationProbe for &effect::Cancellation {
    /// Read the already-resolved native cancellation token directly.
    fn is_requested(&self) -> bool {
        effect::Cancellation::is_requested(self)
    }
}
impl SqlCancellationProbe for effect::__private::prepared_graph::FutureContext<SqlError> {
    /// Read the cancellation flag tracked by the prepared graph.
    fn is_requested(&self) -> bool {
        Self::is_requested(self)
    }
}
impl SqlCancellationProbe for &mut effect::__private::prepared_graph::FutureContext<SqlError> {
    /// Read the cancellation flag tracked by the borrowed prepared graph context.
    fn is_requested(&self) -> bool {
        effect::__private::prepared_graph::FutureContext::is_requested(self)
    }
}

/// SQL capability selected by an application's sole environment type R.
pub trait HasSqlClient {
    /// Retain the selected pool/service handle, without opening a connection during projection.
    fn sql_client(&self) -> &SqlClient;
}

/// Type-level distinction for a fresh factory, inferred by statement-taking methods.
#[doc(hidden)]
pub struct FreshStatement;
/// Type-level distinction for a transferred statement or construction Result.
#[doc(hidden)]
pub struct OwnedStatement;

/// Borrowed SQL cell representation copied into preadmitted byte buffers.
#[derive(Clone, Copy, Debug)]
pub enum PreparedSqlBytesKind {
    /// Decode UTF-8 text and retain its bytes.
    Text,
    /// Decode binary data.
    Blob,
}

/// Actual outer and cursor future/completion frame layouts for a prepared
/// atomic SQL operation. Each pending/completion pair can be live simultaneously.
#[derive(Clone, Copy, Debug)]
pub struct PreparedSqlFrameDemand {
    /// Outer contextual future frame.
    pub outer_pending: std::alloc::Layout,
    /// Outer completion transition frame.
    pub outer_completion: std::alloc::Layout,
    /// Nested cursor future frame.
    pub cursor_pending: std::alloc::Layout,
    /// Nested cursor completion transition frame.
    pub cursor_completion: std::alloc::Layout,
    /// Nested interpreter outcome frame.
    pub cursor_output: std::alloc::Layout,
    /// Nested interpreter terminal store frame.
    pub cursor_store: std::alloc::Layout,
    /// Nested operation entry frame.
    pub cursor_entry: std::alloc::Layout,
    /// Nested context entry and restore frame layouts.
    pub cursor_instrumentation: effect::memory::PreparedContextualDemand,
}

impl PreparedSqlFrameDemand {
    /// Combine outer recipe frame layouts with the nested cursor's transition requirements.
    const fn new(
        (outer_pending, outer_completion): (std::alloc::Layout, std::alloc::Layout),
        cursor: effect::PreparedContextualFutureLayouts,
    ) -> Self {
        Self {
            outer_pending,
            outer_completion,
            cursor_pending: cursor.pending,
            cursor_completion: cursor.completion,
            cursor_output: cursor.output,
            cursor_store: cursor.store,
            cursor_entry: cursor.entry,
            cursor_instrumentation: cursor.instrumentation,
        }
    }

    /// Maximum simultaneously live work frames for this operation.
    #[must_use]
    pub const fn work_frames(&self) -> usize {
        11
    }

    /// Smallest uniform frame layout that accommodates each reported frame.
    /// Transitive pointees and native provider allocations are separate.
    ///
    /// # Errors
    /// Returns a layout error if the maximum required native execution frame cannot be represented.
    pub fn maximum_layout(&self) -> Result<std::alloc::Layout, effect::memory::MemoryError> {
        let context = self.cursor_instrumentation;
        let layouts = [
            self.outer_pending,
            self.outer_completion,
            self.cursor_pending,
            self.cursor_completion,
            self.cursor_output,
            self.cursor_store,
            self.cursor_entry,
            context.entry_tag,
            context.restore,
            context.invoke,
            context.restore_tag,
        ];
        let size = layouts
            .iter()
            .map(std::alloc::Layout::size)
            .max()
            .unwrap_or(0);
        let align = layouts
            .iter()
            .map(std::alloc::Layout::align)
            .max()
            .unwrap_or(1);
        std::alloc::Layout::from_size_align(size, align)
            .map(|layout| layout.pad_to_align())
            .map_err(|_| effect::memory::MemoryError::InvalidLayout)
    }
}

/// Atomic batch Effect and its exact outer and cursor frame requirements.
pub type PreparedSqlBatchEffect<A, R> = (
    Effect<PreparedSqlRows<PreparedSqlBatchItem<A>>, SqlError, R>,
    PreparedSqlFrameDemand,
);

/// Build a contextual SQL future and report its work-frame layouts for the selected mode.
fn contextual_sql<A, R, F, P>(
    factory: F,
    prepared: bool,
) -> (
    Effect<A, SqlError, R>,
    (std::alloc::Layout, std::alloc::Layout),
)
where
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(Arc<R>, NativeContext) -> P + Send + Sync + 'static,
    P: Future<Output = Exit<A, SqlError>> + Send + 'static,
{
    contextual_sql_with_refusal(factory, prepared, None)
}

/// Build the contextual recipe or retain a prior admission refusal in caller-selected backing.
fn contextual_sql_with_refusal<A, R, F, P>(
    factory: F,
    prepared: bool,
    refusal: Option<(&FramePool<'static>, MemoryError)>,
) -> (
    Effect<A, SqlError, R>,
    (std::alloc::Layout, std::alloc::Layout),
)
where
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(Arc<R>, NativeContext) -> P + Send + Sync + 'static,
    P: Future<Output = Exit<A, SqlError>> + Send + 'static,
{
    let layouts = Effect::<A, SqlError, R>::prepared_exit_future_with_context_layouts(&factory);
    let program = if let Some((recipes, error)) = refusal {
        effect_fail! { pool: recipes, error: error, on_capacity: SqlError::Memory, }
    } else if prepared {
        effect_future! { exit_with_context; body: factory, on_capacity: SqlError::Memory, }
    } else {
        effect_future! { exit_with_context; body: factory, }
    };
    (program, layouts)
}

/// Compute the stored future layouts and use the supplied frames to retain the recipe or its admission refusal.
fn contextual_sql_in<A, R, F, P>(
    recipes: &FramePool<'static>,
    factory: F,
    refusal: Option<MemoryError>,
) -> (
    Effect<A, SqlError, R>,
    (std::alloc::Layout, std::alloc::Layout),
)
where
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(Arc<R>, NativeContext) -> P + Send + Sync + 'static,
    P: Future<Output = Exit<A, SqlError>> + Send + 'static,
{
    let layouts = Effect::<A, SqlError, R>::stored_exit_future_with_context_layouts(&factory);
    let storage = refusal.map_or_else(
        || effect! { construction; pool: recipes, on_capacity: SqlError::Memory, },
        Err,
    );
    let program = match storage {
        Ok(storage) => effect_future! { exit_with_context; storage: &storage, body: factory, },
        Err(error) => effect_fail! { pool: recipes, error: error, on_capacity: SqlError::Memory, },
    };
    (program, layouts)
}

/// Synchronized one-use ownership of a prepared batch; taking it prevents replay.
type BatchInput = MetadataLock<Option<PreparedSqlBatch>>;

/// Place a concrete SQL operation capture into an already prepared shared frame.
fn reserve_sql_capture<T: Send + Sync + 'static>(
    input: T,
    frames: &FramePool<'static>,
) -> Result<SharedFrameValue<T>, MemoryError> {
    Ok(frames.reserve()?.initialize_shared(input))
}

/// Store the batch transfer cell inline or in caller-selected prepared capture backing.
enum AtomicBatchInput {
    /// Retain the one-shot batch transfer cell inside the recipe.
    Ordinary(
        /// The pending input consumed by the batch.
        BatchInput,
    ),
    /// Retain the transfer cell through an admitted prepared frame.
    Selected(
        /// A shared handle to the one-shot cell in caller-selected backing.
        SharedFrameValue<BatchInput>,
    ),
}
impl AtomicBatchInput {
    /// Store the one-shot batch cell inline or share it in a prepared frame before retaining it in the recipe.
    fn new(
        batch: PreparedSqlBatch,
        frames: Option<&FramePool<'static>>,
    ) -> Result<Self, MemoryError> {
        let input = BatchInput::new(Some(batch));
        match frames {
            Some(frames) => reserve_sql_capture(input, frames).map(Self::Selected),
            None => Ok(Self::Ordinary(input)),
        }
    }
    /// Borrow the batch cell while keeping its original backing live.
    fn get(&self) -> &BatchInput {
        match self {
            Self::Ordinary(input) => input,
            Self::Selected(input) => input.value(),
        }
    }
    /// Report whether the batch transfer cell resides in caller-selected backing.
    const fn is_selected(&self) -> bool {
        matches!(self, Self::Selected(_))
    }
    /// Retain another owner of the selected frame when execution needs to outlive this recipe handle.
    fn selected(&self) -> Result<Option<SharedFrameValue<BatchInput>>, MemoryError> {
        match self {
            Self::Selected(input) => input.try_clone().map(Some),
            Self::Ordinary(_) => Ok(None),
        }
    }
}

/// Inert statement input: a fresh factory is reusable; an owned statement/Result transfers once.
///
/// This boundary never clones bindings or application payloads. Its first validation
/// failure remains the original SQL error, and later attempts report consumption.
pub trait StatementSource<Kind>: Send + 'static {
    /// Prepare a lazy factory without executing SQL or evaluating a caller factory.
    #[must_use = "the returned factory is inert until a SQL operation invokes it"]
    fn into_factory(self) -> impl Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static;
}
impl<F> StatementSource<FreshStatement> for F
where
    F: Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static,
{
    /// Retain a reusable factory; it supplies a fresh native argument owner per execution.
    fn into_factory(self) -> impl Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static {
        self
    }
}
impl StatementSource<OwnedStatement> for SqlStatement {
    /// Retain one moved statement behind checked one-use ownership.
    fn into_factory(self) -> impl Fn() -> Result<Self, SqlError> + Send + Sync + 'static {
        one_statement(self)
    }
}
impl StatementSource<OwnedStatement> for Result<SqlStatement, SqlError> {
    /// Retain either one moved statement or its original inert validation failure.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn into_factory(self) -> impl Fn() -> Self + Send + Sync + 'static {
        let input = InputMutex::new(Some(self));
        move || {
            // No user callback runs under this gate. Its first successful claim
            // owns the only input; concurrent losing calls are already consumed.
            input
                .try_lock()
                .and_then(|mut input| input.take())
                .ok_or(SqlError::Consumed)?
        }
    }
}
impl StatementSource<OwnedStatement> for crate::PreparedSqlStatement {
    /// Transfer the prepared statement into a factory that materializes it on first use.
    fn into_factory(self) -> impl Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static {
        prepared_statement_factory(Ok(self))
    }
}
impl StatementSource<OwnedStatement>
    for Result<crate::PreparedSqlStatement, crate::PreparedSqlStatementError>
{
    /// Transfer either the prepared statement or its original construction failure into the one-shot factory.
    fn into_factory(self) -> impl Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static {
        prepared_statement_factory(self)
    }
}
#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
/// Keep the statement pending until its materialization charge succeeds, then transfer it exactly once.
fn prepared_statement_factory(
    input: Result<crate::PreparedSqlStatement, crate::PreparedSqlStatementError>,
) -> impl Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static {
    let input = InputMutex::new(Some(input));
    move || {
        let mut pending = input
            .try_lock()
            .ok_or(SqlError::Memory(MemoryError::Busy))?;
        let charge = match pending.as_ref() {
            Some(Ok(statement)) => statement.reserve_materialization()?,
            _ => None,
        };
        let input = pending.take();
        drop(pending);
        match input {
            Some(Ok(statement)) => {
                let mut native = statement.materialize_reserved(charge)?;
                native.retention.prepared_source = Some(statement);
                Ok(native)
            }
            Some(Err(crate::PreparedSqlStatementError::Memory(error))) => {
                Err(SqlError::Memory(error))
            }
            Some(Err(error)) => Err(SqlError::PreparedStatement(error)),
            None => Err(SqlError::Consumed),
        }
    }
}

/// Immutable SQL service configuration; each run acquires a fresh native execution owner.
#[derive(Clone, crate::EffectEnvironment)]
#[effect_environment(sql_client = self)]
#[must_use]
pub struct SqlClient {
    /// Shared native kernel; cloned clients share configuration, not leases.
    kernel: SqlKernel,
    /// Shares the kernel's existing identity allocation; authority is mandatory by type.
    recipes: Arc<effect::memory::FramePool<'static>>,
}
impl SqlClient {
    /// Select a caller-owned local `SQLx` pool and regional recipe authority.
    /// Construction is inert and never creates a runtime. Execute programs also
    /// require caller `RunFrames` supplied by their execution context.
    pub fn new(pool: TursoPool, recipes: effect::memory::FramePool<'static>) -> Self {
        let recipes = Arc::new(recipes);
        Self {
            kernel: SqlKernel::with_identity(pool, recipes.clone()),
            recipes,
        }
    }
    /// Validate the `SQLx`/Turso native domain before acquiring a pool.
    /// `None` selects ordinary provider-managed allocation. Either strict
    /// memory policy requires a verified native VM byte envelope.
    #[expect(
        clippy::result_large_err,
        reason = "preserves the owned SQL startup error"
    )]
    ///
    /// # Errors
    /// Returns `MissingNativeMemoryEnvelope` for any supplied memory policy because the native provider has no matching envelope.
    pub const fn validate_native_memory(
        policy: Option<MemoryPolicy>,
    ) -> Result<(), SqlStartupError> {
        match policy {
            None => Ok(()),
            Some(policy) => Err(SqlStartupError::MissingNativeMemoryEnvelope(policy)),
        }
    }

    /// Validate native memory selection before invoking the caller's pool factory.
    /// The factory runs once on successful validation. The returned client owns
    /// that pool through the ordinary SQL kernel.
    #[expect(
        clippy::result_large_err,
        reason = "preserves the owned SQL startup error"
    )]
    ///
    /// # Errors
    /// Returns a native memory policy validation error before invoking the factory, or the pool acquisition error.
    pub async fn open<F>(
        native_memory: Option<MemoryPolicy>,
        recipes: effect::memory::FramePool<'static>,
        acquire_pool: impl FnOnce() -> F,
    ) -> Result<Self, SqlStartupError>
    where
        F: Future<Output = Result<TursoPool, SqlError>>,
    {
        Self::validate_native_memory(native_memory)?;
        Ok(Self::new(acquire_pool().await?, recipes))
    }

    /// Select an existing pool for prepared graph SQL cursor and settlement
    /// diagnostics. Root transactions preclaim six slots and nested savepoints
    /// preclaim three, separately from the graph's own panic demand.
    pub fn with_prepared_panic_diagnostics(mut self, pool: Arc<effect::PreparedPanicPool>) -> Self {
        self.kernel = self.kernel.with_prepared_panic_diagnostics(pool);
        self
    }

    /// Claim the separate transaction panic slots when preadmitted diagnostics have been configured.
    fn reserve_transaction_panics(
        &self,
    ) -> Result<Option<crate::kernel::TransactionPanicReservations>, effect::memory::MemoryError>
    {
        let Some(pool) = self.kernel.prepared_panic_diagnostics() else {
            return Ok(None);
        };
        let [
            cursor,
            begin,
            transition,
            close_rollback,
            close_settle,
            close_dispose,
        ] = pool.try_reserve_group()?;
        Ok(Some(crate::kernel::TransactionPanicReservations {
            cursor,
            begin,
            transition,
            close_rollback,
            close_settle,
            close_dispose,
        }))
    }
    /// Select prepared retained rows for incremental cursors.
    pub fn with_rows_pool(mut self, pool: Arc<sqlx::PreparedTursoRowsPool>) -> Self {
        self.kernel = self.kernel.with_rows_pool(pool);
        self
    }
    /// Select exclusive preprepared driver registries for incremental cursors.
    pub fn with_row_lanes(mut self, lanes: Arc<PreparedSqlRowLanes>) -> Self {
        self.kernel = self.kernel.with_row_lanes(lanes);
        self
    }
    /// Select the prepared controls used by new native sessions.
    pub fn with_session_pool(mut self, pool: Arc<crate::PreparedSqlSessionPool>) -> Self {
        self.kernel = self.kernel.with_session_pool(pool);
        self
    }
    /// Select a shared, nonblocking work-slot limit for pending `SQLx` acquisitions.
    ///
    /// # Errors
    /// Returns `UnsupportedRunContract` unless the admission resource uses slot units.
    pub fn with_pending_checkout_admission(
        mut self,
        admission: Arc<effect::memory::Admission<'static, 1>>,
    ) -> Result<Self, effect::memory::MemoryError> {
        self.kernel = self.kernel.with_pending_checkout_admission(admission)?;
        Ok(self)
    }
    /// Retain the shared native kernel for Identity store trait calls and checked `SQLx` use.
    #[must_use]
    pub const fn kernel(&self) -> &SqlKernel {
        &self.kernel
    }
    /// Execute with an explicit transaction and a preclaimed fixed output.
    /// Native driver/parser/row and returned-value pointee allocations remain separate.
    pub fn query_into_rows_atomic<M, A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<A>>,
    ) -> Effect<PreparedSqlRows<A>, SqlError, R> {
        self.query_into_rows_atomic_selected(statement, decoder, rows)
    }

    /// Build a one-use prepared graph description for an atomic decoded query.
    /// The actual environment is borrowed only during each synchronous decoder
    /// projection; native provider and decoded pointee allocations remain separate.
    pub fn query_into_rows_atomic_prepared<M, A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<A>>,
    ) -> impl effect::__private::prepared_graph::Description<
        Value = PreparedSqlRows<A>,
        Error = SqlError,
        Env = R,
    > {
        let client = self.clone();
        let statement = statement.into_factory();
        effect::effect_prepare! { description; program: effect::effect_future! { exit_with_context; body: move |environment: effect::__private::prepared_graph::Environment<R>, mut context: effect::__private::prepared_graph::FutureContext<SqlError>| async move {
            if context.is_requested() { return Exit::Interrupted; }
            if !decoder.has_borrowed_decoder_with_env() { return Exit::Fail(SqlError::Decode(crate::RowError::MissingBorrowedDecoder)); }
            let connection = match acquire_transaction_connection(&client.kernel, &mut context).await { Ok(value) => value, Err(exit) => return exit };
            let first = match client.kernel.reserve_optional_rows() { Ok(value) => value, Err(error) => return error.into_exit() };
            let panics = match client.reserve_transaction_panics() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let builder = match rows.reserve() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let reservation = match client.kernel.reserve_optional_session() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let cleanup = match client.kernel.reserve_optional_cleanup() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let statement = match statement() { Ok(statement) => statement, Err(error) => return error.into_exit() };
            let body = PreparedTransactionQuery {
                statement, destinations: PreparedRowsDestination { rows: builder, decoder, environment }, first,
            };
            run_prepared_transaction(client.kernel, reservation, connection, cleanup, panics, context, body).await
        } } }
    }

    /// Construct the atomic query with outer and cursor futures in selected
    /// run frames, returning their exact layouts.
    pub fn query_into_rows_atomic_with_frames<M, A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<A>>,
    ) -> (
        Effect<PreparedSqlRows<A>, SqlError, R>,
        PreparedSqlFrameDemand,
    ) {
        let client = self.clone();
        let recipes = self.recipes.as_ref();
        let statement = reserve_sql_capture(statement.into_factory(), recipes);
        let refusal = statement.as_ref().err().map(|error| (recipes, *error));
        let cursor_layouts = query_cursor_layouts(query_cursor::<R, RowsDestination<A, R>>);
        let factory = move |env: Arc<R>, context: NativeContext| {
            let client = client.clone();
            let statement = statement
                .as_ref()
                .map_err(|error| *error)
                .and_then(SharedFrameValue::try_clone);
            let decoder = decoder.try_clone();
            let rows = rows.clone();
            async move {
                match AssertUnwindSafe(async move {
                    let cancellation = match context.cancellation() {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let statement = match statement {
                        Ok(statement) => statement,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let decoder = match decoder {
                        Ok(decoder) => decoder,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if !decoder.has_borrowed_decoder_with_env() {
                        return Exit::Fail(SqlError::Decode(
                            crate::RowError::MissingBorrowedDecoder,
                        ));
                    }
                    let connection =
                        match acquire_transaction_connection(&client.kernel, cancellation).await {
                            Ok(value) => value,
                            Err(exit) => return exit,
                        };
                    let first = match client.kernel.reserve_optional_rows() {
                        Ok(value) => value,
                        Err(error) => return error.into_exit(),
                    };
                    let cursor_frames = match reserve_query_cursor(
                        &context,
                        query_cursor::<R, RowsDestination<A, R>>,
                    ) {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let builder = match rows.reserve() {
                        Ok(builder) => builder,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let reservation = match client.kernel.reserve_optional_callback_session() {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let cleanup = match client.kernel.reserve_optional_cleanup() {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let statement = match statement.value()() {
                        Ok(statement) => statement,
                        Err(error) => return error.into_exit(),
                    };
                    run_transaction_async(
                        client.kernel,
                        reservation,
                        Some(connection),
                        cleanup,
                        env,
                        context,
                        move |tx, env, _| async move {
                            let input =
                                rows_cursor_input(tx.session, statement, builder, decoder, first);
                            cursor_frames.run(input, env, query_cursor::<R, _>).await
                        },
                    )
                    .await
                })
                .catch_unwind()
                .await
                {
                    Ok(outcome) => outcome,
                    Err(panic) => Exit::Die(Defect::from_panic(panic)),
                }
            }
        };
        let (program, outer_layouts) = contextual_sql_with_refusal(factory, true, refusal);
        (
            program,
            PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts),
        )
    }

    /// Assemble the atomic typed query and admit cursor work through the selected recipe backing.
    fn query_into_rows_atomic_selected<M, A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<A>>,
    ) -> Effect<PreparedSqlRows<A>, SqlError, R> {
        let client = self.clone();
        let recipes = self.recipes.as_ref();
        let statement = match reserve_sql_capture(statement.into_factory(), recipes) {
            Ok(statement) => statement,
            Err(error) => {
                return effect_fail! { pool: recipes, error: error, on_capacity: SqlError::Memory, };
            }
        };
        let factory = move |env: Arc<R>, context: NativeContext| {
            let client = client.clone();
            let statement = statement.try_clone();
            let decoder = decoder.try_clone();
            let rows = rows.clone();
            async move {
                match AssertUnwindSafe(async move {
                    let cancellation = match context.cancellation() {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let statement = match statement {
                        Ok(statement) => statement,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let decoder = match decoder {
                        Ok(decoder) => decoder,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if !decoder.has_borrowed_decoder_with_env() {
                        return Exit::Fail(SqlError::Decode(
                            crate::RowError::MissingBorrowedDecoder,
                        ));
                    }
                    let connection =
                        match acquire_prepared_connection(&client.kernel, cancellation).await {
                            Ok(value) => value,
                            Err(exit) => return exit,
                        };
                    let builder = match rows.reserve() {
                        Ok(builder) => builder,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let reservation = match client.kernel.reserve_optional_callback_session() {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let first = match client.kernel.reserve_optional_rows() {
                        Ok(value) => value,
                        Err(error) => return error.into_exit(),
                    };
                    let cleanup = match client.kernel.reserve_optional_cleanup() {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let statement = match statement.value()() {
                        Ok(statement) => statement,
                        Err(error) => return error.into_exit(),
                    };
                    run_transaction_async(
                        client.kernel,
                        reservation,
                        connection,
                        cleanup,
                        env,
                        context,
                        move |tx, env, context| {
                            let input =
                                rows_cursor_input(tx.session, statement, builder, decoder, first);
                            query_cursor(input, env, context)
                        },
                    )
                    .await
                })
                .catch_unwind()
                .await
                {
                    Ok(outcome) => outcome,
                    Err(panic) => Exit::Die(Defect::from_panic(panic)),
                }
            }
        };
        contextual_sql(factory, false).0
    }
    /// Execute atomically and retain one prepared buffer per decoded text/blob row.
    /// All destinations are claimed before statement construction or transaction begin.
    pub fn query_bytes_into_rows_atomic<M, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> Effect<PreparedSqlRows<effect::memory::BufferLease<'static>>, SqlError, R> {
        self.query_bytes_into_rows_atomic_selected(statement, column, kind, rows, buffers)
    }

    /// Build a one-use prepared graph description for an atomic text/blob
    /// query. The graph owns its execution frames; `SQLx`, native VM and caller
    /// pointee allocations remain separate from that graph backing.
    pub fn query_bytes_into_rows_atomic_prepared<M, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> impl effect::__private::prepared_graph::Description<
        Value = PreparedSqlRows<effect::memory::BufferLease<'static>>,
        Error = SqlError,
        Env = R,
    > {
        let client = self.clone();
        let statement = statement.into_factory();
        effect::effect_prepare! { description; program: effect::effect_future! { exit_with_context; body: move |_environment: effect::__private::prepared_graph::Environment<R>, mut context: effect::__private::prepared_graph::FutureContext<SqlError>| async move {
            if context.is_requested() { return Exit::Interrupted; }
            let connection = match acquire_transaction_connection(&client.kernel, &mut context).await { Ok(value) => value, Err(exit) => return exit };
            let first = match client.kernel.reserve_optional_rows() { Ok(value) => value, Err(error) => return error.into_exit() };
            let panics = match client.reserve_transaction_panics() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let destinations = match PreparedBytesDestinations::reserve(&rows, &buffers) { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let reservation = match client.kernel.reserve_optional_session() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let cleanup = match client.kernel.reserve_optional_cleanup() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let statement = match statement() { Ok(statement) => statement, Err(error) => return error.into_exit() };
            let body = PreparedTransactionQuery {
                statement, destinations: BytesDestination { destinations, column, kind }, first,
            };
            run_prepared_transaction(client.kernel, reservation, connection, cleanup, panics, context, body).await
        } } }
    }

    /// Construct the atomic text/blob query with both outer and cursor future
    /// frames selected explicitly. Native provider and interpreter allocations
    /// beyond those frames remain separate.
    pub fn query_bytes_into_rows_atomic_with_frames<M, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> (
        Effect<PreparedSqlRows<effect::memory::BufferLease<'static>>, SqlError, R>,
        PreparedSqlFrameDemand,
    ) {
        let client = self.clone();
        let recipes = self.recipes.as_ref();
        let statement = reserve_sql_capture(statement.into_factory(), recipes);
        let refusal = statement.as_ref().err().map(|error| (recipes, *error));
        let cursor_layouts = query_cursor_layouts(query_cursor::<R, BytesDestination>);
        let factory = move |env: Arc<R>, context: NativeContext| {
            let client = client.clone();
            let statement = statement
                .as_ref()
                .map_err(|error| *error)
                .and_then(SharedFrameValue::try_clone);
            let column = column.try_clone();
            let rows = rows.clone();
            let buffers = buffers.clone();
            async move {
                let column = match column {
                    Ok(column) => column,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                match AssertUnwindSafe(async move {
                    let cancellation = match context.cancellation() {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let statement = match statement {
                        Ok(statement) => statement,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let connection =
                        match acquire_transaction_connection(&client.kernel, cancellation).await {
                            Ok(value) => value,
                            Err(exit) => return exit,
                        };
                    let first = match client.kernel.reserve_optional_rows() {
                        Ok(value) => value,
                        Err(error) => return error.into_exit(),
                    };
                    let cursor_frames =
                        match reserve_query_cursor(&context, query_cursor::<R, BytesDestination>) {
                            Ok(value) => value,
                            Err(error) => return Exit::Fail(SqlError::Memory(error)),
                        };
                    let destinations = match PreparedBytesDestinations::reserve(&rows, &buffers) {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let reservation = match client.kernel.reserve_optional_callback_session() {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let cleanup = match client.kernel.reserve_optional_cleanup() {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let statement = match statement.value()() {
                        Ok(statement) => statement,
                        Err(error) => return error.into_exit(),
                    };
                    run_transaction_async(
                        client.kernel,
                        reservation,
                        Some(connection),
                        cleanup,
                        env,
                        context,
                        move |tx, env, _| async move {
                            let input = QueryCursorInput {
                                session: tx.session,
                                statement,
                                destinations: BytesDestination {
                                    destinations,
                                    column,
                                    kind,
                                },
                                first,
                            };
                            cursor_frames.run(input, env, query_cursor::<R, _>).await
                        },
                    )
                    .await
                })
                .catch_unwind()
                .await
                {
                    Ok(outcome) => outcome,
                    Err(panic) => Exit::Die(Defect::from_panic(panic)),
                }
            }
        };
        let (program, outer_layouts) = contextual_sql_with_refusal(factory, true, refusal);
        (
            program,
            PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts),
        )
    }

    /// Assemble the atomic byte query with a preadmitted destination and report its cursor demand.
    fn query_bytes_into_rows_atomic_selected<M, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> Effect<PreparedSqlRows<effect::memory::BufferLease<'static>>, SqlError, R> {
        let client = self.clone();
        let recipes = self.recipes.as_ref();
        let statement = match reserve_sql_capture(statement.into_factory(), recipes) {
            Ok(statement) => statement,
            Err(error) => {
                return effect_fail! { pool: recipes, error: error, on_capacity: SqlError::Memory, };
            }
        };
        let factory = move |env: Arc<R>, context: NativeContext| {
            let client = client.clone();
            let statement = statement.try_clone();
            let column = column.try_clone();
            let rows = rows.clone();
            let buffers = buffers.clone();
            async move {
                let column = match column {
                    Ok(column) => column,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                match AssertUnwindSafe(async move {
                    let cancellation = match context.cancellation() {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let statement = match statement {
                        Ok(statement) => statement,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let connection =
                        match acquire_prepared_connection(&client.kernel, cancellation).await {
                            Ok(value) => value,
                            Err(exit) => return exit,
                        };
                    let destinations = match PreparedBytesDestinations::reserve(&rows, &buffers) {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let reservation = match client.kernel.reserve_optional_callback_session() {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let first = match client.kernel.reserve_optional_rows() {
                        Ok(value) => value,
                        Err(error) => return error.into_exit(),
                    };
                    let cleanup = match client.kernel.reserve_optional_cleanup() {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let statement = match statement.value()() {
                        Ok(statement) => statement,
                        Err(error) => return error.into_exit(),
                    };
                    run_transaction_async(
                        client.kernel,
                        reservation,
                        connection,
                        cleanup,
                        env,
                        context,
                        move |tx, env, context| {
                            let input = QueryCursorInput {
                                session: tx.session,
                                statement,
                                destinations: BytesDestination {
                                    destinations,
                                    column,
                                    kind,
                                },
                                first,
                            };
                            query_cursor(input, env, context)
                        },
                    )
                    .await
                })
                .catch_unwind()
                .await
                {
                    Ok(outcome) => outcome,
                    Err(panic) => Exit::Die(Defect::from_panic(panic)),
                }
            }
        };
        contextual_sql(factory, false).0
    }
    /// Run an owned batch in one explicit transaction. The output capacity
    /// counts both decoded rows and statement-result metadata items.
    pub fn batch_into_rows_atomic<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
    ) -> Effect<PreparedSqlRows<PreparedSqlBatchItem<A>>, SqlError, R> {
        self.batch_into_rows_atomic_selected(batch, decoder, rows)
    }

    /// Build a one-use prepared graph description for an owned decoded batch.
    /// Publish the batch through a prepared graph input after admission.
    #[must_use]
    pub fn batch_into_rows_atomic_prepared<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        mut batch: PreparedSqlBatch,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
    ) -> impl effect::__private::prepared_graph::Description<
        Value = PreparedSqlRows<PreparedSqlBatchItem<A>>,
        Error = SqlError,
        Env = R,
    > + use<A, R> {
        let client = self.clone();
        effect::effect_prepare! { description; program: effect::effect_future! { exit_with_context; body: move |environment: effect::__private::prepared_graph::Environment<R>, mut context: effect::__private::prepared_graph::FutureContext<SqlError>| async move {
            if context.is_requested() { return Exit::Interrupted; }
            if !decoder.has_borrowed_decoder_with_env() { return Exit::Fail(SqlError::Decode(crate::RowError::MissingBorrowedDecoder)); }
            let connection = match acquire_transaction_connection(&client.kernel, &mut context).await { Ok(value) => value, Err(exit) => return exit };
            let first = if batch.is_empty() { None } else { match client.kernel.reserve_optional_rows() { Ok(value) => value, Err(error) => return error.into_exit() } };
            let panics = match client.reserve_transaction_panics() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let builder = match rows.reserve() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let reservation = match client.kernel.reserve_optional_session() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let cleanup = match client.kernel.reserve_optional_cleanup() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            if batch.len() > builder.capacity() { return Exit::Fail(SqlError::RowLimit { limit: builder.capacity() }); }
            if let Err(error) = batch.materialize_all() { return error.into_exit(); }
            let destination = PreparedBatchRowsDestination { rows: builder, decoder, environment };
            let body = PreparedTransactionBatch { batch, destination, first };
            run_prepared_transaction(client.kernel, reservation, connection, cleanup, panics, context, body).await
        } } }
    }

    /// Construct the atomic batch with its outer future and completion in
    /// selected run frames, returning their exact layouts.
    pub fn batch_into_rows_atomic_with_frames<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
    ) -> PreparedSqlBatchEffect<A, R> {
        let client = self.clone();
        let recipes = self.recipes.as_ref();
        let batch = reserve_sql_capture(BatchInput::new(Some(batch)), recipes);
        let refusal = batch.as_ref().err().copied();
        let cursor_layouts = batch_cursor_layouts(batch_cursor::<R, BatchRowsDestination<A, R>>);
        let factory = move |env: Arc<R>, context: NativeContext| {
            let client = client.clone();
            let decoder = decoder.try_clone();
            let batch = batch
                .as_ref()
                .map_err(|error| *error)
                .and_then(SharedFrameValue::try_clone);
            let rows = rows.clone();
            async move {
                let cancellation = match context.cancellation() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                let batch = match batch {
                    Ok(batch) => batch,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let batch = batch.value();
                let decoder = match decoder {
                    Ok(decoder) => decoder,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if !decoder.has_borrowed_decoder_with_env() {
                    return Exit::Fail(SqlError::Decode(crate::RowError::MissingBorrowedDecoder));
                }
                let needs_row = match batch_needs_row(batch) {
                    Ok(needs_row) => needs_row,
                    Err(error) => return error.into_exit(),
                };
                let connection =
                    match acquire_transaction_connection(&client.kernel, cancellation).await {
                        Ok(connection) => connection,
                        Err(exit) => return exit,
                    };
                #[expect(
                    clippy::result_large_err,
                    reason = "retains owned SQL diagnostics without an extra heap allocation"
                )]
                let input = (|| {
                    let first = reserve_batch_first_row(batch, &client.kernel, Some(needs_row))?;
                    let frames = reserve_batch_cursor(
                        &context,
                        batch_cursor::<R, BatchRowsDestination<A, R>>,
                    )
                    .map_err(SqlError::Memory)?;
                    let builder = rows.reserve().map_err(SqlError::Memory)?;
                    let reservation = client
                        .kernel
                        .reserve_optional_callback_session()
                        .map_err(SqlError::Memory)?;
                    let cleanup = client
                        .kernel
                        .reserve_optional_cleanup()
                        .map_err(SqlError::Memory)?;
                    let (batch, builder) = take_batch_input(batch, builder)?;
                    Ok::<_, SqlError>((frames, batch, builder, reservation, first, cleanup))
                })();
                let (frames, batch, builder, reservation, first, cleanup) = match input {
                    Ok(input) => input,
                    Err(error) => return error.into_exit(),
                };
                let destination = BatchRowsDestination {
                    rows: builder,
                    decoder,
                };
                run_framed_batch_transaction(
                    client.kernel,
                    connection,
                    frames,
                    (batch, destination, reservation, first, cleanup),
                    env,
                    context,
                    batch_cursor::<R, _>,
                )
                .await
            }
        };
        let (program, outer_layouts) = contextual_sql_in(recipes, factory, refusal);
        (
            program,
            PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts),
        )
    }

    /// Assemble the typed atomic batch while retaining the kernel used for connection admission.
    fn batch_into_rows_atomic_selected<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
    ) -> Effect<PreparedSqlRows<PreparedSqlBatchItem<A>>, SqlError, R> {
        batch_rows_atomic_selected_in(
            self.kernel.clone(),
            self.recipes.as_ref(),
            batch,
            decoder,
            rows,
        )
    }
    /// Atomically execute a batch with preadmitted text/blob row buffers.
    /// Result metadata consumes an output position and releases its unused buffer.
    pub fn batch_bytes_into_rows_atomic<R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> Effect<
        PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
        SqlError,
        R,
    > {
        self.batch_bytes_into_rows_atomic_selected(batch, column, kind, rows, buffers)
    }

    /// Build a one-use prepared graph description for an owned text/blob batch.
    /// Publish the batch through a prepared graph input after admission.
    #[must_use]
    pub fn batch_bytes_into_rows_atomic_prepared<R: Send + Sync + 'static>(
        &self,
        mut batch: PreparedSqlBatch,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> impl effect::__private::prepared_graph::Description<
        Value = PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
        Error = SqlError,
        Env = R,
    > + use<R> {
        let client = self.clone();
        effect::effect_prepare! { description; program: effect::effect_future! { exit_with_context; body: move |_environment: effect::__private::prepared_graph::Environment<R>, mut context: effect::__private::prepared_graph::FutureContext<SqlError>| async move {
            if context.is_requested() { return Exit::Interrupted; }
            let connection = match acquire_transaction_connection(&client.kernel, &mut context).await { Ok(value) => value, Err(exit) => return exit };
            let first = if batch.is_empty() { None } else { match client.kernel.reserve_optional_rows() { Ok(value) => value, Err(error) => return error.into_exit() } };
            let panics = match client.reserve_transaction_panics() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let destination = match BatchBytesDestination::reserve(&rows, &buffers, column, kind) { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let reservation = match client.kernel.reserve_optional_session() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            let cleanup = match client.kernel.reserve_optional_cleanup() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            if batch.len() > destination.rows.capacity() { return Exit::Fail(SqlError::RowLimit { limit: destination.rows.capacity() }); }
            if let Err(error) = batch.materialize_all() { return error.into_exit(); }
            let body = PreparedTransactionBatch { batch, destination, first };
            run_prepared_transaction(client.kernel, reservation, connection, cleanup, panics, context, body).await
        } } }
    }

    /// Construct the atomic text/blob batch with its outer future and
    /// completion in selected run frames, returning their exact layouts.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub fn batch_bytes_into_rows_atomic_with_frames<R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> PreparedSqlBatchEffect<effect::memory::BufferLease<'static>, R> {
        let client = self.clone();
        let recipes = self.recipes.as_ref();
        let batch = reserve_sql_capture(BatchInput::new(Some(batch)), recipes);
        let refusal = batch.as_ref().err().copied();
        let cursor_layouts = batch_cursor_layouts(batch_cursor::<R, BatchBytesDestination>);
        let factory = move |env: Arc<R>, context: NativeContext| {
            let client = client.clone();
            let batch = batch
                .as_ref()
                .map_err(|error| *error)
                .and_then(SharedFrameValue::try_clone);
            let rows = rows.clone();
            let buffers = buffers.clone();
            let column = column.try_clone();
            async move {
                let column = match column {
                    Ok(column) => column,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let cancellation = match context.cancellation() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                let batch = match batch {
                    Ok(batch) => batch,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let batch = batch.value();
                let needs_row = match batch_needs_row(batch) {
                    Ok(needs_row) => needs_row,
                    Err(error) => return error.into_exit(),
                };
                let connection =
                    match acquire_transaction_connection(&client.kernel, cancellation).await {
                        Ok(connection) => connection,
                        Err(exit) => return exit,
                    };
                let input = (|| {
                    let first = reserve_batch_first_row(batch, &client.kernel, Some(needs_row))?;
                    let frames =
                        reserve_batch_cursor(&context, batch_cursor::<R, BatchBytesDestination>)
                            .map_err(SqlError::Memory)?;
                    let destination = BatchBytesDestination::reserve(&rows, &buffers, column, kind)
                        .map_err(SqlError::Memory)?;
                    let reservation = client
                        .kernel
                        .reserve_optional_callback_session()
                        .map_err(SqlError::Memory)?;
                    let cleanup = client
                        .kernel
                        .reserve_optional_cleanup()
                        .map_err(SqlError::Memory)?;
                    let (batch, destination) = take_bytes_batch(batch, destination)?;
                    Ok((frames, batch, destination, reservation, first, cleanup))
                })();
                let (frames, batch, destination, reservation, first, cleanup) = match input {
                    Ok(input) => input,
                    Err(error) => return Exit::Fail(error),
                };
                run_framed_batch_transaction(
                    client.kernel,
                    connection,
                    frames,
                    (batch, destination, reservation, first, cleanup),
                    env,
                    context,
                    batch_cursor::<R, _>,
                )
                .await
            }
        };
        let (program, outer_layouts) = contextual_sql_in(recipes, factory, refusal);
        (
            program,
            PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts),
        )
    }

    /// Assemble the atomic batch and its byte destination without consuming the input before admission.
    fn batch_bytes_into_rows_atomic_selected<R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> Effect<
        PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
        SqlError,
        R,
    > {
        batch_bytes_atomic_selected_in(
            self.kernel.clone(),
            self.recipes.as_ref(),
            batch,
            column,
            kind,
            rows,
            buffers,
        )
    }
    /// Execute a fresh statement factory per run, or transfer one owned statement/Result once.
    /// The service retains recipe storage; run this program with caller `RunFrames`.
    pub fn execute<M, R>(&self, statement: impl StatementSource<M>) -> Effect<u64, SqlError, R>
    where
        R: Send + Sync + 'static,
    {
        let recipes = self.recipes.as_ref();
        let storage = match effect! {construction;pool:recipes,on_capacity:SqlError::Memory,} {
            Ok(storage) => storage,
            Err(error) => {
                return effect_fail! {pool:recipes,error:error,on_capacity:SqlError::Memory,};
            }
        };
        let factory = match storage.capture(statement.into_factory()) {
            Ok(factory) => factory,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        let kernel = self.kernel.clone();
        effect_future! {
            exit_with_context; storage:&storage, body: move |_, context| {
                let kernel = kernel.clone();
                let factory = factory.try_clone();
                async move {
                    let cancellation = match context.cancellation() {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let factory = match factory {
                        Ok(factory) => factory,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    run_client_execute(&kernel, factory.value(), cancellation).await
                }
            },
        }
    }
    /// Stage every native result before decoding into explicitly funded output.
    /// Both row quotas and all adapter diagnostics are admitted before provider work.
    pub fn query<M, A, R>(
        &self,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        memory: &crate::PreparedSqlQueryMemory<A>,
    ) -> Effect<crate::PreparedSqlQueryRows<A>, SqlError, R>
    where
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let recipes = self.recipes.as_ref();
        let storage = match effect! {construction;pool:recipes,on_capacity:SqlError::Memory,} {
            Ok(storage) => storage,
            Err(error) => {
                return effect_fail! {pool:recipes,error:error,on_capacity:SqlError::Memory,};
            }
        };
        let factory = match storage.capture(statement.into_factory()) {
            Ok(factory) => factory,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        let memory = match memory.try_clone() {
            Ok(memory) => memory,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        let kernel = self.kernel.clone();
        effect_future! { exit_with_context; storage:&storage, body:move |environment,context| {
            let kernel = kernel.clone();
            let factory = factory.try_clone();
            let decoder = decoder.try_clone();
            let admission = memory.admit();
            async move {
                let cancellation = match context.cancellation() { Ok(cancellation) => cancellation, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                if cancellation.is_requested() { return Exit::Interrupted; }
                let (factory,decoder,admission) = match (factory,decoder,admission) {
                    (Ok(factory),Ok(decoder),Ok(admission)) => (factory,decoder,admission),
                    (Err(error),_,_) | (_,Err(error),_) | (_,_,Err(error)) => return Exit::Fail(SqlError::Memory(error)),
                };
                crate::query::run(crate::query::QueryLease::Acquire(&kernel),factory.value(),&decoder,environment,context,admission).await
            }
        }, }
    }
    /// Decode only the first optional row; a present invalid row is never translated to `None`.
    /// Recipes use the service pool; execution requires caller-provided `RunFrames`.
    pub fn first<M, A, R>(
        &self,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
    ) -> Effect<Option<A>, SqlError, R>
    where
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let recipes = self.recipes.as_ref();
        let storage = match effect! {construction;pool:recipes,on_capacity:SqlError::Memory,} {
            Ok(storage) => storage,
            Err(error) => {
                return effect_fail! {pool:recipes,error:error,on_capacity:SqlError::Memory,};
            }
        };
        let factory = match storage.capture(statement.into_factory()) {
            Ok(factory) => factory,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        let kernel = self.kernel.clone();
        effect_future! {
            exit_with_context; storage:&storage, body: move |env, context| {
                let kernel = kernel.clone();
                let factory = factory.try_clone();
                let decoder = decoder.try_clone();
                async move {
                    {
                        let cancellation = match context.cancellation() {
                            Ok(cancellation) => cancellation,
                            Err(error) => return Exit::Fail(SqlError::Memory(error)),
                        };
                        if cancellation.is_requested() {
                            return Exit::Interrupted;
                        }
                    }
                    let (factory, decoder) = match (factory, decoder) {
                        (Ok(factory), Ok(decoder)) => (factory, decoder),
                        (Err(error), _) | (_, Err(error)) => {
                            return Exit::Fail(SqlError::Memory(error));
                        }
                    };
                    run_client_first(&kernel, factory.value(), &decoder, env, context).await
                }
            },
        }
    }
    /// Read the first row of an explicitly selected read-only statement through
    /// a prepared cursor and synchronous borrowed projection. The cursor is
    /// retired at the first row. Use `first` for the native fetch-optional contract.
    pub fn first_prepared_read<M, A, R>(
        &self,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
    ) -> Effect<Option<A>, SqlError, R>
    where
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let kernel = self.kernel.clone();
        let statement = Arc::new(statement.into_factory());
        effect_future! {
            exit_with_context; body: move |env: Arc<R>, context| {
                let kernel = kernel.clone();
                let statement = statement.clone();
                let decoder = decoder.try_clone();
                async move {
                let cancellation = match context.cancellation() { Ok(cancellation) => cancellation, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let decoder = match decoder { Ok(decoder) => decoder, Err(error) => return Exit::Fail(SqlError::Memory(error)), };
                    if !decoder.has_borrowed_decoder_with_env() {
                        return Exit::Fail(SqlError::Decode(crate::RowError::MissingBorrowedDecoder));
                    }
                    let first = match kernel.reserve_optional_rows() {
                        Ok(Some(reservation)) => Some(reservation),
                        Ok(None) => return Exit::Fail(SqlError::Memory(MemoryError::UnsupportedRunContract)),
                        Err(error) => return error.into_exit(),
                    };
                    let cleanup = match kernel.reserve_optional_cleanup() {
                        Ok(Some(cleanup)) => Some(cleanup),
                        Ok(None) => return Exit::Fail(SqlError::Memory(MemoryError::UnsupportedRunContract)),
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let reservation = match kernel.reserve_optional_session() {
                        Ok(Some(reservation)) => reservation,
                        Ok(None) => return Exit::Fail(SqlError::Memory(MemoryError::UnsupportedRunContract)),
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let session = match reservation.open().await {
                        Ok(session) => session,
                        Err(error) => return error.into_exit(),
                    };
                    let work = AssertUnwindSafe(async {

                        if cancellation.is_requested() {
                            return Exit::Interrupted;
                        }
                        let outcome = async {
                            let statement = match statement() {
                                Ok(statement) => statement,
                                Err(error) => return error.into_exit(),
                            };
                            let mut cursor = match session.incremental_cursor_reserved(statement, first).await {
                                Ok(cursor) => cursor,
                                Err(error) => return error.into_exit(),
                            };
                            match cursor.next_row().await {
                                Ok(None) => Exit::Success(None),
                                Ok(Some(row)) => match decoder.decode_ref_with_env(&row, &env) {
                                    Ok(value) => Exit::Success(Some(value)),
                                    Err(error) => Exit::Fail(SqlError::Decode(error)),
                                },
                                Err(error) => error.into_exit(),
                            }
                        }.await;
                        if matches!(&outcome, Exit::Success(_)) && cancellation.is_requested() {
                            Exit::Interrupted
                        } else {
                            outcome
                        }
                    })
                    .catch_unwind()
                    .await
                    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                    finish_transaction_cleanup(work, None, cleanup, &session, None).await
                }
            },
        }
    }

    /// Read a required scalar from ordinal zero through `SQLx` native Type/Decode.
    pub fn scalar<M, T, R>(&self, statement: impl StatementSource<M>) -> Effect<T, SqlError, R>
    where
        T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
        R: Send + Sync + 'static,
    {
        let recipes = self.recipes.as_ref();
        let storage = match effect! {construction;pool:recipes,on_capacity:SqlError::Memory,} {
            Ok(storage) => storage,
            Err(error) => {
                return effect_fail! {pool:recipes,error:error,on_capacity:SqlError::Memory,};
            }
        };
        let factory = match storage.capture(statement.into_factory()) {
            Ok(factory) => factory,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        let kernel = self.kernel.clone();
        effect_future! {
            exit_with_context; storage:&storage, body: move |_, context| {
                let kernel = kernel.clone();
                let factory = factory.try_clone();
                async move {
                    let cancellation = match context.cancellation() {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let factory = match factory {
                        Ok(factory) => factory,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    run_client_scalar(&kernel, factory.value(), cancellation).await
                }
            },
        }
    }
    /// Execute an ordered batch of bound statements on one lease; it is not implicitly transactional.
    /// Each statement retains its own row/result sequence, including provider-supported multi-results.
    pub fn batch<R>(
        &self,
        statements: impl Fn() -> Result<Vec<SqlStatement>, SqlError> + Send + Sync + 'static,
    ) -> Effect<Vec<BatchResult>, SqlError, R>
    where
        R: Send + Sync + 'static,
    {
        let kernel = self.kernel.clone();
        let statements = Arc::new(statements);
        effect_future! {
            exit_with_context; body: move |_, context| {
                let kernel = kernel.clone();
                let statements = statements.clone();
                async move {
                    let cancellation = match context.cancellation() {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let session = match kernel.session().await {
                        Ok(session) => session,
                        Err(error) => return error.into_exit(),
                    };
                    let outcome = AssertUnwindSafe(run_session_batch(
                        &session,
                        statements.as_ref(),
                        cancellation,
                    ))
                    .catch_unwind()
                    .await
                    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                    let outcome = append_session_close(outcome, &session).await;
                    drop(session);
                    outcome
                }
            },
        }
    }
    /// Incrementally fold rows under a live private cursor; accumulator and row payloads move.
    pub fn fold_rows<M, A, S, R>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        execution: &effect::PreparedScopedExecution<SqlError>,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        initial: impl Fn() -> S + Send + Sync + 'static,
        step: impl Fn(S, A) -> Result<S, SqlError> + Send + Sync + 'static,
    ) -> Effect<S, SqlError, R>
    where
        A: Send + 'static,
        S: Send + 'static,
        R: Send + Sync + 'static,
    {
        sql! {
            fold_effect;
            storage: storage, execution: execution,
            client: self,
            statement: statement,
            decoder: decoder,
            initial: initial,
            step: move |state, value| effect_from_result! { once; result: step(state, value), },
        }
    }
    /// Fold decoded rows with Effects through the existing core Stream/Sink scope machinery.
    /// The cursor connection remains private; callbacks may open independent sessions through R.
    pub fn fold_rows_effect<M, A, S, R>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        execution: &effect::PreparedScopedExecution<SqlError>,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        initial: impl Fn() -> S + Send + Sync + 'static,
        step: impl Fn(S, A) -> Effect<S, SqlError, R> + Send + Sync + 'static,
    ) -> Effect<S, SqlError, R>
    where
        A: Send + 'static,
        S: Send + 'static,
        R: Send + Sync + 'static,
    {
        let kernel = self.kernel.clone();
        let (selected, statement) = match storage.try_clone().and_then(|selected| {
            storage
                .capture(statement.into_factory())
                .map(|statement| (selected, statement))
        }) {
            Ok(owners) => owners,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let acquire = effect_future! {
            exit_with_context; storage: storage, body: move |_, context| {
            let kernel = kernel.clone();
            let owners = selected.try_clone().and_then(|selected| {
                statement.try_clone().map(|statement| (selected, statement))
            });
            async move {
                let cancellation = match context.cancellation() { Ok(cancellation) => cancellation, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                let (selected, statement) = match owners {
                    Ok(owners) => owners,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let cursor = match selected.capture(tokio::sync::Mutex::new(None)) {
                    Ok(cursor) => cursor,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let session = match kernel.session().await {
                    Ok(session) => session,
                    Err(error) => return error.into_exit(),
                };
                if cancellation.is_requested() {
                    return append_session_close(Exit::Interrupted, &session).await;
                }
                let result = AssertUnwindSafe(async { session.cursor(statement.value()()?).await })
                    .catch_unwind()
                    .await;
                match result {
                    Ok(Ok(native)) => {
                        *cursor.value().lock().await = Some(native);
                        Exit::Success(CursorOwner { cursor, session, close_session: true })
                    }
                    Ok(Err(error)) => append_session_close(error.into_exit(), &session).await,
                    Err(panic) => {
                        append_session_close(Exit::Die(Defect::from_panic(panic)), &session).await
                    }
                }
            }
        }, };
        fold_from_cursor(storage, execution, acquire, decoder, initial, step)
    }

    /// Run a scoped transaction Effect on one exclusive native owner, preserving complete outcomes.
    /// Begin/commit/rollback and state publication are awaited without a cancellation race.
    pub fn transaction<A, R>(
        &self,
        body: impl Fn(SqlTransaction) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    ) -> Effect<A, SqlError, R>
    where
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let kernel = self.kernel.clone();
        let body = Arc::new(body);
        effect_future! {
            exit_with_context; body: move |env, context| {
            let kernel = kernel.clone();
            let body = body.clone();
            async move {
                let connection = match acquire_prepared_connection_in(&kernel, &context).await {
                    Ok(value) => value,
                    Err(exit) => return exit,
                };
                let reservation = if connection.is_some() {
                    match kernel.reserve_optional_callback_session() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) }
                } else { None };
                let cleanup = match kernel.reserve_optional_cleanup() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                run_transaction(kernel, reservation, connection, cleanup, env, context, move |transaction| body(transaction)).await
            }
        }, }
    }
    /// Transfer one transaction callback and its non-Clone captures into this execution.
    /// Reuse reports consumption before acquiring a connection; reusable transaction
    /// descriptions use `transaction` with a fresh body factory.
    pub fn transaction_once<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        body: impl FnOnce(SqlTransaction) -> Effect<A, SqlError, R> + Send + 'static,
    ) -> Effect<A, SqlError, R> {
        let client = self.clone();
        let body = Arc::new(Mutex::new(Some(body)));
        effect_future! {
            exit_with_context; body: move |env, context| {
            let client = client.clone();
            let body = body.clone();
            async move {
                let cancellation = match context.cancellation() { Ok(cancellation) => cancellation, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                if client.kernel.early_checkout_configured() {
                    let input = match crate::try_prepared_lock(&body) { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                    if input.is_none() { return Exit::Fail(SqlError::Consumed); }
                }
                let connection = match acquire_prepared_connection(&client.kernel, cancellation).await { Ok(value) => value, Err(exit) => return exit };
                let reservation = if connection.is_some() {
                    match client.kernel.reserve_optional_callback_session() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) }
                } else { None };
                let cleanup = match client.kernel.reserve_optional_cleanup() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                let body = if connection.is_some() {
                    match crate::try_prepared_lock(&body) { Ok(mut value) => value.take(), Err(error) => return Exit::Fail(SqlError::Memory(error)) }
                } else {
                    body.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take()
                };
                let Some(body) = body else {
                    return Exit::Fail(SqlError::Consumed);
                };
                run_transaction(client.kernel, reservation, connection, cleanup, env, context, body).await
            }
        }, }
    }
    /// Scope a transferred `SQLx`/native connection. Borrowed native transactions use `SqlKernel::with_borrowed`.
    /// Repeated runs require a fresh owner factory; transferred owners are finalized exactly once.
    pub fn with_owned_session<A, R>(
        &self,
        acquire: impl Fn() -> Result<sqlx::TursoConnection, SqlError> + Send + Sync + 'static,
        body: impl Fn(SqlSession) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    ) -> Effect<A, SqlError, R>
    where
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let acquire = Arc::new(acquire);
        let body = Arc::new(body);
        effect_future! {
            exit_with_context; body: move |env, context| {
            let acquire = acquire.clone();
            let body = body.clone();
            async move {
                let cancellation = match context.cancellation() { Ok(cancellation) => cancellation, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                let session = match acquire() {
                    Ok(connection) => NativeSession::adopt(connection),
                    Err(error) => return error.into_exit(),
                };
                let outcome = match catch_unwind(AssertUnwindSafe(|| {
                    body(SqlSession {
                        session: session.clone(),
                    })
                })) {
                    Ok(program) => effect::effect! { run_in_context; context: context, program: program, environment: env, }.await,
                    Err(panic) => Exit::Die(Defect::from_panic(panic)),
                };
                append_session_close(outcome, &session).await
            }
        }, }
    }
}

/// Buffered native batch items preserve native row/result order and do not claim atomicity.
pub struct BatchResult {
    /// Each native result set ends with its affected-count metadata.
    pub items: Vec<either::Either<sqlx::TursoQueryResult, sqlx::TursoRow>>,
}
/// Scoped cursor resource retained by core Stream until success, failure or interruption cleanup.
struct CursorOwner {
    /// Cursor ownership is shared only to access it through a resource binding.
    cursor: SharedFrameValue<tokio::sync::Mutex<Option<crate::NativeCursor>>>,
    /// Session closed after cursor disposal.
    session: NativeSession,
    /// An independent cursor lease closes here; transaction cursors retain their enclosing owner.
    close_session: bool,
}

impl CursorOwner {
    /// Take and close the cursor once, then append any required session-close failure.
    async fn close(self) -> Exit<(), SqlError> {
        let cursor_result = close_optional_cursor({
            let mut state = self.cursor.value().lock().await;
            state.take()
        })
        .await;
        let close = if self.close_session {
            self.session.close().await
        } else {
            Ok(())
        };
        append_cleanup(
            match cursor_result {
                Exit::Fail(error) => error.into_exit(),
                outcome @ (Exit::Success(())
                | Exit::Die(_)
                | Exit::Interrupted
                | Exit::FinalizationFailed(_)) => outcome,
            },
            close,
        )
    }
}

/// Scoped ordinary SQL session. Retained handles cannot reopen the released owner.
#[derive(Clone)]
#[must_use]
pub struct SqlSession {
    /// Private native state checked together with exclusive access.
    session: NativeSession,
}
/// Transaction-only handle; construction is private and parent frames are fenced during savepoints.
#[derive(Clone)]
#[must_use]
pub struct SqlTransaction {
    /// Same native owner as the enclosing scope.
    session: NativeSession,
}
impl SqlSession {
    /// Execute a fresh native statement through this scoped owner.
    pub fn execute<M, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        statement: impl StatementSource<M>,
    ) -> Effect<u64, SqlError, R> {
        session_execute(self.session.clone(), storage, statement)
    }
}
impl SqlTransaction {
    /// Internal construction for a migration assessment already owning a native transaction.
    pub(crate) const fn from_native(session: NativeSession) -> Self {
        Self { session }
    }
    /// Execute on this transaction frame, without reacquiring the pool.
    pub fn execute<M, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        statement: impl StatementSource<M>,
    ) -> Effect<u64, SqlError, R> {
        session_execute(self.session.clone(), storage, statement)
    }
    /// Move an execution-local statement once into this transaction; use execute(factory) for replay.
    pub fn execute_once<R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        statement: SqlStatement,
    ) -> Effect<u64, SqlError, R> {
        sql! { execute; client: self, storage: storage, statement: one_statement(statement), }
    }
    /// Query decoded rows on the current frame with the original environment for validations.
    pub fn query<M, A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        memory: &crate::PreparedSqlQueryMemory<A>,
        storage: &effect::EffectConstruction<R, SqlError>,
    ) -> Effect<crate::PreparedSqlQueryRows<A>, SqlError, R> {
        session_query(&self.session, statement, decoder, memory, storage)
    }
    /// Execute on a nested savepoint with an independently admitted output.
    pub fn query_into_rows_atomic<M, A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<A>>,
    ) -> Effect<PreparedSqlRows<A>, SqlError, R> {
        self.query_into_rows_atomic_selected(statement, decoder, rows)
    }

    /// Transfer an existing transaction handle into a one-use prepared savepoint query.
    /// Native provider and decoded pointee allocations remain separate.
    pub fn query_into_rows_atomic_prepared<M, A: Send + 'static, R: Send + Sync + 'static>(
        self,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<A>>,
    ) -> impl Description<Value = PreparedSqlRows<A>, Error = SqlError, Env = R> {
        let session = self.session;
        let statement = statement.into_factory();
        effect::effect_prepare! { description; program: effect::effect_future! {
            exit_with_context;
            body: move |environment: Environment<R>, context: FutureContext<SqlError>| async move {
                if context.is_requested() { return Exit::Interrupted; }
                if !decoder.has_borrowed_decoder_with_env() {
                    return Exit::Fail(SqlError::Decode(crate::RowError::MissingBorrowedDecoder));
                }
                run_prepared_savepoint_query(session, statement, move || {
                    let rows = rows.reserve()?;
                    Ok(PreparedRowsDestination { rows, decoder, environment })
                }, context).await
            }
        } }
    }

    /// Construct the nested query with outer and cursor futures in selected
    /// run frames, returning their exact layouts.
    pub fn query_into_rows_atomic_with_frames<M, A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<A>>,
    ) -> (
        Effect<PreparedSqlRows<A>, SqlError, R>,
        PreparedSqlFrameDemand,
    ) {
        let transaction = self.clone();
        let statement = Arc::new(statement.into_factory());
        let cursor_layouts = query_cursor_layouts(query_cursor::<R, RowsDestination<A, R>>);
        let factory = move |env: Arc<R>, context: NativeContext| {
            let selected_session = match context.cancellation() {
                Ok(cancellation) => {
                    if transaction.session.is_prepared() {
                        (!cancellation.is_requested() && decoder.has_borrowed_decoder_with_env())
                            .then(|| transaction.session.try_clone_prepared())
                    } else {
                        Some(Ok(transaction.session.clone()))
                    }
                }
                Err(error) => Some(Err(error)),
            };
            let statement = statement.clone();
            let decoder = decoder.try_clone();
            let rows = rows.clone();
            async move {
                match AssertUnwindSafe(async move {
                    let cancellation = match context.cancellation() {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let decoder = match decoder {
                        Ok(decoder) => decoder,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if !decoder.has_borrowed_decoder_with_env() {
                        return Exit::Fail(SqlError::Decode(
                            crate::RowError::MissingBorrowedDecoder,
                        ));
                    }
                    let session = match selected_session {
                        Some(Ok(session)) => session,
                        Some(Err(error)) => return Exit::Fail(SqlError::Memory(error)),
                        None => return Exit::Interrupted,
                    };
                    let first = match session.reserve_optional_rows() {
                        Ok(value) => value,
                        Err(error) => return error.into_exit(),
                    };
                    let cursor_frames = match reserve_query_cursor(
                        &context,
                        query_cursor::<R, RowsDestination<A, R>>,
                    ) {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let builder = match rows.reserve() {
                        Ok(builder) => builder,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let cleanup = match session.reserve_optional_cleanup() {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let reservation = match session.reserve_savepoint() {
                        Ok(value) => value,
                        Err(error) => return error.into_exit(),
                    };
                    let statement = match statement() {
                        Ok(statement) => statement,
                        Err(error) => return error.into_exit(),
                    };
                    run_savepoint_async(
                        session,
                        reservation,
                        cleanup,
                        env,
                        context,
                        move |tx, env, _| async move {
                            let input =
                                rows_cursor_input(tx.session, statement, builder, decoder, first);
                            cursor_frames.run(input, env, query_cursor::<R, _>).await
                        },
                    )
                    .await
                })
                .catch_unwind()
                .await
                {
                    Ok(outcome) => outcome,
                    Err(panic) => Exit::Die(Defect::from_panic(panic)),
                }
            }
        };
        let (program, outer_layouts) = contextual_sql(factory, true);
        (
            program,
            PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts),
        )
    }

    /// Assemble a typed query inside the existing transaction with its prepared cursor admission.
    fn query_into_rows_atomic_selected<M, A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<A>>,
    ) -> Effect<PreparedSqlRows<A>, SqlError, R> {
        let transaction = self.clone();
        let statement = Arc::new(statement.into_factory());
        let factory = move |env: Arc<R>, context: NativeContext| {
            let selected_session = match context.cancellation() {
                Ok(cancellation) => {
                    if transaction.session.is_prepared() {
                        (!cancellation.is_requested() && decoder.has_borrowed_decoder_with_env())
                            .then(|| transaction.session.try_clone_prepared())
                    } else {
                        Some(Ok(transaction.session.clone()))
                    }
                }
                Err(error) => Some(Err(error)),
            };
            let statement = statement.clone();
            let decoder = decoder.try_clone();
            let rows = rows.clone();
            async move {
                match AssertUnwindSafe(async move {
                    let cancellation = match context.cancellation() {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let decoder = match decoder {
                        Ok(decoder) => decoder,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if !decoder.has_borrowed_decoder_with_env() {
                        return Exit::Fail(SqlError::Decode(
                            crate::RowError::MissingBorrowedDecoder,
                        ));
                    }
                    let session = match selected_session {
                        Some(Ok(session)) => session,
                        Some(Err(error)) => return Exit::Fail(SqlError::Memory(error)),
                        None => return Exit::Interrupted,
                    };
                    let builder = match rows.reserve() {
                        Ok(builder) => builder,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let first = match session.reserve_optional_rows() {
                        Ok(value) => value,
                        Err(error) => return error.into_exit(),
                    };
                    let cleanup = match session.reserve_optional_cleanup() {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let reservation = match session.reserve_savepoint() {
                        Ok(value) => value,
                        Err(error) => return error.into_exit(),
                    };
                    let statement = match statement() {
                        Ok(statement) => statement,
                        Err(error) => return error.into_exit(),
                    };
                    run_savepoint_async(
                        session,
                        reservation,
                        cleanup,
                        env,
                        context,
                        move |tx, env, context| {
                            let input =
                                rows_cursor_input(tx.session, statement, builder, decoder, first);
                            query_cursor(input, env, context)
                        },
                    )
                    .await
                })
                .catch_unwind()
                .await
                {
                    Ok(outcome) => outcome,
                    Err(panic) => Exit::Die(Defect::from_panic(panic)),
                }
            }
        };
        contextual_sql(factory, false).0
    }
    /// Execute on a savepoint with all text/blob destinations preadmitted.
    pub fn query_bytes_into_rows_atomic<M, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> Effect<PreparedSqlRows<effect::memory::BufferLease<'static>>, SqlError, R> {
        self.query_bytes_into_rows_atomic_selected(statement, column, kind, rows, buffers)
    }

    /// Transfer an existing transaction handle into a one-use prepared savepoint
    /// query with preadmitted text/blob destinations.
    pub fn query_bytes_into_rows_atomic_prepared<M, R: Send + Sync + 'static>(
        self,
        statement: impl StatementSource<M>,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> impl Description<
        Value = PreparedSqlRows<effect::memory::BufferLease<'static>>,
        Error = SqlError,
        Env = R,
    > {
        let session = self.session;
        let statement = statement.into_factory();
        effect::effect_prepare! { description; program: effect::effect_future! {
            exit_with_context;
            body: move |_environment: Environment<R>, context: FutureContext<SqlError>| async move {
                if context.is_requested() { return Exit::Interrupted; }
                run_prepared_savepoint_query(session, statement, move || {
                    let destinations = PreparedBytesDestinations::reserve(&rows, &buffers)?;
                    Ok(BytesDestination { destinations, column, kind })
                }, context).await
            }
        } }
    }

    /// Construct the nested text/blob query with outer and cursor futures in
    /// selected run frames, returning their exact layouts.
    pub fn query_bytes_into_rows_atomic_with_frames<M, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> (
        Effect<PreparedSqlRows<effect::memory::BufferLease<'static>>, SqlError, R>,
        PreparedSqlFrameDemand,
    ) {
        let transaction = self.clone();
        let statement = Arc::new(statement.into_factory());
        let cursor_layouts = query_cursor_layouts(query_cursor::<R, BytesDestination>);
        let factory = move |env: Arc<R>, context: NativeContext| {
            let selected_session = match context.cancellation() {
                Ok(cancellation) => {
                    if transaction.session.is_prepared() {
                        (!cancellation.is_requested())
                            .then(|| transaction.session.try_clone_prepared())
                    } else {
                        Some(Ok(transaction.session.clone()))
                    }
                }
                Err(error) => Some(Err(error)),
            };
            let statement = statement.clone();
            let column = column.try_clone();
            let rows = rows.clone();
            let buffers = buffers.clone();
            async move {
                let column = match column {
                    Ok(column) => column,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                match AssertUnwindSafe(async move {
                    let cancellation = match context.cancellation() {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let session = match selected_session {
                        Some(Ok(session)) => session,
                        Some(Err(error)) => return Exit::Fail(SqlError::Memory(error)),
                        None => return Exit::Interrupted,
                    };
                    let first = match session.reserve_optional_rows() {
                        Ok(value) => value,
                        Err(error) => return error.into_exit(),
                    };
                    let cursor_frames =
                        match reserve_query_cursor(&context, query_cursor::<R, BytesDestination>) {
                            Ok(value) => value,
                            Err(error) => return Exit::Fail(SqlError::Memory(error)),
                        };
                    let destinations = match PreparedBytesDestinations::reserve(&rows, &buffers) {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let cleanup = match session.reserve_optional_cleanup() {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let reservation = match session.reserve_savepoint() {
                        Ok(value) => value,
                        Err(error) => return error.into_exit(),
                    };
                    let statement = match statement() {
                        Ok(statement) => statement,
                        Err(error) => return error.into_exit(),
                    };
                    run_savepoint_async(
                        session,
                        reservation,
                        cleanup,
                        env,
                        context,
                        move |tx, env, _| async move {
                            let input = QueryCursorInput {
                                session: tx.session,
                                statement,
                                destinations: BytesDestination {
                                    destinations,
                                    column,
                                    kind,
                                },
                                first,
                            };
                            cursor_frames.run(input, env, query_cursor::<R, _>).await
                        },
                    )
                    .await
                })
                .catch_unwind()
                .await
                {
                    Ok(outcome) => outcome,
                    Err(panic) => Exit::Die(Defect::from_panic(panic)),
                }
            }
        };
        let (program, outer_layouts) = contextual_sql(factory, true);
        (
            program,
            PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts),
        )
    }

    /// Assemble a byte query inside the existing transaction, sharing its session through settlement.
    fn query_bytes_into_rows_atomic_selected<M, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> Effect<PreparedSqlRows<effect::memory::BufferLease<'static>>, SqlError, R> {
        let transaction = self.clone();
        let statement = Arc::new(statement.into_factory());
        let factory = move |env: Arc<R>, context: NativeContext| {
            let selected_session = match context.cancellation() {
                Ok(cancellation) => {
                    if transaction.session.is_prepared() {
                        (!cancellation.is_requested())
                            .then(|| transaction.session.try_clone_prepared())
                    } else {
                        Some(Ok(transaction.session.clone()))
                    }
                }
                Err(error) => Some(Err(error)),
            };
            let statement = statement.clone();
            let column = column.try_clone();
            let rows = rows.clone();
            let buffers = buffers.clone();
            async move {
                let column = match column {
                    Ok(column) => column,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                match AssertUnwindSafe(async move {
                    let cancellation = match context.cancellation() {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let session = match selected_session {
                        Some(Ok(session)) => session,
                        Some(Err(error)) => return Exit::Fail(SqlError::Memory(error)),
                        None => return Exit::Interrupted,
                    };
                    let destinations = match PreparedBytesDestinations::reserve(&rows, &buffers) {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let first = match session.reserve_optional_rows() {
                        Ok(value) => value,
                        Err(error) => return error.into_exit(),
                    };
                    let cleanup = match session.reserve_optional_cleanup() {
                        Ok(value) => value,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let reservation = match session.reserve_savepoint() {
                        Ok(value) => value,
                        Err(error) => return error.into_exit(),
                    };
                    let statement = match statement() {
                        Ok(statement) => statement,
                        Err(error) => return error.into_exit(),
                    };
                    run_savepoint_async(
                        session,
                        reservation,
                        cleanup,
                        env,
                        context,
                        move |tx, env, context| {
                            let input = QueryCursorInput {
                                session: tx.session,
                                statement,
                                destinations: BytesDestination {
                                    destinations,
                                    column,
                                    kind,
                                },
                                first,
                            };
                            query_cursor(input, env, context)
                        },
                    )
                    .await
                })
                .catch_unwind()
                .await
                {
                    Ok(outcome) => outcome,
                    Err(panic) => Exit::Die(Defect::from_panic(panic)),
                }
            }
        };
        contextual_sql(factory, false).0
    }
    /// Run an owned batch on a nested savepoint; rows and result metadata both
    /// consume output item capacity.
    pub fn batch_into_rows_atomic<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
    ) -> Effect<PreparedSqlRows<PreparedSqlBatchItem<A>>, SqlError, R> {
        self.batch_into_rows_atomic_selected(batch, decoder, rows)
    }

    /// Transfer this transaction handle and a batch into a one-use prepared
    /// savepoint description. Use late graph input to transfer them after admission.
    #[must_use]
    pub fn batch_into_rows_atomic_prepared<A: Send + 'static, R: Send + Sync + 'static>(
        self,
        batch: PreparedSqlBatch,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
    ) -> impl Description<Value = PreparedSqlRows<PreparedSqlBatchItem<A>>, Error = SqlError, Env = R>
    {
        let session = self.session;
        effect::effect_prepare! { description; program: effect::effect_future! {
            exit_with_context;
            body: move |environment: Environment<R>, context: FutureContext<SqlError>| async move {
                if context.is_requested() { return Exit::Interrupted; }
                if !decoder.has_borrowed_decoder_with_env() {
                    return Exit::Fail(SqlError::Decode(crate::RowError::MissingBorrowedDecoder));
                }
                run_prepared_savepoint_batch(session, batch, move || {
                    let rows = rows.reserve()?;
                    Ok(PreparedBatchRowsDestination { rows, decoder, environment })
                }, context).await
            }
        } }
    }

    /// Construct the nested atomic batch with its outer future and completion
    /// in selected run frames, returning their exact layouts.
    pub fn batch_into_rows_atomic_with_frames<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
    ) -> PreparedSqlBatchEffect<A, R> {
        let transaction = self.clone();
        let batch = BatchInput::new(Some(batch));
        let cursor_layouts = batch_cursor_layouts(batch_cursor::<R, BatchRowsDestination<A, R>>);
        let factory = move |env: Arc<R>, context: NativeContext| {
            #[expect(
                clippy::result_large_err,
                reason = "retains owned SQL diagnostics without an extra heap allocation"
            )]
            let prepared = context
                .cancellation()
                .map_err(|error| Exit::Fail(SqlError::Memory(error)))
                .and_then(|cancellation| {
                    if cancellation.is_requested() {
                        Err(Exit::Interrupted)
                    } else if !decoder.has_borrowed_decoder_with_env() {
                        Err(Exit::Fail(SqlError::Decode(
                            crate::RowError::MissingBorrowedDecoder,
                        )))
                    } else {
                        (|| {
                            let needs_row = batch_needs_row(&batch).map_err(Exit::Fail)?;
                            let session = if transaction.session.is_prepared() {
                                Some(
                                    transaction
                                        .session
                                        .try_clone_prepared()
                                        .map_err(|error| Exit::Fail(SqlError::Memory(error)))?,
                                )
                            } else {
                                None
                            };
                            admit_savepoint_session(session, &transaction.session, |active| {
                                let first = if needs_row {
                                    active.reserve_optional_rows()?
                                } else {
                                    None
                                };
                                let frames = reserve_batch_cursor(
                                    &context,
                                    batch_cursor::<R, BatchRowsDestination<A, R>>,
                                )
                                .map_err(SqlError::Memory)?;
                                let builder = rows.reserve().map_err(SqlError::Memory)?;
                                let cleanup = active
                                    .reserve_optional_cleanup()
                                    .map_err(SqlError::Memory)?;
                                let reservation = active.reserve_savepoint()?;
                                let (batch, builder) = take_batch_input(&batch, builder)?;
                                Ok((frames, reservation, batch, builder, first, cleanup))
                            })
                            .into_failure()
                        })()
                    }
                });
            let ordinary_session =
                (!transaction.session.is_prepared()).then(|| transaction.session.clone());
            let decoder = decoder.try_clone();
            async move {
                let (session, (frames, reservation, batch, builder, first, cleanup)) =
                    match prepared {
                        Ok(value) => value,
                        Err(exit) => return exit,
                    };
                let decoder = match decoder {
                    Ok(decoder) => decoder,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let Some(session) = session.or(ordinary_session) else {
                    return Exit::Fail(SqlError::Memory(
                        effect::memory::MemoryError::InvalidLayout,
                    ));
                };
                let destination = BatchRowsDestination {
                    rows: builder,
                    decoder,
                };
                run_framed_batch_savepoint(
                    session,
                    frames,
                    (batch, destination, reservation, first, cleanup),
                    env,
                    context,
                    batch_cursor::<R, _>,
                )
                .await
            }
        };
        let (program, outer_layouts) = contextual_sql(factory, true);
        (
            program,
            PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts),
        )
    }

    /// Assemble the typed batch under a savepoint on the existing transaction.
    fn batch_into_rows_atomic_selected<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
    ) -> Effect<PreparedSqlRows<PreparedSqlBatchItem<A>>, SqlError, R> {
        let transaction = self.clone();
        let batch = BatchInput::new(Some(batch));
        let factory = move |env: Arc<R>, context: NativeContext| {
            #[expect(
                clippy::result_large_err,
                reason = "retains owned SQL diagnostics without an extra heap allocation"
            )]
            let prepared = context
                .cancellation()
                .map_err(|error| Exit::Fail(SqlError::Memory(error)))
                .and_then(|cancellation| {
                    if cancellation.is_requested() {
                        Err(Exit::Interrupted)
                    } else if !decoder.has_borrowed_decoder_with_env() {
                        Err(Exit::Fail(SqlError::Decode(
                            crate::RowError::MissingBorrowedDecoder,
                        )))
                    } else {
                        (|| {
                            let (session, needs_row) =
                                if transaction.session.is_prepared() {
                                    let needs_row = batch_needs_row(&batch).map_err(Exit::Fail)?;
                                    (
                                        Some(transaction.session.try_clone_prepared().map_err(
                                            |error| Exit::Fail(SqlError::Memory(error)),
                                        )?),
                                        Some(needs_row),
                                    )
                                } else {
                                    (None, None)
                                };
                            admit_savepoint_session(session, &transaction.session, |active| {
                                let reservation = active.reserve_savepoint()?;
                                let input = prepare_batch_input(&batch, &rows, active, needs_row)?;
                                Ok((reservation, input))
                            })
                            .into_failure()
                        })()
                    }
                });
            let ordinary_session =
                (!transaction.session.is_prepared()).then(|| transaction.session.clone());
            let decoder = decoder.try_clone();
            async move {
                let (session, (reservation, (batch, builder, first, cleanup))) = match prepared {
                    Ok(value) => value,
                    Err(exit) => return exit,
                };
                let decoder = match decoder {
                    Ok(decoder) => decoder,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let Some(session) = session.or(ordinary_session) else {
                    return Exit::Fail(SqlError::Memory(
                        effect::memory::MemoryError::InvalidLayout,
                    ));
                };
                run_savepoint_async(
                    session,
                    reservation,
                    cleanup,
                    env,
                    context,
                    move |tx, env, context| {
                        let input = BatchCursorInput {
                            session: tx.session,
                            batch,
                            destination: BatchRowsDestination {
                                rows: builder,
                                decoder,
                            },
                            first,
                        };
                        batch_cursor(input, env, context)
                    },
                )
                .await
            }
        };
        contextual_sql(factory, false).0
    }
    /// Execute a batch on a savepoint with preadmitted text/blob row buffers.
    pub fn batch_bytes_into_rows_atomic<R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> Effect<
        PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
        SqlError,
        R,
    > {
        self.batch_bytes_into_rows_atomic_selected(batch, column, kind, rows, buffers)
    }

    /// Transfer this transaction handle and a batch into a one-use prepared
    /// savepoint description with preadmitted text/blob destinations.
    #[must_use]
    pub fn batch_bytes_into_rows_atomic_prepared<R: Send + Sync + 'static>(
        self,
        batch: PreparedSqlBatch,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> impl Description<
        Value = PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
        Error = SqlError,
        Env = R,
    > {
        let session = self.session;
        effect::effect_prepare! { description; program: effect::effect_future! {
            exit_with_context;
            body: move |_environment: Environment<R>, context: FutureContext<SqlError>| async move {
                if context.is_requested() { return Exit::Interrupted; }
                run_prepared_savepoint_batch(session, batch, move || {
                    BatchBytesDestination::reserve(&rows, &buffers, column, kind)
                }, context).await
            }
        } }
    }

    /// Construct the nested text/blob batch with its outer future and
    /// completion in selected run frames, returning their exact layouts.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub fn batch_bytes_into_rows_atomic_with_frames<R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> PreparedSqlBatchEffect<effect::memory::BufferLease<'static>, R> {
        let transaction = self.clone();
        let batch = BatchInput::new(Some(batch));
        let cursor_layouts = batch_cursor_layouts(batch_cursor::<R, BatchBytesDestination>);
        let factory = move |env: Arc<R>, context: NativeContext| {
            let prepared = context
                .cancellation()
                .map_err(|error| Exit::Fail(SqlError::Memory(error)))
                .and_then(|cancellation| {
                    if cancellation.is_requested() {
                        Err(Exit::Interrupted)
                    } else {
                        (|| {
                            let needs_row = batch_needs_row(&batch).map_err(Exit::Fail)?;
                            let session = if transaction.session.is_prepared() {
                                Some(
                                    transaction
                                        .session
                                        .try_clone_prepared()
                                        .map_err(|error| Exit::Fail(SqlError::Memory(error)))?,
                                )
                            } else {
                                None
                            };
                            admit_savepoint_session(session, &transaction.session, |active| {
                                let first = if needs_row {
                                    active.reserve_optional_rows()?
                                } else {
                                    None
                                };
                                let frames = reserve_batch_cursor(
                                    &context,
                                    batch_cursor::<R, BatchBytesDestination>,
                                )
                                .map_err(SqlError::Memory)?;
                                let reservation = active.reserve_savepoint()?;
                                let destination = BatchBytesDestination::reserve(
                                    &rows,
                                    &buffers,
                                    column.try_clone().map_err(SqlError::Memory)?,
                                    kind,
                                )
                                .map_err(SqlError::Memory)?;
                                let cleanup = active
                                    .reserve_optional_cleanup()
                                    .map_err(SqlError::Memory)?;
                                let (batch, destination) = take_bytes_batch(&batch, destination)?;
                                Ok((frames, reservation, batch, destination, first, cleanup))
                            })
                            .into_failure()
                        })()
                    }
                });
            let ordinary_session =
                (!transaction.session.is_prepared()).then(|| transaction.session.clone());
            async move {
                let (session, (frames, reservation, batch, destination, first, cleanup)) =
                    match prepared {
                        Ok(value) => value,
                        Err(exit) => return exit,
                    };
                let Some(session) = session.or(ordinary_session) else {
                    return Exit::Fail(SqlError::Memory(
                        effect::memory::MemoryError::InvalidLayout,
                    ));
                };
                run_framed_batch_savepoint(
                    session,
                    frames,
                    (batch, destination, reservation, first, cleanup),
                    env,
                    context,
                    batch_cursor::<R, _>,
                )
                .await
            }
        };
        let (program, outer_layouts) = contextual_sql(factory, true);
        (
            program,
            PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts),
        )
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Assemble the byte batch under a savepoint with the existing transaction's visibility.
    fn batch_bytes_into_rows_atomic_selected<R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> Effect<
        PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
        SqlError,
        R,
    > {
        let transaction = self.clone();
        let batch = BatchInput::new(Some(batch));
        let factory = move |env: Arc<R>, context: NativeContext| {
            let prepared = context
                .cancellation()
                .map_err(|error| Exit::Fail(SqlError::Memory(error)))
                .and_then(|cancellation| {
                    if cancellation.is_requested() {
                        Err(Exit::Interrupted)
                    } else {
                        (|| {
                            let (session, needs_row) =
                                if transaction.session.is_prepared() {
                                    let needs_row = batch_needs_row(&batch).map_err(Exit::Fail)?;
                                    (
                                        Some(transaction.session.try_clone_prepared().map_err(
                                            |error| Exit::Fail(SqlError::Memory(error)),
                                        )?),
                                        Some(needs_row),
                                    )
                                } else {
                                    (None, None)
                                };
                            admit_savepoint_session(session, &transaction.session, |active| {
                                let reservation = active.reserve_savepoint()?;
                                let destination = BatchBytesDestination::reserve(
                                    &rows,
                                    &buffers,
                                    column.try_clone().map_err(SqlError::Memory)?,
                                    kind,
                                )
                                .map_err(SqlError::Memory)?;
                                let first =
                                    if needs_row.map_or_else(|| batch_needs_row(&batch), Ok)? {
                                        active.reserve_optional_rows()?
                                    } else {
                                        None
                                    };
                                let cleanup = active
                                    .reserve_optional_cleanup()
                                    .map_err(SqlError::Memory)?;
                                let (batch, destination) = take_bytes_batch(&batch, destination)?;
                                Ok((reservation, batch, destination, first, cleanup))
                            })
                            .into_failure()
                        })()
                    }
                });
            let ordinary_session =
                (!transaction.session.is_prepared()).then(|| transaction.session.clone());
            async move {
                let (session, (reservation, batch, destination, first, cleanup)) = match prepared {
                    Ok(value) => value,
                    Err(exit) => return exit,
                };
                let Some(session) = session.or(ordinary_session) else {
                    return Exit::Fail(SqlError::Memory(
                        effect::memory::MemoryError::InvalidLayout,
                    ));
                };
                run_savepoint_async(
                    session,
                    reservation,
                    cleanup,
                    env,
                    context,
                    move |tx, env, context| {
                        let input = BatchCursorInput {
                            session: tx.session,
                            batch,
                            destination,
                            first,
                        };
                        batch_cursor(input, env, context)
                    },
                )
                .await
            }
        };
        contextual_sql(factory, false).0
    }
    /// Run a nested savepoint and join rollback/release on any body failure.
    pub fn savepoint<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        body: impl Fn(Self) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    ) -> Effect<A, SqlError, R> {
        let session = self.session.clone();
        let body = Arc::new(body);
        effect_future! {
            exit_with_context; body: move |env, context| {
            let session = session.try_clone_prepared();
            let body = body.clone();
            async move {
                let cancellation = match context.cancellation() { Ok(cancellation) => cancellation, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                if cancellation.is_requested() { return Exit::Interrupted; }
                let session = match session {
                    Ok(session) => session,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let reservation = if session.is_prepared() {
                    match session.reserve_savepoint_wait().await { Ok(value) => value, Err(error) => return error.into_exit() }
                } else { None };
                if reservation.is_some() && cancellation.is_requested() { return Exit::Interrupted; }
                let cleanup = match session.reserve_optional_cleanup() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                run_savepoint(session, reservation, cleanup, env, context, move |tx| body(tx)).await
            }
        }, }
    }
    /// Transfer one savepoint callback and its captures without a hidden Clone requirement.
    /// Its one-use ownership delegates the same checked frame and settlement path.
    pub fn savepoint_once<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        body: impl FnOnce(Self) -> Effect<A, SqlError, R> + Send + 'static,
    ) -> Effect<A, SqlError, R> {
        let session = self.session.clone();
        let body = Arc::new(Mutex::new(Some(body)));
        effect_future! {
            exit_with_context; body: move |env, context| {
            let session = match context.cancellation() {
                Err(error) => Exit::Fail(SqlError::Memory(error)),
                Ok(cancellation) if session.is_prepared() => {
                    if cancellation.is_requested() {
                        Exit::Interrupted
                    } else {
                        match crate::try_prepared_lock(&body) {
                            Ok(input) if input.is_none() => Exit::Fail(SqlError::Consumed),
                            Ok(_) => match session.try_clone_prepared() {
                                Ok(session) => Exit::Success(session),
                                Err(error) => Exit::Fail(SqlError::Memory(error)),
                            },
                            Err(error) => Exit::Fail(SqlError::Memory(error)),
                        }
                    }
                }
                Ok(_) => Exit::Success(session.clone()),
            };
            let body = body.clone();
            async move {
                let cancellation = match context.cancellation() { Ok(cancellation) => cancellation, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                let session = match session.into_failure() { Ok(session) => session, Err(exit) => return exit };
                let reservation = if session.is_prepared() {
                    match session.reserve_savepoint_wait().await { Ok(value) => value, Err(error) => return error.into_exit() }
                } else { None };
                if reservation.is_some() && cancellation.is_requested() { return Exit::Interrupted; }
                let cleanup = match session.reserve_optional_cleanup() { Ok(value) => value, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                let body = if session.is_prepared() {
                    match crate::try_prepared_lock(&body) { Ok(mut value) => value.take(), Err(error) => return Exit::Fail(SqlError::Memory(error)) }
                } else {
                    body.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take()
                };
                let Some(body) = body else {
                    return Exit::Fail(SqlError::Consumed);
                };
                run_savepoint(session, reservation, cleanup, env, context, body).await
            }
        }, }
    }
    /// Borrow the native frame only within a checked async callback; no unrestricted handle escapes.
    pub fn native<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        body: impl for<'a> Fn(&'a mut sqlx::TursoConnection) -> crate::NativeFuture<'a, A>
        + Send
        + Sync
        + 'static,
    ) -> Effect<A, SqlError, R> {
        session_native(self.session.clone(), body)
    }
}

/// Environment-selected SQL operations used directly inside `sql_with!/effect`! bodies.
pub struct Sql;
impl Sql {
    /// Execute a factory or transferred statement/Result in the selected client's independent session.
    pub fn execute<M, R: HasSqlClient + Send + Sync + 'static>(
        statement: impl StatementSource<M>,
    ) -> Effect<u64, SqlError, R> {
        let statement = Arc::new(statement.into_factory());
        effect_future! {
            exit_with_context; body: move |environment: Arc<R>, context| {
                let statement = statement.clone();
                async move {
                    let cancellation = match context.cancellation() {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let kernel = match catch_unwind(AssertUnwindSafe(|| {
                        environment.sql_client().kernel.clone()
                    })) {
                        Ok(kernel) => kernel,
                        Err(panic) => return Exit::Die(Defect::from_panic(panic)),
                    };
                    run_client_execute(&kernel, statement.as_ref(), cancellation).await
                }
            },
        }
    }
    /// Decode a fresh or transferred statement using the selected client and original R.
    pub fn query<M, A: Send + 'static, R: HasSqlClient + Send + Sync + 'static>(
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        memory: &crate::PreparedSqlQueryMemory<A>,
        storage: &effect::EffectConstruction<R, SqlError>,
    ) -> Effect<crate::PreparedSqlQueryRows<A>, SqlError, R> {
        let factory = match storage.capture(statement.into_factory()) {
            Ok(factory) => factory,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let memory = match memory.try_clone() {
            Ok(memory) => memory,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        effect_future! { exit_with_context; storage:storage, body:move |environment:Arc<R>,context| {
            let factory = factory.try_clone();
            let decoder = decoder.try_clone();
            let admission = memory.admit();
            async move {
                let cancellation = match context.cancellation() { Ok(cancellation) => cancellation, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                if cancellation.is_requested() { return Exit::Interrupted; }
                let (factory,decoder,admission) = match (factory,decoder,admission) {
                    (Ok(factory),Ok(decoder),Ok(admission)) => (factory,decoder,admission),
                    (Err(error),_,_) | (_,Err(error),_) | (_,_,Err(error)) => return Exit::Fail(SqlError::Memory(error)),
                };
                let kernel = match catch_unwind(AssertUnwindSafe(|| {
                    environment.sql_client().kernel.clone()
                })) {
                    Ok(kernel) => kernel,
                    Err(panic) => return Exit::Die(Defect::from_panic(panic)),
                };
                crate::query::run(
                    crate::query::QueryLease::Acquire(&kernel),
                    factory.value(),
                    &decoder,
                    environment,
                    context,
                    admission,
                )
                .await
            }
        }, }
    }
    /// Decode one optional row from a factory or owned input; only true absence becomes `None`.
    pub fn first<M, A: Send + 'static, R: HasSqlClient + Send + Sync + 'static>(
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
    ) -> Effect<Option<A>, SqlError, R> {
        let statement = Arc::new(statement.into_factory());
        effect_future! {
            exit_with_context; body: move |environment: Arc<R>, context| {
                let statement = statement.clone();
                let decoder = decoder.try_clone();
                async move {
                    {
                        let cancellation = match context.cancellation() {
                            Ok(cancellation) => cancellation,
                            Err(error) => return Exit::Fail(SqlError::Memory(error)),
                        };
                        if cancellation.is_requested() {
                            return Exit::Interrupted;
                        }
                    }
                    let decoder = match decoder {
                        Ok(decoder) => decoder,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    let kernel = match catch_unwind(AssertUnwindSafe(|| {
                        environment.sql_client().kernel.clone()
                    })) {
                        Ok(kernel) => kernel,
                        Err(panic) => return Exit::Die(Defect::from_panic(panic)),
                    };
                    run_client_first(&kernel, statement.as_ref(), &decoder, environment, context)
                        .await
                }
            },
        }
    }
}
/// Project an extracted SQL Effect into R lazily, preserving every typed failure channel.
pub fn sql_with<
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    S: std::borrow::Borrow<SqlClient>,
>(
    select: impl Fn(&R) -> S + Send + Sync + 'static,
    program: Effect<A, E, SqlClient>,
) -> Effect<A, E, R> {
    effect_provide_some! { program: program, project: move |env| select(env).borrow().clone(), }
}

/// Join one native operation with session cleanup; panics become defects before the lease closes.
/// Append an ordered cleanup failure while retaining the original error/defect/interruption.
pub fn append_cleanup<A>(
    mut outcome: Exit<A, SqlError>,
    cleanup: Result<(), SqlError>,
) -> Exit<A, SqlError> {
    let Err(error) = cleanup else {
        return outcome;
    };
    match error.into_exit::<()>() {
        Exit::Fail(error) => append_cleanup_failure(outcome, CleanupFailure::ReleaseFailure(error)),
        Exit::Die(defect) => append_cleanup_failure(outcome, CleanupFailure::ReleaseDefect(defect)),
        Exit::Interrupted => append_cleanup_failure(outcome, CleanupFailure::ReleaseInterrupted),
        Exit::Success(()) => outcome,
        Exit::FinalizationFailed(details) => {
            match details.primary {
                PrimaryOutcome::Succeeded => {}
                PrimaryOutcome::Failed(error) => {
                    outcome =
                        append_cleanup_failure(outcome, CleanupFailure::ReleaseFailure(error));
                }
                PrimaryOutcome::Defected(defect) => {
                    outcome =
                        append_cleanup_failure(outcome, CleanupFailure::ReleaseDefect(defect));
                }
                PrimaryOutcome::WasInterrupted => {
                    outcome = append_cleanup_failure(outcome, CleanupFailure::ReleaseInterrupted);
                }
            }
            outcome = append_cleanup_failure(outcome, details.first);
            for failure in details.rest {
                outcome = append_cleanup_failure(outcome, failure);
            }
            outcome
        }
    }
}
/// Append one cleanup fault without replacing the primary failure or an earlier cleanup fault.
fn append_cleanup_failure<A>(
    outcome: Exit<A, SqlError>,
    failure: CleanupFailure<SqlError>,
) -> Exit<A, SqlError> {
    match outcome {
        Exit::FinalizationFailed(mut details) => {
            details.rest.push(failure);
            Exit::FinalizationFailed(details)
        }
        Exit::Success(_) => Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Succeeded,
            first: failure,
            rest: effect::CleanupFailures::default(),
        }),
        Exit::Fail(error) => Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Failed(error),
            first: failure,
            rest: effect::CleanupFailures::default(),
        }),
        Exit::Die(defect) => Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Defected(defect),
            first: failure,
            rest: effect::CleanupFailures::default(),
        }),
        Exit::Interrupted => Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::WasInterrupted,
            first: failure,
            rest: effect::CleanupFailures::default(),
        }),
    }
}
/// Close the session and append rollback, settlement and disposal faults in that order.
async fn append_session_close<A>(
    mut outcome: Exit<A, SqlError>,
    session: &NativeSession,
) -> Exit<A, SqlError> {
    match session.close_failures().await {
        Err(error) => append_cleanup(outcome, Err(error)),
        Ok(failures) => {
            for error in [failures.rollback, failures.settle, failures.close]
                .into_iter()
                .flatten()
            {
                outcome = match error {
                    crate::kernel::CloseFault::Sql(error) => append_cleanup(outcome, Err(error)),
                    crate::kernel::CloseFault::Defect(defect) => {
                        append_cleanup_failure(outcome, CleanupFailure::ReleaseDefect(defect))
                    }
                };
            }
            outcome
        }
    }
}
/// Preserve the distinction between a native close error and a cleanup defect.
fn append_close_fault<A>(
    outcome: Exit<A, SqlError>,
    fault: crate::kernel::CloseFault,
) -> Exit<A, SqlError> {
    match fault {
        crate::kernel::CloseFault::Sql(error) => append_cleanup(outcome, Err(error)),
        crate::kernel::CloseFault::Defect(defect) => {
            append_cleanup_failure(outcome, CleanupFailure::ReleaseDefect(defect))
        }
    }
}
/// Build a replay-safe factory around one explicitly transferred execution payload.
#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
fn one_statement(
    statement: SqlStatement,
) -> impl Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static {
    let statement = InputMutex::new(Some(statement));
    move || {
        statement
            .try_lock()
            .and_then(|mut statement| statement.take())
            .ok_or(SqlError::Consumed)
    }
}
/// Adapt an Effect-producing body to the savepoint runner with a guarded invocation.
async fn run_savepoint<A: Send + 'static, R: Send + Sync + 'static>(
    session: NativeSession,
    reservation: Option<crate::kernel::SavepointReservation>,
    cleanup: Option<effect::CleanupFailures<SqlError>>,
    env: Arc<R>,
    context: NativeContext,
    body: impl FnOnce(SqlTransaction) -> Effect<A, SqlError, R>,
) -> Exit<A, SqlError> {
    run_savepoint_async(session, reservation, cleanup, env, context, move |tx, env, context| async move {
        match catch_unwind(AssertUnwindSafe(|| body(tx))) {
            Ok(program) => effect::effect! { run_in_context; context: context, program: program, environment: env, }.await,
            Err(panic) => Exit::Die(Defect::from_panic(panic)),
        }
    }).await
}

/// Check cancellation, admit the savepoint, run the body and settle the nested frame.
async fn run_savepoint_async<A, R, F>(
    session: NativeSession,
    reservation: Option<crate::kernel::SavepointReservation>,
    cleanup: Option<effect::CleanupFailures<SqlError>>,
    env: Arc<R>,
    context: NativeContext,
    body: impl FnOnce(SqlTransaction, Arc<R>, NativeContext) -> F,
) -> Exit<A, SqlError>
where
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: Future<Output = Exit<A, SqlError>>,
{
    let cancellation = match context.cancellation() {
        Ok(cancellation) => cancellation,
        Err(error) => return Exit::Fail(SqlError::Memory(error)),
    };
    if cancellation.is_requested() {
        return Exit::Interrupted;
    }
    let nested = match session.begin_savepoint_with_admission(reservation).await {
        Ok(nested) => nested,
        Err(error) => return error.into_exit(),
    };
    let outcome = match catch_unwind(AssertUnwindSafe(|| {
        let session = if session.is_prepared() {
            session.into_savepoint_body(&nested)
        } else {
            nested.clone()
        };
        body(SqlTransaction { session }, env, context)
    })) {
        Ok(future) => future.await,
        Err(panic) => Exit::Die(Defect::from_panic(panic)),
    };
    finish_savepoint(&nested, outcome, cleanup, &mut None).await
}

/// Operation body executed within a prepared transaction or savepoint before settlement.
trait PreparedTransactionBody: Send + 'static {
    /// Successful value produced before transaction or savepoint settlement.
    type Output: Send + 'static;
    /// Consume the admitted body within the selected session and retain its complete typed outcome.
    fn run(
        self,
        session: &NativeSession,
        cancellation: FutureContext<SqlError>,
        diagnostic: Option<effect::PreparedPanicReservation>,
    ) -> impl Future<Output = Exit<Self::Output, SqlError>> + Send + '_;
}

#[derive(Default)]
/// Separate preadmitted panic captures for savepoint begin/body, cursor, and transition phases.
struct SavepointPanics {
    /// Panic reservation covering savepoint begin and caller body invocation.
    begin_or_body: Option<effect::PreparedPanicReservation>,
    /// Separate panic reservation covering native cursor work.
    cursor: Option<effect::PreparedPanicReservation>,
    /// Panic reservation covering transaction/savepoint settlement.
    transition: Option<effect::PreparedPanicReservation>,
}

/// Claim the independent begin/body, cursor and transition diagnostic slots before running the savepoint.
fn reserve_savepoint_panics(
    session: &NativeSession,
) -> Result<SavepointPanics, effect::memory::MemoryError> {
    let Some(pool) = session.prepared_panic_diagnostics() else {
        return Ok(SavepointPanics::default());
    };
    let [begin_or_body, cursor, transition] = pool.try_reserve_group()?;
    Ok(SavepointPanics {
        begin_or_body,
        cursor,
        transition,
    })
}

/// Run a prepared body inside its admitted savepoint and retain any panic diagnostic for settlement.
async fn run_prepared_savepoint<B: PreparedTransactionBody>(
    session: NativeSession,
    reservation: Option<crate::kernel::SavepointReservation>,
    cleanup: Option<effect::CleanupFailures<SqlError>>,
    panics: SavepointPanics,
    cancellation: FutureContext<SqlError>,
    body: B,
) -> Exit<B::Output, SqlError> {
    if cancellation.is_requested() {
        return Exit::Interrupted;
    }
    let SavepointPanics {
        mut begin_or_body,
        cursor,
        mut transition,
    } = panics;
    let nested = match session
        .begin_savepoint_with_panic(reservation, &mut begin_or_body)
        .await
    {
        Ok(nested) => nested,
        Err(error) => return error.into_exit(),
    };
    let result = AssertUnwindSafe(async { body.run(&nested, cancellation, cursor).await })
        .catch_unwind()
        .await;
    let outcome = match result {
        Ok(outcome) => outcome,
        Err(panic) => Exit::Die(crate::kernel::capture_panic(&mut begin_or_body, panic)),
    };
    drop(begin_or_body);
    finish_savepoint(&nested, outcome, cleanup, &mut transition).await
}

/// Release a successful savepoint or roll back a failed body, appending cleanup faults to the original outcome.
async fn finish_savepoint<A>(
    nested: &NativeSession,
    outcome: Exit<A, SqlError>,
    cleanup: Option<effect::CleanupFailures<SqlError>>,
    diagnostic: &mut Option<effect::PreparedPanicReservation>,
) -> Exit<A, SqlError> {
    match outcome {
        Exit::Success(value) => match nested.commit_direct_with_panic(diagnostic).await {
            Ok(()) => Exit::Success(value),
            Err(error) => error.into_exit(),
        },
        failure @ (Exit::Fail(_)
        | Exit::Die(_)
        | Exit::Interrupted
        | Exit::FinalizationFailed(_)) => {
            let rollback = nested.rollback_direct_with_panic(diagnostic).await;
            if let Some(rest) = cleanup {
                let mut accumulator =
                    effect::PreparedCleanupAccumulator::from_reserved(failure, rest);
                if let Err(fault) = rollback {
                    accumulator.append_cleanup(fault.into_exit());
                }
                accumulator.finish()
            } else {
                match rollback {
                    Ok(()) => failure,
                    Err(fault) => append_close_fault(failure, fault),
                }
            }
        }
    }
}

/// One prepared transaction query with its statement, destination, and first cursor backing.
struct PreparedTransactionQuery<D> {
    /// Inert statement source transferred into native execution at most once.
    statement: SqlStatement,
    /// Preadmitted output ownership retained across incremental row copying.
    destinations: D,
    /// Optional first native cursor backing reserved before consuming one-use input.
    first: Option<ReservedNativeRows>,
}

impl<D: QueryDestination<()>> PreparedTransactionBody for PreparedTransactionQuery<D> {
    /// Prepared decoded query rows produced inside the savepoint.
    type Output = D::Output;
    /// Run the query under the borrowed prepared session using the admitted output backing.
    fn run(
        self,
        session: &NativeSession,
        cancellation: FutureContext<SqlError>,
        diagnostic: Option<effect::PreparedPanicReservation>,
    ) -> impl Future<Output = Exit<D::Output, SqlError>> + Send + '_ {
        let Self {
            statement,
            destinations,
            first,
        } = self;
        query_cursor_shared(
            QueryCursorInput {
                session,
                statement,
                destinations,
                first,
            },
            &(),
            cancellation,
            diagnostic,
        )
    }
}

/// Wrap prepared query execution and row decoding in the transaction's savepoint boundary.
async fn run_prepared_savepoint_query<D: QueryDestination<()>>(
    session: NativeSession,
    statement: impl FnOnce() -> Result<SqlStatement, SqlError> + Send,
    destinations: impl FnOnce() -> Result<D, effect::memory::MemoryError> + Send,
    context: FutureContext<SqlError>,
) -> Exit<D::Output, SqlError> {
    let first = match session.reserve_optional_rows() {
        Ok(reservation) => reservation,
        Err(error) => return error.into_exit(),
    };
    let panics = match reserve_savepoint_panics(&session) {
        Ok(panics) => panics,
        Err(error) => return Exit::Fail(SqlError::Memory(error)),
    };
    let destinations = match destinations() {
        Ok(destination) => destination,
        Err(error) => return Exit::Fail(SqlError::Memory(error)),
    };
    let cleanup = match session.reserve_optional_cleanup() {
        Ok(cleanup) => cleanup,
        Err(error) => return Exit::Fail(SqlError::Memory(error)),
    };
    let reservation = match session.reserve_savepoint() {
        Ok(reservation) => reservation,
        Err(error) => return error.into_exit(),
    };
    let statement = match statement() {
        Ok(statement) => statement,
        Err(error) => return error.into_exit(),
    };
    let body = PreparedTransactionQuery {
        statement,
        destinations,
        first,
    };
    run_prepared_savepoint(session, reservation, cleanup, panics, context, body).await
}

/// One prepared transaction batch with its destination and reserved first cursor backing.
struct PreparedTransactionBatch<D> {
    /// Ordered prepared statements retained until their cursor execution retires.
    batch: PreparedSqlBatch,
    /// Decoder and output storage retained by the active incremental cursor.
    destination: D,
    /// Optional first native cursor backing reserved before consuming one-use input.
    first: Option<ReservedNativeRows>,
}

impl<D: BatchDestination<()>> PreparedTransactionBody for PreparedTransactionBatch<D> {
    /// Prepared batch items produced inside the savepoint.
    type Output = D::Output;
    /// Run the prepared batch under the borrowed savepoint and retain its complete outcome.
    fn run(
        self,
        session: &NativeSession,
        cancellation: FutureContext<SqlError>,
        diagnostic: Option<effect::PreparedPanicReservation>,
    ) -> impl Future<Output = Exit<D::Output, SqlError>> + Send + '_ {
        let Self {
            batch,
            destination,
            first,
        } = self;
        batch_cursor_shared(
            BatchCursorInput {
                session,
                batch,
                destination,
                first,
            },
            &(),
            cancellation,
            diagnostic,
        )
    }
}

/// Wrap an admitted batch cursor and destination in prepared savepoint execution.
async fn run_prepared_savepoint_batch<D: BatchDestination<()>>(
    session: NativeSession,
    mut batch: PreparedSqlBatch,
    destination: impl FnOnce() -> Result<D, effect::memory::MemoryError> + Send,
    context: FutureContext<SqlError>,
) -> Exit<D::Output, SqlError> {
    let first = if batch.is_empty() {
        None
    } else {
        match session.reserve_optional_rows() {
            Ok(reservation) => reservation,
            Err(error) => return error.into_exit(),
        }
    };
    let panics = match reserve_savepoint_panics(&session) {
        Ok(panics) => panics,
        Err(error) => return Exit::Fail(SqlError::Memory(error)),
    };
    let destination = match destination() {
        Ok(destination) => destination,
        Err(error) => return Exit::Fail(SqlError::Memory(error)),
    };
    let cleanup = match session.reserve_optional_cleanup() {
        Ok(cleanup) => cleanup,
        Err(error) => return Exit::Fail(SqlError::Memory(error)),
    };
    if batch.len() > destination.capacity() {
        return Exit::Fail(SqlError::RowLimit {
            limit: destination.capacity(),
        });
    }
    let reservation = match session.reserve_savepoint() {
        Ok(reservation) => reservation,
        Err(error) => return error.into_exit(),
    };
    if let Err(error) = batch.materialize_all() {
        return error.into_exit();
    }
    let body = PreparedTransactionBatch {
        batch,
        destination,
        first,
    };
    run_prepared_savepoint(session, reservation, cleanup, panics, context, body).await
}

#[expect(
    clippy::result_large_err,
    reason = "retains the original SQL exit channels without heap allocation"
)]
/// Check out a connection early only for kernels configured to admit one before transaction execution.
async fn acquire_prepared_connection<A, C: SqlCancellationProbe>(
    kernel: &SqlKernel,
    cancellation: C,
) -> Result<Option<sqlx::pool::PoolConnection<Turso>>, Exit<A, SqlError>> {
    if !kernel.early_checkout_configured() {
        return Ok(None);
    }
    acquire_transaction_connection(kernel, cancellation)
        .await
        .map(Some)
}

#[expect(
    clippy::result_large_err,
    reason = "retains the original SQL exit channels without heap allocation"
)]
/// Check out an early prepared connection after validating the native context's cancellation handle.
async fn acquire_prepared_connection_in<A>(
    kernel: &SqlKernel,
    context: &NativeContext,
) -> Result<Option<sqlx::pool::PoolConnection<Turso>>, Exit<A, SqlError>> {
    let cancellation = context
        .cancellation()
        .map_err(|error| Exit::Fail(SqlError::Memory(error)))?;
    acquire_prepared_connection(kernel, cancellation).await
}

#[expect(
    clippy::result_large_err,
    reason = "retains the original SQL exit channels without heap allocation"
)]
/// Verify write authority and check cancellation on both sides of native connection checkout.
async fn acquire_transaction_connection<A, C: SqlCancellationProbe>(
    kernel: &SqlKernel,
    cancellation: C,
) -> Result<sqlx::pool::PoolConnection<Turso>, Exit<A, SqlError>> {
    if let Err(error) = kernel.require_authoritative() {
        return Err(error.into_exit());
    }
    if cancellation.is_requested() {
        return Err(Exit::Interrupted);
    }
    let connection = kernel
        .acquire_connection()
        .await
        .map_err(SqlError::into_exit)?;
    if cancellation.is_requested() {
        drop(connection);
        return Err(Exit::Interrupted);
    }
    Ok(connection)
}

/// Adapt an Effect-producing transaction body without losing defects raised during its construction.
async fn run_transaction<A: Send + 'static, R: Send + Sync + 'static>(
    kernel: SqlKernel,
    reservation: Option<crate::kernel::PreparedSqlCallbackSessionReservation>,
    connection: Option<sqlx::pool::PoolConnection<Turso>>,
    cleanup: Option<effect::CleanupFailures<SqlError>>,
    env: Arc<R>,
    context: NativeContext,
    body: impl FnOnce(SqlTransaction) -> Effect<A, SqlError, R>,
) -> Exit<A, SqlError> {
    run_transaction_async(kernel, reservation, connection, cleanup, env, context, move |tx, env, context| async move {
        match catch_unwind(AssertUnwindSafe(|| body(tx))) {
            Ok(program) => effect::effect! { run_in_context; context: context, program: program, environment: env, }.await,
            Err(panic) => Exit::Die(Defect::from_panic(panic)),
        }
    }).await
}

/// Open the admitted transaction lease, execute the body and settle and dispose its session.
async fn run_transaction_async<A, R, F>(
    kernel: SqlKernel,
    reservation: Option<crate::kernel::PreparedSqlCallbackSessionReservation>,
    connection: Option<sqlx::pool::PoolConnection<Turso>>,
    cleanup: Option<effect::CleanupFailures<SqlError>>,
    env: Arc<R>,
    context: NativeContext,
    body: impl FnOnce(SqlTransaction, Arc<R>, NativeContext) -> F,
) -> Exit<A, SqlError>
where
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: Future<Output = Exit<A, SqlError>>,
{
    let cancellation = match context.cancellation() {
        Ok(cancellation) => cancellation,
        Err(error) => return Exit::Fail(SqlError::Memory(error)),
    };
    if connection.is_none()
        && let Err(error) = kernel.require_authoritative()
    {
        return error.into_exit();
    }
    if cancellation.is_requested() {
        return Exit::Interrupted;
    }
    let (session, callback) = match (reservation, connection) {
        (Some(reservation), Some(connection)) => {
            let (session, callback) = reservation.open_acquired(connection).await;
            (session, Some(callback))
        }
        (None, connection) => match open_transaction_session(&kernel, None, connection).await {
            Ok(session) => (session, None),
            Err(error) => return error.into_exit(),
        },
        (Some(_), None) => {
            return Exit::Fail(SqlError::Memory(effect::memory::MemoryError::InvalidLayout));
        }
    };
    let tx = match session.begin_direct().await {
        Ok(tx) => tx,
        Err(error) => {
            return finish_transaction_cleanup(error.into_exit(), None, cleanup, &session, None)
                .await;
        }
    };
    let outcome = match catch_unwind(AssertUnwindSafe(|| {
        let session = callback.map_or_else(|| tx.clone(), |callback| tx.transaction_body(callback));
        body(SqlTransaction { session }, env, context)
    })) {
        Ok(future) => future.await,
        Err(panic) => Exit::Die(Defect::from_panic(panic)),
    };
    finish_transaction(&session, &tx, outcome, cleanup, None).await
}

#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Open a transaction session from an existing checkout or a reserved backing slot.
async fn open_transaction_session(
    kernel: &SqlKernel,
    reservation: Option<crate::PreparedSqlSessionReservation>,
    connection: Option<sqlx::pool::PoolConnection<Turso>>,
) -> Result<NativeSession, SqlError> {
    match (reservation, connection) {
        (Some(reservation), Some(connection)) => Ok(reservation.open_acquired(connection).await),
        (Some(reservation), None) => reservation.open().await,
        (None, None) => kernel.session().await,
        (None, Some(connection)) if !kernel.prepared_session_configured() => {
            Ok(kernel.session_from_acquired(connection))
        }
        (None, Some(_)) => Err(SqlError::Memory(effect::memory::MemoryError::InvalidLayout)),
    }
}

/// Drive a transaction with its preadmitted session, cancellation context and diagnostics.
async fn run_prepared_transaction<B: PreparedTransactionBody>(
    kernel: SqlKernel,
    reservation: Option<crate::PreparedSqlSessionReservation>,
    connection: sqlx::pool::PoolConnection<Turso>,
    cleanup: Option<effect::CleanupFailures<SqlError>>,
    mut panics: Option<crate::kernel::TransactionPanicReservations>,
    cancellation: FutureContext<SqlError>,
    body: B,
) -> Exit<B::Output, SqlError> {
    if cancellation.is_requested() {
        return Exit::Interrupted;
    }
    let session = match open_transaction_session(&kernel, reservation, Some(connection)).await {
        Ok(session) => session,
        Err(error) => return error.into_exit(),
    };
    let mut begin_or_body = panics.as_mut().and_then(|owners| owners.begin.take());
    let cursor = panics.as_mut().and_then(|owners| owners.cursor.take());
    let tx = match session.begin_direct_with_panic(&mut begin_or_body).await {
        Ok(tx) => tx,
        Err(error) => {
            return finish_transaction_cleanup(error.into_exit(), None, cleanup, &session, panics)
                .await;
        }
    };
    let result = AssertUnwindSafe(async { body.run(&tx, cancellation, cursor).await })
        .catch_unwind()
        .await;
    let outcome = match result {
        Ok(outcome) => outcome,
        Err(panic) => Exit::Die(crate::kernel::capture_panic(&mut begin_or_body, panic)),
    };
    drop(begin_or_body);
    finish_transaction(&session, &tx, outcome, cleanup, panics).await
}

/// Commit after body success or roll back after failure, then dispose the session.
async fn finish_transaction<A>(
    session: &NativeSession,
    tx: &NativeSession,
    outcome: Exit<A, SqlError>,
    cleanup: Option<effect::CleanupFailures<SqlError>>,
    mut panics: Option<crate::kernel::TransactionPanicReservations>,
) -> Exit<A, SqlError> {
    let (outcome, rollback) = match outcome {
        Exit::Success(value) => match tx
            .commit_direct_with_panic(&mut panics.as_mut().and_then(|p| p.transition.take()))
            .await
        {
            Ok(()) => (Exit::Success(value), None),
            Err(error) => (error.into_exit(), None),
        },
        failure @ (Exit::Fail(_)
        | Exit::Die(_)
        | Exit::Interrupted
        | Exit::FinalizationFailed(_)) => (
            failure,
            tx.rollback_direct_with_panic(&mut panics.as_mut().and_then(|p| p.transition.take()))
                .await
                .err(),
        ),
    };
    finish_transaction_cleanup(outcome, rollback, cleanup, session, panics).await
}

/// Append rollback and close faults to the complete body outcome using the admitted cleanup tail.
async fn finish_transaction_cleanup<A>(
    mut outcome: Exit<A, SqlError>,
    rollback: Option<crate::kernel::CloseFault>,
    cleanup: Option<effect::CleanupFailures<SqlError>>,
    session: &NativeSession,
    mut panics: Option<crate::kernel::TransactionPanicReservations>,
) -> Exit<A, SqlError> {
    if let Some(rest) = cleanup {
        let mut accumulator = effect::PreparedCleanupAccumulator::from_reserved(outcome, rest);
        if let Some(fault) = rollback {
            accumulator.append_cleanup(fault.into_exit());
        }
        match close_with_panics(session, &mut panics).await {
            Err(error) => accumulator.append_cleanup(error.into_exit()),
            Ok(failures) => {
                for fault in [failures.rollback, failures.settle, failures.close]
                    .into_iter()
                    .flatten()
                {
                    accumulator.append_cleanup(fault.into_exit());
                }
            }
        }
        accumulator.finish()
    } else {
        if let Some(fault) = rollback {
            outcome = append_close_fault(outcome, fault);
        }
        match close_with_panics(session, &mut panics).await {
            Err(error) => append_cleanup(outcome, Err(error)),
            Ok(failures) => [failures.rollback, failures.settle, failures.close]
                .into_iter()
                .flatten()
                .fold(outcome, append_close_fault),
        }
    }
}

#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Close the session, giving each close phase its dedicated diagnostic reservation when available.
async fn close_with_panics(
    session: &NativeSession,
    panics: &mut Option<crate::kernel::TransactionPanicReservations>,
) -> Result<crate::kernel::CloseFailures, SqlError> {
    if let Some(p) = panics.as_mut() {
        session
            .close_failures_with_panic(
                &mut p.close_rollback,
                &mut p.close_settle,
                &mut p.close_dispose,
            )
            .await
    } else {
        session.close_failures().await
    }
}

#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
/// Acquire batch execution inputs and destination backing before transferring the pending batch.
fn prepare_batch_input<A: Send + 'static>(
    batch: &BatchInput,
    rows: &PreparedSqlRowsPool<PreparedSqlBatchItem<A>>,
    session: &NativeSession,
    needs_row: Option<bool>,
) -> Result<BatchRowsAdmission<A>, SqlError> {
    let builder = rows.reserve().map_err(SqlError::Memory)?;
    let needs_row = needs_row.map_or_else(|| batch_needs_row(batch), Ok)?;
    let first = if needs_row {
        session.reserve_optional_rows()?
    } else {
        None
    };
    let cleanup = session
        .reserve_optional_cleanup()
        .map_err(SqlError::Memory)?;
    let (batch, builder) = take_batch_input(batch, builder)?;
    Ok((batch, builder, first, cleanup))
}

#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
/// Reserve the first row backing only when the batch needs a row destination.
fn reserve_batch_first_row(
    batch: &BatchInput,
    kernel: &SqlKernel,
    needs_row: Option<bool>,
) -> Result<Option<ReservedNativeRows>, SqlError> {
    if needs_row.map_or_else(|| batch_needs_row(batch), Ok)? {
        kernel.reserve_optional_rows()
    } else {
        Ok(None)
    }
}

#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
/// Prepare batch inputs using the session's selected backing and reservation policy.
fn prepare_batch_input_with_session<A: Send + 'static>(
    batch: &BatchInput,
    rows: &PreparedSqlRowsPool<PreparedSqlBatchItem<A>>,
    kernel: &SqlKernel,
    needs_row: Option<bool>,
) -> Result<BatchAdmission<A>, SqlError> {
    let builder = rows.reserve().map_err(SqlError::Memory)?;
    let reservation = kernel
        .reserve_optional_callback_session()
        .map_err(SqlError::Memory)?;
    let first = reserve_batch_first_row(batch, kernel, needs_row)?;
    let cleanup = kernel
        .reserve_optional_cleanup()
        .map_err(SqlError::Memory)?;
    let (batch, builder) = take_batch_input(batch, builder)?;
    Ok((batch, builder, reservation, first, cleanup))
}

/// Batch and output ownership admitted for an existing session, including cursor and cleanup backing.
type BatchRowsAdmission<A> = (
    PreparedSqlBatch,
    PreparedSqlRowsBuilder<PreparedSqlBatchItem<A>>,
    Option<ReservedNativeRows>,
    Option<effect::CleanupFailures<SqlError>>,
);

/// Batch output admission additionally retaining a reserved callback session for later acquisition.
type BatchAdmission<A> = (
    PreparedSqlBatch,
    PreparedSqlRowsBuilder<PreparedSqlBatchItem<A>>,
    Option<crate::kernel::PreparedSqlCallbackSessionReservation>,
    Option<ReservedNativeRows>,
    Option<effect::CleanupFailures<SqlError>>,
);

#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
/// Inspect the pending batch to determine whether its statements require row backing.
fn batch_needs_row(batch: &BatchInput) -> Result<bool, SqlError> {
    batch
        .try_with(|input| {
            input
                .as_ref()
                .map(|batch| !batch.is_empty())
                .ok_or(SqlError::Consumed)
        })
        .ok_or(SqlError::Memory(MemoryError::Busy))?
}

#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
/// Take ownership of admitted batch inputs from their transfer cell, refusing reuse.
fn take_batch_input<A: Send + 'static>(
    batch: &BatchInput,
    builder: PreparedSqlRowsBuilder<PreparedSqlBatchItem<A>>,
) -> Result<
    (
        PreparedSqlBatch,
        PreparedSqlRowsBuilder<PreparedSqlBatchItem<A>>,
    ),
    SqlError,
> {
    let mut batch = batch
        .try_with(|input| {
            let Some(batch) = input.as_mut() else {
                return Err(SqlError::Consumed);
            };
            if batch.len() > builder.capacity() {
                return Err(SqlError::RowLimit {
                    limit: builder.capacity(),
                });
            }
            batch.reserve_materializations()?;
            input.take().ok_or(SqlError::Consumed)
        })
        .ok_or(SqlError::Memory(MemoryError::Busy))??;
    batch.materialize_reserved_all()?;
    Ok((batch, builder))
}

/// Decode and publish batch results while preserving each producing statement index.
trait BatchDestination<R>: Send + 'static {
    /// Published batch result retained after the native cursor closes.
    type Output: Send + 'static;
    /// Decoded item awaiting an explicit commit to the destination.
    type Pending;
    /// Return the maximum number of items that the admitted destination can retain.
    fn capacity(&self) -> usize;
    /// Return the free item slots before another cursor yield is accepted.
    fn remaining(&self) -> usize;
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Decode the cursor item without publishing it to the output.
    fn decode(
        &mut self,
        item: either::Either<sqlx::TursoQueryResult, sqlx::TursoRow>,
        env: &R,
    ) -> Result<Self::Pending, CursorDecodeError>;
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Commit one previously decoded item to the admitted destination.
    fn commit(&mut self, index: usize, value: Self::Pending) -> Result<(), SqlError>;
    /// Finish the destination and transfer its published batch result.
    fn finish(self) -> Self::Output;
}
/// Ordinary row decoder and fixed batch output used by the incremental cursor.
struct BatchRowsDestination<A: Send + 'static, R: Send + Sync + 'static> {
    /// Fixed-capacity result builder or preadmitted byte-buffer outputs.
    rows: PreparedSqlRowsBuilder<PreparedSqlBatchItem<A>>,
    /// Retained row decoding authority invoked only after native row admission.
    decoder: RowDecoder<A, R>,
}
impl<A: Send + 'static, R: Send + Sync + 'static> BatchDestination<R>
    for BatchRowsDestination<A, R>
{
    /// The admitted mixed batch of result metadata and owned SQL rows.
    type Output = PreparedSqlRows<PreparedSqlBatchItem<A>>;
    /// One decoded row or result record awaiting publication.
    type Pending = either::Either<sqlx::TursoQueryResult, A>;
    /// Report the fixed capacity admitted for this mixed batch.
    fn capacity(&self) -> usize {
        self.rows.capacity()
    }
    /// Return the unused capacity of the mixed batch.
    fn remaining(&self) -> usize {
        self.rows.remaining()
    }
    /// Retain result metadata or decode the borrowed native row into an owned SQL row.
    fn decode(
        &mut self,
        item: either::Either<sqlx::TursoQueryResult, sqlx::TursoRow>,
        env: &R,
    ) -> Result<Self::Pending, CursorDecodeError> {
        Ok(match item {
            either::Either::Left(metadata) => either::Either::Left(metadata),
            either::Either::Right(row) => either::Either::Right(
                self.decoder
                    .decode_ref_with_env(&row, env)
                    .map_err(SqlError::Decode)?,
            ),
        })
    }
    /// Record the statement identity and publish one item into the fixed batch.
    fn commit(&mut self, index: usize, value: Self::Pending) -> Result<(), SqlError> {
        self.rows
            .try_push(PreparedSqlBatchItem {
                statement_index: index,
                value,
            })
            .map_err(|value| {
                drop(value);
                SqlError::RowLimit {
                    limit: self.rows.capacity(),
                }
            })
    }
    /// Transfer the accumulated batch to the query caller.
    fn finish(self) -> Self::Output {
        self.rows.finish()
    }
}

/// Environment-aware prepared decoder and fixed batch output retained through execution.
struct PreparedBatchRowsDestination<A: Send + 'static, R: Send + Sync + 'static> {
    /// Fixed-capacity result builder or preadmitted byte-buffer outputs.
    rows: PreparedSqlRowsBuilder<PreparedSqlBatchItem<A>>,
    /// Retained row decoding authority invoked only after native row admission.
    decoder: RowDecoder<A, R>,
    /// Retained caller environment needed by prepared row decoding.
    environment: effect::__private::prepared_graph::Environment<R>,
}
impl<A: Send + 'static, R: Send + Sync + 'static> BatchDestination<()>
    for PreparedBatchRowsDestination<A, R>
{
    /// The admitted mixed batch of execution results and caller-projected rows.
    type Output = PreparedSqlRows<PreparedSqlBatchItem<A>>;
    /// One result record or projected row awaiting publication.
    type Pending = either::Either<sqlx::TursoQueryResult, A>;
    /// Report the fixed capacity reserved for projected results.
    fn capacity(&self) -> usize {
        self.rows.capacity()
    }
    /// Return the number of projected items that the backing can still accept.
    fn remaining(&self) -> usize {
        self.rows.remaining()
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned row diagnostics without an extra heap allocation"
    )]
    /// Decode a native row through the prepared reader and retained environment.
    fn decode(
        &mut self,
        item: either::Either<sqlx::TursoQueryResult, sqlx::TursoRow>,
        (): &(),
    ) -> Result<Self::Pending, CursorDecodeError> {
        Ok(match item {
            either::Either::Left(metadata) => either::Either::Left(metadata),
            either::Either::Right(row) => either::Either::Right(
                self.environment
                    .with(|env| self.decoder.decode_ref_with_env(&row, env))
                    .map_err(CursorDecodeError::Defect)?
                    .map_err(SqlError::Decode)?,
            ),
        })
    }
    /// Publish one item with its originating statement index.
    fn commit(&mut self, index: usize, value: Self::Pending) -> Result<(), SqlError> {
        self.rows
            .try_push(PreparedSqlBatchItem {
                statement_index: index,
                value,
            })
            .map_err(|value| {
                drop(value);
                SqlError::RowLimit {
                    limit: self.rows.capacity(),
                }
            })
    }
    /// Transfer the batch of committed results and projected rows.
    fn finish(self) -> Self::Output {
        self.rows.finish()
    }
}

/// Complete batch cursor capture: session, statements, output destination, and first row reservation.
struct BatchCursorInput<D, S = NativeSession> {
    /// Session authority retained throughout cursor execution and cleanup.
    session: S,
    /// Ordered prepared statements retained until their cursor execution retires.
    batch: PreparedSqlBatch,
    /// Decoder and output storage retained by the active incremental cursor.
    destination: D,
    /// Optional first native cursor backing reserved before consuming one-use input.
    first: Option<ReservedNativeRows>,
}

/// Prepared future-frame reservation used to drive an incremental SQL cursor.
type CursorFrameReservation<I, R, F, A> = Result<
    effect::PreparedContextualFutureReservation<I, R, F, A, SqlError>,
    effect::memory::MemoryError,
>;

/// Drive the prepared batch cursor using the shared cancellation-aware implementation.
async fn batch_cursor<R: Send + Sync + 'static, D: BatchDestination<R>>(
    input: BatchCursorInput<D>,
    env: Arc<R>,
    context: NativeContext,
) -> Exit<D::Output, SqlError> {
    let cancellation = match context.cancellation() {
        Ok(cancellation) => cancellation,
        Err(error) => return Exit::Fail(SqlError::Memory(error)),
    };
    batch_cursor_shared(input, env.as_ref(), cancellation, None).await
}

/// Drive the native batch incrementally, committing decoded items before requesting more.
async fn batch_cursor_shared<R, D, C, S>(
    input: BatchCursorInput<D, S>,
    env: &R,
    cancellation: C,
    panic: Option<effect::PreparedPanicReservation>,
) -> Exit<D::Output, SqlError>
where
    R: Send + Sync + 'static,
    D: BatchDestination<R>,
    C: SqlCancellationProbe,
    S: Borrow<NativeSession> + Send,
{
    let BatchCursorInput {
        session,
        mut batch,
        mut destination,
        mut first,
    } = input;
    match AssertUnwindSafe(async move {
        let session = session.borrow();
        let mut index = 0usize;
        while !batch.is_empty() {
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            if destination.remaining() < batch.len() {
                return Exit::Fail(SqlError::RowLimit {
                    limit: destination.capacity(),
                });
            }
            let reservation = if index == 0 {
                first.take()
            } else {
                match session.reserve_optional_rows() {
                    Ok(value) => value,
                    Err(error) => return error.into_exit(),
                }
            };
            let Some(native) = batch.take_first() else {
                return Exit::Fail(SqlError::Memory(effect::memory::MemoryError::InvalidLayout));
            };
            let mut cursor = match session
                .incremental_cursor_reserved(native, reservation)
                .await
            {
                Ok(cursor) => cursor,
                Err(error) => return error.into_exit(),
            };
            let outcome = loop {
                if cancellation.is_requested() {
                    break Exit::Interrupted;
                }
                let item = match cursor.next_item().await {
                    Ok(item) => item,
                    Err(error) => break error.into_exit(),
                };
                if cancellation.is_requested() {
                    break Exit::Interrupted;
                }
                let Some(item) = item else {
                    break Exit::Success(());
                };
                if destination.remaining() == 0 {
                    break Exit::Fail(SqlError::RowLimit {
                        limit: destination.capacity(),
                    });
                }
                let value = match destination.decode(item, env) {
                    Ok(value) => value,
                    Err(CursorDecodeError::Sql(error)) => break Exit::Fail(error),
                    Err(CursorDecodeError::Defect(defect)) => break Exit::Die(defect),
                };
                if cancellation.is_requested() {
                    break Exit::Interrupted;
                }
                if let Err(error) = destination.commit(index, value) {
                    break Exit::Fail(error);
                }
            };
            drop(cursor);
            match outcome {
                Exit::Success(()) => {}
                Exit::Fail(error) => return Exit::Fail(error),
                Exit::Die(defect) => return Exit::Die(defect),
                Exit::Interrupted => return Exit::Interrupted,
                Exit::FinalizationFailed(details) => return Exit::FinalizationFailed(details),
            }
            index = match index.checked_add(1) {
                Some(index) => index,
                None => {
                    return Exit::Fail(SqlError::Memory(
                        effect::memory::MemoryError::ArithmeticOverflow,
                    ));
                }
            };
        }
        Exit::Success(destination.finish())
    })
    .catch_unwind()
    .await
    {
        Ok(outcome) => outcome,
        Err(payload) => Exit::Die(match panic {
            Some(reservation) => reservation.capture(payload),
            None => Defect::from_panic(payload),
        }),
    }
}

/// Describe the work-frame layouts of the nested batch cursor.
fn batch_cursor_layouts<R, D, F>(
    _: fn(BatchCursorInput<D>, Arc<R>, NativeContext) -> F,
) -> effect::PreparedContextualFutureLayouts
where
    R: Send + Sync + 'static,
    D: BatchDestination<R>,
    F: Future<Output = Exit<D::Output, SqlError>> + Send + 'static,
{
    effect::PreparedContextualFutureReservation::<BatchCursorInput<D>, R, F, D::Output, SqlError>::layouts()
}

/// Reserve the contextual future for the batch cursor before it runs.
fn reserve_batch_cursor<R, D, F>(
    context: &NativeContext,
    _: fn(BatchCursorInput<D>, Arc<R>, NativeContext) -> F,
) -> CursorFrameReservation<BatchCursorInput<D>, R, F, D::Output>
where
    R: Send + Sync + 'static,
    D: BatchDestination<R>,
    F: Future<Output = Exit<D::Output, SqlError>> + Send + 'static,
{
    context.reserve_prepared_exit_future()
}

/// Checked-out byte buffers plus the count committed as successful outputs.
struct PreparedBytesDestinations {
    /// Fixed-capacity result builder or preadmitted byte-buffer outputs.
    rows: PreparedSqlRowsBuilder<effect::memory::BufferLease<'static>>,
    /// Number of output byte buffers committed as successfully copied rows.
    used: usize,
}
/// Prepared batch execution admission retaining its destination, callback session, row and cleanup state.
type BatchTransactionAdmission<D> = (
    PreparedSqlBatch,
    D,
    Option<crate::kernel::PreparedSqlCallbackSessionReservation>,
    Option<ReservedNativeRows>,
    Option<effect::CleanupFailures<SqlError>>,
);

/// Prepared batch savepoint admission retaining its destination, reservation, row and cleanup state.
type BatchSavepointAdmission<D> = (
    PreparedSqlBatch,
    D,
    Option<crate::kernel::SavepointReservation>,
    Option<ReservedNativeRows>,
    Option<effect::CleanupFailures<SqlError>>,
);

/// Reserved contextual future frames for one batch cursor invocation.
type BatchCursorReservation<R, D, F, A> =
    effect::PreparedContextualFutureReservation<BatchCursorInput<D>, R, F, A, SqlError>;

/// Execute an admitted batch cursor inside a transaction using its selected destination.
fn run_batch_transaction<R: Send + Sync + 'static, D: BatchDestination<R>>(
    kernel: SqlKernel,
    connection: Option<sqlx::pool::PoolConnection<Turso>>,
    prepared: BatchTransactionAdmission<D>,
    env: Arc<R>,
    context: NativeContext,
) -> impl Future<Output = Exit<D::Output, SqlError>> {
    let (batch, destination, reservation, first, cleanup) = prepared;
    run_transaction_async(
        kernel,
        reservation,
        connection,
        cleanup,
        env,
        context,
        move |tx, env, context| {
            let input = BatchCursorInput {
                session: tx.session,
                batch,
                destination,
                first,
            };
            batch_cursor(input, env, context)
        },
    )
}

/// Run a pre-reserved framed batch cursor inside a transaction.
fn run_framed_batch_transaction<R, D, F>(
    kernel: SqlKernel,
    connection: sqlx::pool::PoolConnection<Turso>,
    frames: BatchCursorReservation<R, D, F, D::Output>,
    prepared: BatchTransactionAdmission<D>,
    env: Arc<R>,
    context: NativeContext,
    cursor: fn(BatchCursorInput<D>, Arc<R>, NativeContext) -> F,
) -> impl Future<Output = Exit<D::Output, SqlError>>
where
    R: Send + Sync + 'static,
    D: BatchDestination<R>,
    F: Future<Output = Exit<D::Output, SqlError>> + Send + 'static,
{
    let (batch, destination, reservation, first, cleanup) = prepared;
    run_transaction_async(
        kernel,
        reservation,
        Some(connection),
        cleanup,
        env,
        context,
        move |tx, env, _| async move {
            let input = BatchCursorInput {
                session: tx.session,
                batch,
                destination,
                first,
            };
            frames.run(input, env, cursor).await
        },
    )
}

/// Run a pre-reserved framed batch cursor inside a savepoint.
fn run_framed_batch_savepoint<R, D, F>(
    session: NativeSession,
    frames: BatchCursorReservation<R, D, F, D::Output>,
    prepared: BatchSavepointAdmission<D>,
    env: Arc<R>,
    context: NativeContext,
    cursor: fn(BatchCursorInput<D>, Arc<R>, NativeContext) -> F,
) -> impl Future<Output = Exit<D::Output, SqlError>>
where
    R: Send + Sync + 'static,
    D: BatchDestination<R>,
    F: Future<Output = Exit<D::Output, SqlError>> + Send + 'static,
{
    let (batch, destination, reservation, first, cleanup) = prepared;
    run_savepoint_async(
        session,
        reservation,
        cleanup,
        env,
        context,
        move |tx, env, _| async move {
            let input = BatchCursorInput {
                session: tx.session,
                batch,
                destination,
                first,
            };
            frames.run(input, env, cursor).await
        },
    )
}

/// Prepared batch byte-output admission retaining buffers, first cursor, and cleanup state.
type BytesBatchAdmission = BatchTransactionAdmission<BatchBytesDestination>;

/// Complete admission for a byte batch and take the pending input only once capacity is secured.
fn finish_bytes_batch_admission(
    input: &BatchInput,
    kernel: &SqlKernel,
    destination: BatchBytesDestination,
    needs_row: Option<bool>,
) -> Exit<BytesBatchAdmission, SqlError> {
    let reservation = match kernel.reserve_optional_callback_session() {
        Ok(reservation) => reservation,
        Err(error) => return Exit::Fail(SqlError::Memory(error)),
    };
    let first = match reserve_batch_first_row(input, kernel, needs_row) {
        Ok(first) => first,
        Err(error) => return Exit::Fail(error),
    };
    let cleanup = match kernel.reserve_optional_cleanup() {
        Ok(cleanup) => cleanup,
        Err(error) => return Exit::Fail(SqlError::Memory(error)),
    };
    match take_bytes_batch(input, destination) {
        Ok((batch, destination)) => {
            Exit::Success((batch, destination, reservation, first, cleanup))
        }
        Err(error) => Exit::Fail(error),
    }
}

/// Column byte-copy policy and preadmitted buffers for statement-indexed batch outputs.
struct BatchBytesDestination {
    /// Fixed-capacity result builder or preadmitted byte-buffer outputs.
    rows: PreparedSqlRowsBuilder<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
    /// Number of output byte buffers committed as successfully copied rows.
    used: usize,
    /// Selected column identity used to locate the byte payload.
    column: crate::ColumnKey,
    /// Required SQL storage class for borrowed byte copying.
    kind: PreparedSqlBytesKind,
}
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Transfer the prepared byte batch and its destination from the batch input cell.
fn take_bytes_batch(
    batch: &BatchInput,
    destination: BatchBytesDestination,
) -> Result<(PreparedSqlBatch, BatchBytesDestination), SqlError> {
    let mut batch = batch
        .try_with(|input| {
            let current = input.as_mut().ok_or(SqlError::Consumed)?;
            if current.len() > destination.rows.capacity() {
                return Err(SqlError::RowLimit {
                    limit: destination.rows.capacity(),
                });
            }
            current.reserve_materializations()?;
            input.take().ok_or(SqlError::Consumed)
        })
        .ok_or(SqlError::Memory(MemoryError::Busy))??;
    batch.materialize_reserved_all()?;
    Ok((batch, destination))
}
impl BatchBytesDestination {
    /// Reserve a byte-batch destination with its row and byte backing before native execution.
    fn reserve(
        pool: &PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
        buffers: &effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
    ) -> Result<Self, effect::memory::MemoryError> {
        let mut rows = pool.reserve()?;
        while rows.remaining() != 0 {
            let mut buffer = buffers.checkout()?;
            buffer.clear();
            if let Err(item) = rows.try_push(PreparedSqlBatchItem {
                statement_index: 0,
                value: either::Either::Right(buffer),
            }) {
                drop(item);
                return Err(effect::memory::MemoryError::InvalidLayout);
            }
        }
        Ok(Self {
            rows,
            used: 0,
            column,
            kind,
        })
    }
}
impl<R> BatchDestination<R> for BatchBytesDestination {
    /// The mixed batch retaining each committed result or admitted byte buffer.
    type Output = PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>;
    /// An execution result to publish or an indication that row bytes were staged.
    type Pending = Option<sqlx::TursoQueryResult>;
    /// Report the bound on execution results and byte-bearing rows.
    fn capacity(&self) -> usize {
        self.rows.capacity()
    }
    /// Return the number of unused mixed batch slots.
    fn remaining(&self) -> usize {
        self.rows.capacity() - self.used
    }
    /// Stage execution metadata or copy selected bytes into the next admitted row buffer.
    fn decode(
        &mut self,
        item: either::Either<sqlx::TursoQueryResult, sqlx::TursoRow>,
        _: &R,
    ) -> Result<Self::Pending, CursorDecodeError> {
        let limit = self.rows.capacity();
        let output = self
            .rows
            .get_mut(self.used)
            .ok_or(SqlError::RowLimit { limit })?;
        match item {
            either::Either::Left(metadata) => Ok(Some(metadata)),
            either::Either::Right(row) => {
                let either::Either::Right(buffer) = &mut output.value else {
                    return Err(SqlError::Memory(effect::memory::MemoryError::InvalidLayout).into());
                };
                let bytes = borrowed_cell(&row, &self.column, self.kind)?;
                buffer.extend_from_slice(bytes).map_err(SqlError::Memory)?;
                Ok(None)
            }
        }
    }
    /// Publish metadata or associate the staged byte buffer with its statement.
    fn commit(&mut self, index: usize, value: Self::Pending) -> Result<(), SqlError> {
        let limit = self.rows.capacity();
        let output = self
            .rows
            .get_mut(self.used)
            .ok_or(SqlError::RowLimit { limit })?;
        if let Some(metadata) = value {
            let old = std::mem::replace(
                output,
                PreparedSqlBatchItem {
                    statement_index: index,
                    value: either::Either::Left(metadata),
                },
            );
            drop(old);
        } else {
            output.statement_index = index;
        }
        self.used += 1;
        Ok(())
    }
    /// Drop unused byte buffers and return the committed batch.
    fn finish(mut self) -> Self::Output {
        while self.rows.len() > self.used {
            drop(self.rows.pop());
        }
        self.rows.finish()
    }
}
impl PreparedBytesDestinations {
    /// Reserve a destination for the query's decoded byte cells.
    fn reserve(
        pool: &PreparedSqlRowsPool<effect::memory::BufferLease<'static>>,
        buffers: &effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>,
    ) -> Result<Self, effect::memory::MemoryError> {
        let mut rows = pool.reserve()?;
        while rows.remaining() != 0 {
            let mut buffer = buffers.checkout()?;
            buffer.clear();
            if let Err(buffer) = rows.try_push(buffer) {
                drop(buffer);
                return Err(effect::memory::MemoryError::InvalidLayout);
            }
        }
        Ok(Self { rows, used: 0 })
    }
    /// Finish the query destination and transfer the completed rows.
    fn finish(mut self) -> PreparedSqlRows<effect::memory::BufferLease<'static>> {
        while self.rows.len() > self.used {
            drop(self.rows.pop());
        }
        self.rows.finish()
    }
}

/// Separate row decoding from committed output publication during incremental query execution.
trait QueryDestination<R>: Send + 'static {
    /// Published query result after the cursor has been retired.
    type Output: Send + 'static;
    /// Decoded row awaiting publication into the admitted output.
    type Pending;
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Decode one borrowed native row into a pending destination item.
    fn decode(&mut self, row: &sqlx::TursoRow, env: &R)
    -> Result<Self::Pending, CursorDecodeError>;
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Publish one pending row to the prepared result.
    fn commit(&mut self, value: Self::Pending) -> Result<(), SqlError>;
    /// Finish the destination without acquiring additional backing.
    fn finish(self) -> Self::Output;
}
/// Keep typed SQL failures distinct from caught decoder defects until cursor cleanup completes.
enum CursorDecodeError {
    /// An expected SQL failure while decoding a cursor item.
    Sql(
        /// The typed failure returned by SQL decoding or row admission.
        SqlError,
    ),
    /// A defect captured while projecting a borrowed native value.
    Defect(
        /// The caught decoder panic retained until cursor cleanup settles.
        Defect,
    ),
}
impl From<SqlError> for CursorDecodeError {
    /// Preserve an expected SQL failure in the cursor's decode outcome.
    fn from(error: SqlError) -> Self {
        Self::Sql(error)
    }
}
/// Single-query byte-copy destination selecting one column and its expected storage class.
struct BytesDestination {
    /// Preadmitted output ownership retained across incremental row copying.
    destinations: PreparedBytesDestinations,
    /// Selected column identity used to locate the byte payload.
    column: crate::ColumnKey,
    /// Required SQL storage class for borrowed byte copying.
    kind: PreparedSqlBytesKind,
}
impl<R> QueryDestination<R> for BytesDestination {
    /// An ordered collection of byte buffers through the last committed row.
    type Output = PreparedSqlRows<effect::memory::BufferLease<'static>>;
    /// Staged bytes reside in the destination buffer before the row is published.
    type Pending = ();
    /// Copy the projected bytes from a borrowed native row into the next admitted buffer.
    fn decode(&mut self, row: &sqlx::TursoRow, _: &R) -> Result<(), CursorDecodeError> {
        let limit = self.destinations.rows.capacity();
        let buffer = self
            .destinations
            .rows
            .get_mut(self.destinations.used)
            .ok_or(SqlError::RowLimit { limit })?;
        let bytes = borrowed_cell(row, &self.column, self.kind)?;
        buffer.extend_from_slice(bytes).map_err(SqlError::Memory)?;
        Ok(())
    }
    /// Include the staged byte buffer in the committed prefix.
    fn commit(&mut self, (): ()) -> Result<(), SqlError> {
        self.destinations.used += 1;
        Ok(())
    }
    /// Release unused row buffers and transfer the committed prefix.
    fn finish(self) -> Self::Output {
        self.destinations.finish()
    }
}
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
/// Project the requested SQL column as borrowed text or bytes without copying its payload.
fn borrowed_cell<'a>(
    row: &'a sqlx::TursoRow,
    column: &crate::ColumnKey,
    kind: PreparedSqlBytesKind,
) -> Result<&'a [u8], SqlError> {
    match (column, kind) {
        (crate::ColumnKey::Name(name), PreparedSqlBytesKind::Text) => {
            row.try_get::<&str, _>(*name).map(str::as_bytes)
        }
        (crate::ColumnKey::RegionalName(name), PreparedSqlBytesKind::Text) => {
            row.try_get::<&str, _>(name.as_str()).map(str::as_bytes)
        }
        (crate::ColumnKey::Ordinal(index), PreparedSqlBytesKind::Text) => {
            row.try_get::<&str, _>(*index).map(str::as_bytes)
        }
        (crate::ColumnKey::Name(name), PreparedSqlBytesKind::Blob) => {
            row.try_get::<&[u8], _>(*name)
        }
        (crate::ColumnKey::RegionalName(name), PreparedSqlBytesKind::Blob) => {
            row.try_get::<&[u8], _>(name.as_str())
        }
        (crate::ColumnKey::Ordinal(index), PreparedSqlBytesKind::Blob) => {
            row.try_get::<&[u8], _>(*index)
        }
    }
    .map_err(SqlError::Provider)
}
/// Ordinary row decoder and fixed result builder used by an incremental query.
struct RowsDestination<A: Send + 'static, R: Send + Sync + 'static> {
    /// Fixed-capacity result builder or preadmitted byte-buffer outputs.
    rows: PreparedSqlRowsBuilder<A>,
    /// Retained row decoding authority invoked only after native row admission.
    decoder: RowDecoder<A, R>,
}
impl<A: Send + 'static, R: Send + Sync + 'static> QueryDestination<R> for RowsDestination<A, R> {
    /// The fixed output collection of retained SQL rows.
    type Output = PreparedSqlRows<A>;
    /// One retained SQL row awaiting publication.
    type Pending = A;
    /// Check remaining capacity before projecting and retaining a borrowed native row.
    fn decode(&mut self, row: &sqlx::TursoRow, env: &R) -> Result<A, CursorDecodeError> {
        if self.rows.remaining() == 0 {
            return Err(SqlError::RowLimit {
                limit: self.rows.capacity(),
            }
            .into());
        }
        self.decoder
            .decode_ref_with_env(row, env)
            .map_err(SqlError::Decode)
            .map_err(Into::into)
    }
    /// Push one retained SQL row into the bounded destination.
    fn commit(&mut self, value: A) -> Result<(), SqlError> {
        self.rows.try_push(value).map_err(|value| {
            drop(value);
            SqlError::RowLimit {
                limit: self.rows.capacity(),
            }
        })
    }
    /// Transfer the admitted rows to the caller.
    fn finish(self) -> Self::Output {
        self.rows.finish()
    }
}

/// Prepared decoder, retained environment authority, and fixed result output builder.
struct PreparedRowsDestination<A: Send + 'static, R: Send + Sync + 'static> {
    /// Fixed-capacity result builder or preadmitted byte-buffer outputs.
    rows: PreparedSqlRowsBuilder<A>,
    /// Retained row decoding authority invoked only after native row admission.
    decoder: RowDecoder<A, R>,
    /// Retained caller environment needed by prepared row decoding.
    environment: effect::__private::prepared_graph::Environment<R>,
}
impl<A: Send + 'static, R: Send + Sync + 'static> QueryDestination<()>
    for PreparedRowsDestination<A, R>
{
    /// The fixed output collection of caller-projected rows.
    type Output = PreparedSqlRows<A>;
    /// One prepared row projection awaiting publication.
    type Pending = A;
    #[expect(
        clippy::result_large_err,
        reason = "retains owned row diagnostics without an extra heap allocation"
    )]
    /// Decode the borrowed row through the prepared reader using the retained environment.
    fn decode(&mut self, row: &sqlx::TursoRow, (): &()) -> Result<A, CursorDecodeError> {
        if self.rows.remaining() == 0 {
            return Err(SqlError::RowLimit {
                limit: self.rows.capacity(),
            }
            .into());
        }
        self.environment
            .with(|env| self.decoder.decode_ref_with_env(row, env))
            .map_err(CursorDecodeError::Defect)?
            .map_err(SqlError::Decode)
            .map_err(Into::into)
    }
    /// Push one projected row into the bounded destination.
    fn commit(&mut self, value: A) -> Result<(), SqlError> {
        self.rows.try_push(value).map_err(|value| {
            drop(value);
            SqlError::RowLimit {
                limit: self.rows.capacity(),
            }
        })
    }
    /// Transfer the admitted projections to the caller.
    fn finish(self) -> Self::Output {
        self.rows.finish()
    }
}

/// Capture owning one query session, statement, destination, and initial native row reservation.
struct QueryCursorInput<D, S = NativeSession> {
    /// Session authority retained throughout cursor execution and cleanup.
    session: S,
    /// Inert statement source transferred into native execution at most once.
    statement: SqlStatement,
    /// Preadmitted output ownership retained across incremental row copying.
    destinations: D,
    /// Optional first native cursor backing reserved before consuming one-use input.
    first: Option<ReservedNativeRows>,
}

/// Prepare the native row cursor input before handing it to the nested execution.
const fn rows_cursor_input<A: Send + 'static, R: Send + Sync + 'static>(
    session: NativeSession,
    statement: SqlStatement,
    rows: PreparedSqlRowsBuilder<A>,
    decoder: RowDecoder<A, R>,
    first: Option<ReservedNativeRows>,
) -> QueryCursorInput<RowsDestination<A, R>> {
    QueryCursorInput {
        session,
        statement,
        destinations: RowsDestination { rows, decoder },
        first,
    }
}

/// Drive the prepared query cursor using the shared decoder and destination implementation.
async fn query_cursor<R: Send + Sync + 'static, D: QueryDestination<R>>(
    input: QueryCursorInput<D>,
    env: Arc<R>,
    context: NativeContext,
) -> Exit<D::Output, SqlError> {
    let cancellation = match context.cancellation() {
        Ok(cancellation) => cancellation,
        Err(error) => return Exit::Fail(SqlError::Memory(error)),
    };
    query_cursor_shared(input, env.as_ref(), cancellation, None).await
}

/// Drive incremental reads, cancellation checks and row publication into the admitted destination.
async fn query_cursor_shared<R, D, C, S>(
    input: QueryCursorInput<D, S>,
    env: &R,
    cancellation: C,
    panic: Option<effect::PreparedPanicReservation>,
) -> Exit<D::Output, SqlError>
where
    R: Send + Sync + 'static,
    D: QueryDestination<R>,
    C: SqlCancellationProbe,
    S: Borrow<NativeSession> + Send,
{
    let QueryCursorInput {
        session,
        statement,
        mut destinations,
        first,
    } = input;
    match AssertUnwindSafe(async move {
        if cancellation.is_requested() {
            return Exit::Interrupted;
        }
        let mut cursor = match session
            .borrow()
            .incremental_cursor_reserved(statement, first)
            .await
        {
            Ok(cursor) => cursor,
            Err(error) => return error.into_exit(),
        };
        let outcome = loop {
            if cancellation.is_requested() {
                break Exit::Interrupted;
            }
            let row = match cursor.next_row().await {
                Ok(row) => row,
                Err(error) => break error.into_exit(),
            };
            if cancellation.is_requested() {
                break Exit::Interrupted;
            }
            let Some(row) = row else {
                break Exit::Success(());
            };
            let value = match destinations.decode(&row, env) {
                Ok(value) => value,
                Err(CursorDecodeError::Sql(error)) => break Exit::Fail(error),
                Err(CursorDecodeError::Defect(defect)) => break Exit::Die(defect),
            };
            if cancellation.is_requested() {
                break Exit::Interrupted;
            }
            if let Err(error) = destinations.commit(value) {
                break Exit::Fail(error);
            }
        };
        drop(cursor);
        match outcome {
            Exit::Success(()) => Exit::Success(destinations.finish()),
            Exit::Fail(error) => Exit::Fail(error),
            Exit::Die(defect) => Exit::Die(defect),
            Exit::Interrupted => Exit::Interrupted,
            Exit::FinalizationFailed(details) => Exit::FinalizationFailed(details),
        }
    })
    .catch_unwind()
    .await
    {
        Ok(outcome) => outcome,
        Err(payload) => Exit::Die(match panic {
            Some(reservation) => reservation.capture(payload),
            None => Defect::from_panic(payload),
        }),
    }
}

/// Describe the contextual work frames retained while the query cursor runs.
fn query_cursor_layouts<R, D, F>(
    _: fn(QueryCursorInput<D>, Arc<R>, NativeContext) -> F,
) -> effect::PreparedContextualFutureLayouts
where
    R: Send + Sync + 'static,
    D: QueryDestination<R>,
    F: Future<Output = Exit<D::Output, SqlError>> + Send + 'static,
{
    effect::PreparedContextualFutureReservation::<QueryCursorInput<D>, R, F, D::Output, SqlError>::layouts()
}

/// Reserve the nested contextual future for the query cursor.
fn reserve_query_cursor<R, D, F>(
    context: &NativeContext,
    _: fn(QueryCursorInput<D>, Arc<R>, NativeContext) -> F,
) -> CursorFrameReservation<QueryCursorInput<D>, R, F, D::Output>
where
    R: Send + Sync + 'static,
    D: QueryDestination<R>,
    F: Future<Output = Exit<D::Output, SqlError>> + Send + 'static,
{
    context.reserve_prepared_exit_future()
}

/// Execute one fresh statement on a scoped frame with cooperative cancellation at boundaries.
fn session_execute<M, R: Send + Sync + 'static>(
    session: NativeSession,
    storage: &effect::EffectConstruction<R, SqlError>,
    statement: impl StatementSource<M>,
) -> Effect<u64, SqlError, R> {
    // The concrete factory lives in the selected recipe frame. Construction and
    // abandonment do not invoke it; each actual run evaluates it directly in
    // this future only after session and nested-frame admission succeed.
    let factory = match storage.capture(statement.into_factory()) {
        Ok(factory) => factory,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    effect_future! {
        exit_with_context; storage:storage, body: move |_, context| {
            let session = session.try_clone_prepared();
            let factory = factory.try_clone();
            async move {
                let cancellation = match context.cancellation() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                let (session, factory) = match (session, factory) {
                    (Ok(session), Ok(factory)) => (session, factory),
                    (Err(error), _) | (_, Err(error)) => {
                        return Exit::Fail(SqlError::Memory(error));
                    }
                };
                let statement = match catch_unwind(AssertUnwindSafe(factory.value())) {
                    Ok(Ok(statement)) => statement,
                    Ok(Err(error)) => return error.into_exit(),
                    Err(panic) => return Exit::Die(Defect::from_panic(panic)),
                };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                match session.execute(statement).await {
                    Ok(result) if !cancellation.is_requested() => {
                        Exit::Success(result.rows_affected())
                    }
                    Ok(_) => Exit::Interrupted,
                    Err(error) => error.into_exit(),
                }
            }
        },
    }
}
/// Decode rows on a transaction/session frame without opening another lease.
fn session_query<M, A: Send + 'static, R: Send + Sync + 'static>(
    session: &NativeSession,
    statement: impl StatementSource<M>,
    decoder: RowDecoder<A, R>,
    memory: &crate::PreparedSqlQueryMemory<A>,
    storage: &effect::EffectConstruction<R, SqlError>,
) -> Effect<crate::PreparedSqlQueryRows<A>, SqlError, R> {
    let factory = match storage.capture(statement.into_factory()) {
        Ok(factory) => factory,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let memory = match memory.try_clone() {
        Ok(memory) => memory,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let session = match session.try_clone_prepared() {
        Ok(session) => session,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    effect_future! { exit_with_context; storage:storage, body:move |env:Arc<R>,context| {
        let session = session.try_clone_prepared();
        let factory = factory.try_clone();
        let decoder = decoder.try_clone();
        let admission = memory.admit();
        async move {
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let (session,factory,decoder,admission) = match (session,factory,decoder,admission) {
                (Ok(session),Ok(factory),Ok(decoder),Ok(admission)) => (session,factory,decoder,admission),
                (Err(error),_,_,_) | (_,Err(error),_,_) | (_,_,Err(error),_) | (_,_,_,Err(error)) => return Exit::Fail(SqlError::Memory(error)),
            };
            crate::query::run(crate::query::QueryLease::Existing(&session),factory.value(),&decoder,env,context,admission).await
        }
    }, }
}

/// Share the core Stream/Sink adapter between independent sessions and transaction frames.
fn fold_from_cursor<A, S, R>(
    storage: &effect::EffectConstruction<R, SqlError>,
    execution: &effect::PreparedScopedExecution<SqlError>,
    acquire: Effect<CursorOwner, SqlError, R>,
    decoder: RowDecoder<A, R>,
    initial: impl Fn() -> S + Send + Sync + 'static,
    step: impl Fn(S, A) -> Effect<S, SqlError, R> + Send + Sync + 'static,
) -> Effect<S, SqlError, R>
where
    A: Send + 'static,
    S: Send + 'static,
    R: Send + Sync + 'static,
{
    let source = stream! {
        pull: acquire,
        read: move |resource| {
            let decoder = match decoder.try_clone() { Ok(decoder) => decoder, Err(error) => return effect_fail! { error: SqlError::Memory(error), }, };
            effect_future! {
                exit_with_context; body: move |env, context| {
                let owner = resource.with(|owner| owner.cursor.try_clone());
                let decoder = decoder.try_clone();
                async move {
                let cancellation = match context.cancellation() { Ok(cancellation) => cancellation, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                    let owner = match owner {
                        Ok(Ok(owner)) => owner,
                        Ok(Err(error)) => return Exit::Fail(SqlError::Memory(error)),
                        Err(defect) => return Exit::Die(defect),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let decoder = match decoder { Ok(decoder) => decoder, Err(error) => return Exit::Fail(SqlError::Memory(error)), };
                    let mut owner = owner.value().lock().await;
                    let Some(cursor) = owner.as_mut() else { return Exit::Fail(SqlError::InactiveSession); };
                    match cursor.next_row().await {
                        Ok(Some(row)) => match decoder
                                .decode(row, env, context)
                                .await
                                .map_error(SqlError::Decode)
                                .into_failure() {
                            Ok(value) => Exit::Success(effect::Chunk::One(value)),
                            Err(exit) => exit,
                        },
                        Ok(None) => Exit::Success(effect::Chunk::End),
                        Err(error) => error.into_exit(),
                    }
                }
            }, }
        },
        release: |owner| {
            effect_resource! {
                release_exit_future;
                body: move |_| async move {
                owner.close().await
                },
            }
        },
    };
    sink! {
        fold_effect;
        initial: initial,
        step: step,
    }
    .run(storage, execution, source)
}

/// Lower shared scoped operations to the same native session helpers for ordinary and transaction handles.
macro_rules! scoped_operations {
    ($handle:ty) => {
        impl $handle {
            /// Decode only one optional native row under this frame; `NULL`/type failures remain errors.
            pub fn first<M, A: Send + 'static, R: Send + Sync + 'static>(&self, statement: impl StatementSource<M>, decoder: RowDecoder<A, R>) -> Effect<Option<A>, SqlError, R> { session_first(self.session.clone(), statement, decoder) }
            /// Decode a required native scalar from ordinal zero; absent rows remain `RowAbsent`.
            pub fn scalar<M, T, R>(&self, statement: impl StatementSource<M>) -> Effect<T, SqlError, R>
            where T: Send + 'static + Type<Turso>, for<'a> T: Decode<'a, Turso>, R: Send + Sync + 'static {
                session_scalar(self.session.clone(), statement)
            }
            /// Incrementally fold native rows without buffering; the enclosing scope retains the lease.
            pub fn fold_rows<M, A, S, R>(&self, storage: &effect::EffectConstruction<R,SqlError>, execution: &effect::PreparedScopedExecution<SqlError>, statement: impl StatementSource<M>, decoder: RowDecoder<A, R>, initial: impl Fn() -> S + Send + Sync + 'static, step: impl Fn(S, A) -> Result<S, SqlError> + Send + Sync + 'static) -> Effect<S, SqlError, R>
            where A: Send + 'static, S: Send + 'static, R: Send + Sync + 'static {
                sql! {
                    fold_effect;
                    storage: storage, execution: execution,
                    client: self,
                    statement: statement,
                    decoder: decoder,
                    initial: initial,
                    step: move |state, row| effect_from_result! { once; result: step(state, row), },
                }
            }
            /// Fold rows through core Stream/Sink and the selected R; row callbacks cannot reopen this live cursor frame.
            pub fn fold_rows_effect<M, A, S, R>(&self, storage: &effect::EffectConstruction<R,SqlError>, execution: &effect::PreparedScopedExecution<SqlError>, statement: impl StatementSource<M>, decoder: RowDecoder<A, R>, initial: impl Fn() -> S + Send + Sync + 'static, step: impl Fn(S, A) -> Effect<S, SqlError, R> + Send + Sync + 'static) -> Effect<S, SqlError, R>
            where A: Send + 'static, S: Send + 'static, R: Send + Sync + 'static { session_fold(storage,execution,self.session.clone(), statement, decoder, initial, step) }
            /// Run ordered native statement/result sets on this frame; atomicity comes only from its enclosing transaction.
            pub fn batch<R: Send + Sync + 'static>(&self, statements: impl Fn() -> Result<Vec<SqlStatement>, SqlError> + Send + Sync + 'static) -> Effect<Vec<BatchResult>, SqlError, R> { session_batch(self.session.clone(), statements) }
        }
    };
}
scoped_operations!(SqlSession);
scoped_operations!(SqlTransaction);

impl SqlSession {
    /// Buffer typed native rows within this scoped lease without reacquiring the pool.
    pub fn query<M, A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        memory: &crate::PreparedSqlQueryMemory<A>,
        storage: &effect::EffectConstruction<R, SqlError>,
    ) -> Effect<crate::PreparedSqlQueryRows<A>, SqlError, R> {
        session_query(&self.session, statement, decoder, memory, storage)
    }
    /// Move an execution-local statement once; a fresh factory is required for reusable descriptions.
    pub fn execute_once<R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        statement: SqlStatement,
    ) -> Effect<u64, SqlError, R> {
        sql! { execute; client: self, storage: storage, statement: one_statement(statement), }
    }
    /// Execute a checked `SQLx`/native callback under a lifetime-bound exclusive connection borrow.
    pub fn native<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        body: impl for<'a> Fn(&'a mut sqlx::TursoConnection) -> crate::NativeFuture<'a, A>
        + Send
        + Sync
        + 'static,
    ) -> Effect<A, SqlError, R> {
        session_native(self.session.clone(), body)
    }
}
impl SqlClient {
    /// Run an Effect under one fresh ordinary session and await its close on every complete exit.
    pub fn with_session<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        body: impl Fn(SqlSession) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    ) -> Effect<A, SqlError, R> {
        let kernel = self.kernel.clone();
        let body = Arc::new(body);
        effect_future! {
            exit_with_context; body: move |env, context| {
            let kernel = kernel.clone();
            let body = body.clone();
            async move {
                let cancellation = match context.cancellation() { Ok(cancellation) => cancellation, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                let session = match kernel.session().await {
                    Ok(session) => session,
                    Err(error) => return error.into_exit(),
                };
                let outcome = match catch_unwind(AssertUnwindSafe(|| {
                    body(SqlSession {
                        session: session.clone(),
                    })
                })) {
                    Ok(program) => effect::effect! { run_in_context; context: context, program: program, environment: env, }.await,
                    Err(panic) => Exit::Die(Defect::from_panic(panic)),
                };
                append_session_close(outcome, &session).await
            }
        }, }
    }
    /// Transfer a freshly acquired async native `SQLx` owner into a scoped Effect session.
    /// The factory may adopt a native database/connection through `SQLx`'s real ownership APIs.
    pub fn with_native_session<A, R, F>(
        &self,
        acquire: impl Fn() -> F + Send + Sync + 'static,
        body: impl Fn(SqlSession) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    ) -> Effect<A, SqlError, R>
    where
        A: Send + 'static,
        R: Send + Sync + 'static,
        F: Future<Output = Result<sqlx::TursoConnection, SqlError>> + Send + 'static,
    {
        let acquire = Arc::new(acquire);
        let body = Arc::new(body);
        effect_future! {
            exit_with_context; body: move |env, context| {
            let acquire = acquire.clone();
            let body = body.clone();
            async move {
                let cancellation = match context.cancellation() { Ok(cancellation) => cancellation, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                let session = match acquire().await {
                    Ok(connection) => NativeSession::adopt(connection),
                    Err(error) => return error.into_exit(),
                };
                let outcome = match catch_unwind(AssertUnwindSafe(|| {
                    body(SqlSession {
                        session: session.clone(),
                    })
                })) {
                    Ok(program) => effect::effect! { run_in_context; context: context, program: program, environment: env, }.await,
                    Err(panic) => Exit::Die(Defect::from_panic(panic)),
                };
                append_session_close(outcome, &session).await
            }
        }, }
    }
}
impl Sql {
    /// Read a required scalar from a factory or transferred input through the selected capability.
    pub fn scalar<M, T, R>(statement: impl StatementSource<M>) -> Effect<T, SqlError, R>
    where
        T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
        R: HasSqlClient + Send + Sync + 'static,
    {
        let statement = Arc::new(statement.into_factory());
        effect_future! {
            exit_with_context; body: move |environment: Arc<R>, context| {
                let statement = statement.clone();
                async move {
                    let cancellation = match context.cancellation() {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SqlError::Memory(error)),
                    };
                    if cancellation.is_requested() {
                        return Exit::Interrupted;
                    }
                    let kernel = match catch_unwind(AssertUnwindSafe(|| {
                        environment.sql_client().kernel.clone()
                    })) {
                        Ok(kernel) => kernel,
                        Err(panic) => return Exit::Die(Defect::from_panic(panic)),
                    };
                    run_client_scalar(&kernel, statement.as_ref(), cancellation).await
                }
            },
        }
    }
}

/// Acquire an independent session, execute one statement factory, and append close faults.
async fn run_client_execute(
    kernel: &SqlKernel,
    statement: impl FnOnce() -> Result<SqlStatement, SqlError> + Send,
    cancellation: &effect::Cancellation,
) -> Exit<u64, SqlError> {
    let session = match kernel.session().await {
        Ok(session) => session,
        Err(error) => return error.into_exit(),
    };
    let outcome = AssertUnwindSafe(async {
        if cancellation.is_requested() {
            return Exit::Interrupted;
        }
        let statement = match statement() {
            Ok(statement) => statement,
            Err(error) => return error.into_exit(),
        };
        match session.execute(statement).await {
            Ok(result) if !cancellation.is_requested() => Exit::Success(result.rows_affected()),
            Ok(_) => Exit::Interrupted,
            Err(error) => error.into_exit(),
        }
    })
    .catch_unwind()
    .await
    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
    append_session_close(outcome, &session).await
}

/// Acquire an independent session, decode one optional row, and append close faults.
async fn run_client_first<A: Send + 'static, R: Send + Sync + 'static>(
    kernel: &SqlKernel,
    statement: impl FnOnce() -> Result<SqlStatement, SqlError> + Send,
    decoder: &RowDecoder<A, R>,
    env: Arc<R>,
    context: NativeContext,
) -> Exit<Option<A>, SqlError> {
    let session = match kernel.session().await {
        Ok(session) => session,
        Err(error) => return error.into_exit(),
    };
    let work = AssertUnwindSafe(async {
        let cancellation = match context.cancellation() {
            Ok(cancellation) => cancellation,
            Err(error) => return Exit::Fail(SqlError::Memory(error)),
        };
        if cancellation.is_requested() {
            return Exit::Interrupted;
        }
        let statement = match statement() {
            Ok(statement) => statement,
            Err(error) => return error.into_exit(),
        };
        match session.first(statement).await {
            Ok(None) if cancellation.is_requested() => Exit::Interrupted,
            Ok(None) => Exit::Success(None),
            Ok(Some(row)) => match decoder
                .decode(row, env, context)
                .await
                .map_error(SqlError::Decode)
                .into_failure::<Option<A>>()
            {
                Ok(value) => Exit::Success(Some(value)),
                Err(exit) => exit,
            },
            Err(error) => error.into_exit(),
        }
    })
    .catch_unwind()
    .await
    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
    append_session_close(work, &session).await
}

/// Acquire an independent session, decode a required ordinal-0 scalar, and append close faults.
async fn run_client_scalar<T>(
    kernel: &SqlKernel,
    statement: impl FnOnce() -> Result<SqlStatement, SqlError> + Send,
    cancellation: &effect::Cancellation,
) -> Exit<T, SqlError>
where
    T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
{
    let session = match kernel.session().await {
        Ok(session) => session,
        Err(error) => return error.into_exit(),
    };
    let work = AssertUnwindSafe(async {
        if cancellation.is_requested() {
            return Exit::Interrupted;
        }
        let statement = match statement() {
            Ok(statement) => statement,
            Err(error) => return error.into_exit(),
        };
        match session.first(statement).await {
            Ok(None) if cancellation.is_requested() => Exit::Interrupted,
            Ok(None) => Exit::Fail(SqlError::RowAbsent),
            Ok(Some(row)) => decode_scalar_row(&row, cancellation),
            Err(error) => error.into_exit(),
        }
    })
    .catch_unwind()
    .await
    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
    append_session_close(work, &session).await
}

/// Decode a required native scalar at ordinal 0 while honoring cooperative cancellation boundaries.
fn decode_scalar_row<T>(
    row: &sqlx::TursoRow,
    cancellation: &effect::Cancellation,
) -> Exit<T, SqlError>
where
    T: Type<Turso> + for<'a> Decode<'a, Turso>,
{
    if cancellation.is_requested() {
        return Exit::Interrupted;
    }
    match row.try_get::<T, _>(0) {
        Ok(_) if cancellation.is_requested() => Exit::Interrupted,
        Ok(value) => Exit::Success(value),
        Err(source) => Exit::Fail(SqlError::Decode(crate::RowError::Native {
            column: crate::ColumnKey::Ordinal(0),
            source,
        })),
    }
}

/// Run a lifetime-bound native callback on a scoped session or transaction frame.
fn session_native<A: Send + 'static, R: Send + Sync + 'static>(
    session: NativeSession,
    body: impl for<'a> Fn(&'a mut sqlx::TursoConnection) -> crate::NativeFuture<'a, A>
    + Send
    + Sync
    + 'static,
) -> Effect<A, SqlError, R> {
    let body = Arc::new(body);
    effect_future! {
        exit_with_context; body: move |_, context| {
            let session = session.try_clone_prepared();
            let body = body.clone();
            async move {
                let cancellation = match context.cancellation() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                let session = match session {
                    Ok(session) => session,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                match sql! { session_native; session: session, body: |connection| body(connection), }.await {
                    Ok(value) => Exit::Success(value),
                    Err(error) => error.into_exit(),
                }
            }
        },
    }
}

/// Read one required native scalar on a scoped frame without nested `bind` or `RowDecoder` hops.
fn session_scalar<M, T, R>(
    session: NativeSession,
    statement: impl StatementSource<M>,
) -> Effect<T, SqlError, R>
where
    T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
    R: Send + Sync + 'static,
{
    let statement = Arc::new(statement.into_factory());
    effect_future! {
        exit_with_context; body: move |_, context| {
            let session = session.try_clone_prepared();
            let statement = statement.clone();
            async move {
                let cancellation = match context.cancellation() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                let session = match session {
                    Ok(session) => session,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let statement = match statement() {
                    Ok(statement) => statement,
                    Err(error) => return error.into_exit(),
                };
                match session.first(statement).await {
                    Ok(None) if cancellation.is_requested() => Exit::Interrupted,
                    Ok(None) => Exit::Fail(SqlError::RowAbsent),
                    Ok(Some(row)) => decode_scalar_row(&row, cancellation),
                    Err(error) => error.into_exit(),
                }
            }
        },
    }
}

/// Read one optional native row on a scoped frame while preserving original validation context.
fn session_first<M, A: Send + 'static, R: Send + Sync + 'static>(
    session: NativeSession,
    statement: impl StatementSource<M>,
    decoder: RowDecoder<A, R>,
) -> Effect<Option<A>, SqlError, R> {
    let statement = Arc::new(statement.into_factory());
    effect_future! {
        exit_with_context; body: move |env, context| {
        let session = session.try_clone_prepared();
        let statement = statement.clone();
        let decoder = decoder.try_clone();
        async move {
                let cancellation = match context.cancellation() { Ok(cancellation) => cancellation, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let decoder = match decoder { Ok(decoder) => decoder, Err(error) => return Exit::Fail(SqlError::Memory(error)), };
            let session = match session {
                Ok(session) => session,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let statement = match statement() {
                Ok(statement) => statement,
                Err(error) => return error.into_exit(),
            };
            match session.first(statement).await {
                Ok(None) if cancellation.is_requested() => Exit::Interrupted,
                Ok(None) => Exit::Success(None),
                Ok(Some(row)) => match decoder
                        .decode(row, env, context)
                        .await
                        .map_error(SqlError::Decode)
                        .into_failure() {
                    Ok(value) => Exit::Success(Some(value)),
                    Err(exit) => exit,
                },
                Err(error) => error.into_exit(),
            }
        }
    }, }
}
/// Acquire only a cursor for a retained frame; core Stream cleanup releases it before parent settlement.
fn session_fold<M, A, S, R>(
    storage: &effect::EffectConstruction<R, SqlError>,
    execution: &effect::PreparedScopedExecution<SqlError>,
    session: NativeSession,
    statement: impl StatementSource<M>,
    decoder: RowDecoder<A, R>,
    initial: impl Fn() -> S + Send + Sync + 'static,
    step: impl Fn(S, A) -> Effect<S, SqlError, R> + Send + Sync + 'static,
) -> Effect<S, SqlError, R>
where
    A: Send + 'static,
    S: Send + 'static,
    R: Send + Sync + 'static,
{
    let (selected, statement) = match storage.try_clone().and_then(|selected| {
        storage
            .capture(statement.into_factory())
            .map(|statement| (selected, statement))
    }) {
        Ok(owners) => owners,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let acquire = effect_future! {
        exit_with_context; storage: storage, body: move |_, context| {
        let session = session.try_clone_prepared();
        let owners = selected.try_clone().and_then(|selected| {
            statement.try_clone().map(|statement| (selected, statement))
        });
        async move {
                let cancellation = match context.cancellation() { Ok(cancellation) => cancellation, Err(error) => return Exit::Fail(SqlError::Memory(error)) };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let (session, selected, statement) = match (session, owners) {
                (Ok(session), Ok((selected, statement))) => (session, selected, statement),
                (Err(error), _) | (_, Err(error)) => return Exit::Fail(SqlError::Memory(error)),
            };
            let cursor = match selected.capture(tokio::sync::Mutex::new(None)) {
                Ok(cursor) => cursor,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let statement = match statement.value()() {
                Ok(statement) => statement,
                Err(error) => return error.into_exit(),
            };
            match session.cursor(statement).await {
                Ok(native) => {
                    *cursor.value().lock().await = Some(native);
                    Exit::Success(CursorOwner { cursor, session, close_session: false })
                }
                Err(error) => error.into_exit(),
            }
        }
    }, };
    fold_from_cursor(storage, execution, acquire, decoder, initial, step)
}
/// Assemble a typed atomic batch using the selected recipe frames and early native checkout policy.
fn batch_rows_atomic_selected_in<A: Send + 'static, R: Send + Sync + 'static>(
    kernel: SqlKernel,
    recipes: &FramePool<'static>,
    batch: PreparedSqlBatch,
    decoder: RowDecoder<A, R>,
    rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
) -> Effect<PreparedSqlRows<PreparedSqlBatchItem<A>>, SqlError, R> {
    let selected = kernel.early_checkout_configured();
    let batch = match AtomicBatchInput::new(batch, selected.then_some(recipes)) {
        Ok(batch) => batch,
        Err(error) => {
            return effect_fail! { pool: recipes, error: error, on_capacity: SqlError::Memory, };
        }
    };
    let factory = move |env: Arc<R>, context: NativeContext| {
        let prepared = match context.cancellation() {
            Err(error) => Exit::Fail(SqlError::Memory(error)),
            Ok(cancellation) if cancellation.is_requested() => Exit::Interrupted,
            Ok(_) if !decoder.has_borrowed_decoder_with_env() => {
                Exit::Fail(SqlError::Decode(crate::RowError::MissingBorrowedDecoder))
            }
            Ok(_) if batch.is_selected() => match batch_needs_row(batch.get()) {
                Ok(needs_row) => Exit::Success(either::Either::Left(needs_row)),
                Err(error) => Exit::Fail(error),
            },
            Ok(_) => match prepare_batch_input_with_session(batch.get(), &rows, &kernel, None) {
                Ok(input) => Exit::Success(either::Either::Right(input)),
                Err(error) => Exit::Fail(error),
            },
        };
        let kernel = kernel.clone();
        let decoder = decoder.try_clone();
        let selected = batch.selected();
        let rows = rows.clone();
        async move {
            let prepared = match prepared.into_failure() {
                Ok(value) => value,
                Err(exit) => return exit,
            };
            let decoder = match decoder {
                Ok(decoder) => decoder,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let selected = match selected {
                Ok(value) => value,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let (connection, prepared) = match (selected, prepared) {
                (Some(batch), either::Either::Left(needs_row)) => {
                    let connection = match acquire_prepared_connection_in(&kernel, &context).await {
                        Ok(value) => value,
                        Err(exit) => return exit,
                    };
                    let prepared = match prepare_batch_input_with_session(
                        batch.value(),
                        &rows,
                        &kernel,
                        Some(needs_row),
                    ) {
                        Ok(value) => value,
                        Err(error) => return error.into_exit(),
                    };
                    (connection, prepared)
                }
                (None, either::Either::Right(prepared)) => (None, prepared),
                (Some(_), either::Either::Right(_)) | (None, either::Either::Left(_)) => {
                    return Exit::Fail(SqlError::Memory(
                        effect::memory::MemoryError::InvalidLayout,
                    ));
                }
            };
            let (batch, rows, reservation, first, cleanup) = prepared;
            let destination = BatchRowsDestination { rows, decoder };
            run_batch_transaction(
                kernel,
                connection,
                (batch, destination, reservation, first, cleanup),
                env,
                context,
            )
            .await
        }
    };
    if selected {
        contextual_sql_in(recipes, factory, None).0
    } else {
        contextual_sql(factory, false).0
    }
}

/// Assemble an atomic byte batch using selected backing for the recipe and its destination.
fn batch_bytes_atomic_selected_in<R: Send + Sync + 'static>(
    kernel: SqlKernel,
    recipes: &FramePool<'static>,
    batch: PreparedSqlBatch,
    column: crate::ColumnKey,
    kind: PreparedSqlBytesKind,
    rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>>,
    buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
) -> Effect<PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>, SqlError, R>
{
    let selected = kernel.early_checkout_configured();
    let batch = match AtomicBatchInput::new(batch, selected.then_some(recipes)) {
        Ok(batch) => batch,
        Err(error) => {
            return effect_fail! { pool: recipes, error: error, on_capacity: SqlError::Memory, };
        }
    };
    let factory = move |env: Arc<R>, context: NativeContext| {
        let prepared = match context.cancellation() {
            Err(error) => Exit::Fail(SqlError::Memory(error)),
            Ok(cancellation) if cancellation.is_requested() => Exit::Interrupted,
            Ok(_) if batch.is_selected() => match batch_needs_row(batch.get()) {
                Ok(needs_row) => Exit::Success(either::Either::Left(needs_row)),
                Err(error) => Exit::Fail(error),
            },
            Ok(_) => match column.try_clone() {
                Err(error) => Exit::Fail(SqlError::Memory(error)),
                Ok(column) => match BatchBytesDestination::reserve(&rows, &buffers, column, kind) {
                    Err(error) => Exit::Fail(SqlError::Memory(error)),
                    Ok(destination) => {
                        match finish_bytes_batch_admission(batch.get(), &kernel, destination, None)
                            .into_failure()
                        {
                            Ok(prepared) => Exit::Success(either::Either::Right(prepared)),
                            Err(exit) => exit,
                        }
                    }
                },
            },
        };
        let kernel = kernel.clone();
        let selected = batch.selected();
        let rows = rows.clone();
        let buffers = buffers.clone();
        let column = column.try_clone();
        async move {
            let column = match column {
                Ok(column) => column,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let prepared = match prepared.into_failure() {
                Ok(value) => value,
                Err(exit) => return exit,
            };
            let selected = match selected {
                Ok(value) => value,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let (connection, prepared) = match (selected, prepared) {
                (Some(batch), either::Either::Left(needs_row)) => {
                    let connection = match acquire_prepared_connection_in(&kernel, &context).await {
                        Ok(value) => value,
                        Err(exit) => return exit,
                    };
                    let destination =
                        match BatchBytesDestination::reserve(&rows, &buffers, column, kind) {
                            Ok(destination) => destination,
                            Err(error) => return Exit::Fail(SqlError::Memory(error)),
                        };
                    let prepared = match finish_bytes_batch_admission(
                        batch.value(),
                        &kernel,
                        destination,
                        Some(needs_row),
                    )
                    .into_failure()
                    {
                        Ok(value) => value,
                        Err(exit) => return exit,
                    };
                    (connection, prepared)
                }
                (None, either::Either::Right(prepared)) => (None, prepared),
                (Some(_), either::Either::Right(_)) | (None, either::Either::Left(_)) => {
                    return Exit::Fail(SqlError::Memory(
                        effect::memory::MemoryError::InvalidLayout,
                    ));
                }
            };
            run_batch_transaction(kernel, connection, prepared, env, context).await
        }
    };
    if selected {
        contextual_sql_in(recipes, factory, None).0
    } else {
        contextual_sql(factory, false).0
    }
}

/// Close the taken cursor when present, preserving its typed close failure.
async fn close_optional_cursor(cursor: Option<crate::NativeCursor>) -> Exit<(), SqlError> {
    match cursor {
        Some(cursor) => match cursor.close().await {
            Ok(()) => Exit::Success(()),
            Err(error) => Exit::Fail(error),
        },
        None => Exit::Success(()),
    }
}

/// Keep the prepared session reservation alive while admitting the savepoint body without opening the session.
fn admit_savepoint_session<T>(
    session: Option<NativeSession>,
    ordinary: &NativeSession,
    admit: impl FnOnce(&NativeSession) -> Result<T, SqlError>,
) -> Exit<(Option<NativeSession>, T), SqlError> {
    match admit(session.as_ref().unwrap_or(ordinary)) {
        Ok(prepared) => Exit::Success((session, prepared)),
        Err(error) => Exit::Fail(error),
    }
}

/// Collect an owned cursor's native result boundaries and close it before returning the outcome.
async fn collect_batch_cursor(
    mut cursor: crate::NativeCursor,
    cancellation: &effect::Cancellation,
) -> Exit<BatchResult, SqlError> {
    let mut items = Ok(Vec::new());
    loop {
        if cancellation.is_requested() {
            let cleanup = cursor.close().await;
            return append_cleanup(Exit::Interrupted, cleanup);
        }
        match cursor.next_item().await {
            Ok(Some(item)) => {
                if let Ok(buffer) = &mut items {
                    if buffer.try_reserve(1).is_ok() {
                        buffer.push(item);
                    } else {
                        items = Err(effect::memory::MemoryError::CollectionReservationFailed);
                    }
                }
            }
            Ok(None) => break,
            Err(error) => {
                return append_cleanup(error.into_exit(), cursor.close().await);
            }
        }
    }
    if let Err(error) = cursor.close().await {
        return error.into_exit();
    }
    match items {
        Ok(items) => Exit::Success(BatchResult { items }),
        Err(error) => Exit::Fail(SqlError::Memory(error)),
    }
}

/// Execute ordered statements sequentially on an active session with cancellation between steps.
async fn run_session_batch(
    session: &NativeSession,
    statements: impl FnOnce() -> Result<Vec<SqlStatement>, SqlError> + Send,
    cancellation: &effect::Cancellation,
) -> Exit<Vec<BatchResult>, SqlError> {
    if cancellation.is_requested() {
        return Exit::Interrupted;
    }
    let statements = match statements() {
        Ok(statements) => statements,
        Err(error) => return error.into_exit(),
    };
    let mut results = Vec::new();
    if results.try_reserve_exact(statements.len()).is_err() {
        return Exit::Fail(SqlError::Memory(
            effect::memory::MemoryError::CollectionReservationFailed,
        ));
    }
    for statement in statements {
        if cancellation.is_requested() {
            return Exit::Interrupted;
        }
        let cursor = match session.cursor(statement).await {
            Ok(cursor) => cursor,
            Err(error) => return error.into_exit(),
        };
        match collect_batch_cursor(cursor, cancellation)
            .await
            .into_failure()
        {
            Ok(result) => results.push(result),
            Err(exit) => return exit,
        }
    }
    Exit::Success(results)
}

/// Execute ordered batch items without another lease and with cancellation between native result steps.
fn session_batch<R: Send + Sync + 'static>(
    session: NativeSession,
    statements: impl Fn() -> Result<Vec<SqlStatement>, SqlError> + Send + Sync + 'static,
) -> Effect<Vec<BatchResult>, SqlError, R> {
    let statements = Arc::new(statements);
    effect_future! {
        exit_with_context; body: move |_, context| {
            let session = session.try_clone_prepared();
            let statements = statements.clone();
            async move {
                let cancellation = match context.cancellation() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                let session = match session {
                    Ok(session) => session,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                run_session_batch(&session, statements.as_ref(), cancellation).await
            }
        },
    }
}

#[cfg(test)]
/// Exercise transfer, abandonment and admission ordering for retained statement factories.
mod owned_statement_factory_tests {
    use super::*;
    use crate::row;

    #[test]
    /// Verify that selected atomic batches retain their caller frame until the last alias is released.
    fn selected_atomic_batch_shares_the_caller_frame_until_its_last_alias()
    -> Result<(), crate::PreparedSqlStatementError> {
        use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
        let region = RegionId(0);
        let capacity = Bytes::new(32 * 1024);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .prepare()?;
        let frames = memory.frames(
            region,
            1,
            std::alloc::Layout::new::<Mutex<Option<PreparedSqlBatch>>>(),
        )?;
        let batches = sql! {
            prepared_batch_pool;
            memory: memory,
            region: region,
            capacity: crate::PreparedSqlBatchCapacity { batches: 2, statements_per_batch: 1 },
        }?;
        let _memory = memory.seal();
        let batch = sql! { prepared_batch; pool: batches, }?;
        let rejected = sql! { prepared_batch; pool: batches, }?;

        let (result, allocations) = crate::row::carrier_tests::counted(|| {
            let input = AtomicBatchInput::new(batch, Some(&frames))?;
            let alias = input.selected()?.ok_or(MemoryError::Closed)?;
            assert!(matches!(
                AtomicBatchInput::new(rejected, Some(&frames)),
                Err(MemoryError::NoSlot)
            ));
            drop(input);
            assert_eq!(frames.active(), 1);
            drop(alias);
            Ok::<_, MemoryError>(())
        });
        result?;
        assert_eq!(allocations, 0);
        assert_eq!(frames.active(), 0);
        let _first = sql! { prepared_batch; pool: batches, }?;
        let _second = sql! { prepared_batch; pool: batches, }?;
        Ok(())
    }

    #[tokio::test]
    /// Verify that constructing or abandoning a client command leaves the provider and factory untouched.
    async fn normal_client_execute_construction_and_abandonment_are_cold_and_inert()
    -> Result<(), SqlError> {
        use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
        use std::sync::atomic::{AtomicUsize, Ordering};
        let region = RegionId(0);
        let bytes = Bytes::new(1024 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )
        .and_then(|plan| plan.metadata(region))
        .and_then(|plan| plan.prepare())
        .map_err(SqlError::Memory)?;
        let layout = std::alloc::Layout::from_size_align(4096, 8)
            .map_err(|_| SqlError::Memory(MemoryError::InvalidLayout))?;
        let recipes = memory.frames(region, 2, layout).map_err(SqlError::Memory)?;
        let native =
            sqlx::TursoPoolOptions::new().connect_lazy_with(sqlx::TursoConnectOptions::new());
        let client = SqlClient::new(native, recipes);
        let calls = Arc::new(AtomicUsize::new(0));
        let selected = calls.clone();
        let (_, allocations) = crate::row::carrier_tests::counted(|| {
            let program: Effect<u64, SqlError, ()> = sql! {execute;client:client,statement:move || {
                selected.fetch_add(1,Ordering::SeqCst);
                sql!{text:"SELECT 1",}
            },};
            drop(program);
        });
        assert_eq!(allocations, 0);
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert_eq!(client.recipes.active(), 0);
        // Occupy one of the two physical cells: the factory recipe can be
        // retained, but the outer execute recipe cannot be admitted. No native
        // session or factory may be invoked by this construction refusal.
        let held = client.recipes.reserve::<u8>().map_err(SqlError::Memory)?;
        let selected = calls.clone();
        let (program, allocations) = crate::row::carrier_tests::counted(|| {
            let program: Effect<u64, SqlError, ()> = sql! {execute;client:client,statement:move || {
                selected.fetch_add(1,Ordering::SeqCst);
                sql!{text:"SELECT 1",}
            },};
            program
        });
        assert_eq!(allocations, 0);
        assert!(matches!(
            program.run(Arc::new(())).await,
            Exit::Fail(SqlError::Memory(MemoryError::NoSlot))
        ));
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        drop(held);
        assert_eq!(client.recipes.active(), 0);
        // This noncapturing caller decoder is an inline function pointer. Its
        // construction is separate from the operation-wrapper measurement.
        let decoder: RowDecoder<(), ()> = row! {project:|_|Ok::<(),crate::RowError>(()),};
        let selected = calls.clone();
        let (_, allocations) = crate::row::carrier_tests::counted(|| {
            let program: Effect<Option<()>, SqlError, ()> = sql! {first;client:client,
                statement:move || {selected.fetch_add(1,Ordering::SeqCst);sql!{text:"SELECT 1",}},
                decoder:decoder,
            };
            drop(program);
        });
        assert_eq!(allocations, 0);
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert_eq!(client.recipes.active(), 0);
        let decoder: RowDecoder<(), ()> = row! {project:|_|Ok::<(),crate::RowError>(()),};
        let held = client.recipes.reserve::<u8>().map_err(SqlError::Memory)?;
        let selected = calls.clone();
        let (program, allocations) = crate::row::carrier_tests::counted(|| {
            let program: Effect<Option<()>, SqlError, ()> = sql! {first;client:client,
                statement:move || {selected.fetch_add(1,Ordering::SeqCst);sql!{text:"SELECT 1",}},
                decoder:decoder,
            };
            program
        });
        assert_eq!(allocations, 0);
        assert!(matches!(
            program.run(Arc::new(())).await,
            Exit::Fail(SqlError::Memory(MemoryError::NoSlot))
        ));
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert_eq!(
            client.kernel.pool().size(),
            0,
            "refused operations must not open a native connection"
        );
        drop(held);
        assert_eq!(client.recipes.active(), 0);

        let cleanup = effect::PreparedCleanupConfig::new(
            effect::PreparedCleanupPool::<SqlError>::prepare(&memory, region, 2, 4)
                .map_err(SqlError::Memory)?,
            memory
                .frames(
                    region,
                    4,
                    effect::PreparedCleanupPool::<SqlError>::frame_layout(),
                )
                .map_err(SqlError::Memory)?,
        );
        let panics = effect::PreparedPanicPool::prepare(
            &memory,
            region,
            effect::PreparedPanicConfig {
                slots: 7,
                bytes_per_message: Bytes::new(128),
                overflow: effect::PanicMessageOverflow::Utf8Prefix,
            },
        )
        .map_err(SqlError::Memory)?;
        let query_memory = crate::PreparedSqlQueryMemory::<()>::prepare(
            &memory,
            region,
            crate::PreparedSqlQueryCapacity {
                runs: 1,
                native_rows: 1,
                decoded_rows: 1,
            },
            &panics,
            &cleanup,
        )
        .map_err(SqlError::Memory)?;
        let decoder: RowDecoder<(), ()> = row! {project:|_|Ok::<(),crate::RowError>(()),};
        let selected = calls.clone();
        let (_, allocations) = crate::row::carrier_tests::counted(|| {
            let program: Effect<crate::PreparedSqlQueryRows<()>, SqlError, ()> = sql! {query;client:client,
                memory:&query_memory,statement:move||{selected.fetch_add(1,Ordering::SeqCst);sql!{text:"SELECT 1",}},decoder:decoder,
            };
            drop(program);
        });
        assert_eq!(allocations, 0);
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert_eq!(client.recipes.active(), 0);
        let held = client.recipes.reserve::<u8>().map_err(SqlError::Memory)?;
        let decoder: RowDecoder<(), ()> = row! {project:|_|Ok::<(),crate::RowError>(()),};
        let selected = calls.clone();
        let (program, allocations) = crate::row::carrier_tests::counted(|| {
            let program: Effect<crate::PreparedSqlQueryRows<()>, SqlError, ()> = sql! {query;client:client,
                memory:&query_memory,statement:move||{selected.fetch_add(1,Ordering::SeqCst);sql!{text:"SELECT 1",}},decoder:decoder,
            };
            program
        });
        assert_eq!(allocations, 0);
        assert!(matches!(
            program.run(Arc::new(())).await,
            Exit::Fail(SqlError::Memory(MemoryError::NoSlot))
        ));
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert_eq!(client.kernel.pool().size(), 0);
        drop(held);
        assert_eq!(client.recipes.active(), 0);

        Ok(())
    }
    #[tokio::test]
    /// Verify construction refusal precedes factory invocation and that lease queries retain transaction visibility.
    async fn service_construction_refuses_before_factory_and_lease_queries_keep_transaction_visibility()
    -> Result<(), SqlError> {
        use effect::memory::{Bytes, MemoryPlan, Partition, RegionId, RunFrames};
        use std::sync::atomic::{AtomicUsize, Ordering};
        /// Fixture environment supplying the configured SQL client service.
        struct Environment {
            /// SQL client capability retained by the scoped operation.
            client: SqlClient,
        }
        impl HasSqlClient for Environment {
            /// Borrow the configured client for the scoped lease operation.
            fn sql_client(&self) -> &SqlClient {
                &self.client
            }
        }
        let region = RegionId(0);
        let bytes = Bytes::new(1024 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )
        .and_then(|plan| plan.metadata(region))
        .and_then(|plan| plan.alignment(64))
        .and_then(|plan| plan.prepare())
        .map_err(SqlError::Memory)?;
        let layout = std::alloc::Layout::from_size_align(8192, 64)
            .map_err(|_| SqlError::Memory(MemoryError::InvalidLayout))?;
        let recipes = memory.frames(region, 8, layout).map_err(SqlError::Memory)?;
        let storage = effect! {construction;pool:&recipes,on_capacity:SqlError::Memory,}
            .map_err(SqlError::Memory)?;
        let frames = RunFrames::new(
            memory
                .frames(region, 32, layout)
                .map_err(SqlError::Memory)?,
            memory.frames(region, 8, layout).map_err(SqlError::Memory)?,
        )
        .and_then(|frames| frames.with_cancellation(&memory, region, 4, 4))
        .map_err(SqlError::Memory)?;
        let cleanup = effect::PreparedCleanupConfig::new(
            effect::PreparedCleanupPool::<SqlError>::prepare(&memory, region, 2, 4)
                .map_err(SqlError::Memory)?,
            memory
                .frames(
                    region,
                    4,
                    effect::PreparedCleanupPool::<SqlError>::frame_layout(),
                )
                .map_err(SqlError::Memory)?,
        );
        let panics = effect::PreparedPanicPool::prepare(
            &memory,
            region,
            effect::PreparedPanicConfig {
                slots: 7,
                bytes_per_message: Bytes::new(128),
                overflow: effect::PanicMessageOverflow::Utf8Prefix,
            },
        )
        .map_err(SqlError::Memory)?;
        let query_memory = crate::PreparedSqlQueryMemory::<()>::prepare(
            &memory,
            region,
            crate::PreparedSqlQueryCapacity {
                runs: 1,
                native_rows: 2,
                decoded_rows: 2,
            },
            &panics,
            &cleanup,
        )
        .map_err(SqlError::Memory)?;
        let pool = sqlx::TursoPoolOptions::new()
            .max_connections(1)
            .connect_with(sqlx::TursoConnectOptions::new())
            .await?;
        let env = Arc::new(Environment {
            client: SqlClient::new(pool.clone(), recipes.try_clone().map_err(SqlError::Memory)?),
        });
        let calls = Arc::new(AtomicUsize::new(0));
        let (positive, allocations) =
            crate::row::carrier_tests::counted(|| std::hint::black_box(Arc::new(17_u64)));
        assert!(allocations > 0);
        drop(positive);
        let selected = calls.clone();
        let decoder: RowDecoder<(), Environment> = row! {project:|_|Ok::<(),crate::RowError>(()),};
        let (program, allocations) = crate::row::carrier_tests::counted(|| {
            sql! {query;storage:&storage,memory:&query_memory,
            statement:move||{selected.fetch_add(1,Ordering::SeqCst);sql!{text:"SELECT 1",}},decoder:decoder,}
        });
        assert_eq!(allocations, 0);
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        drop(program);
        let mut held = Vec::new();
        while let Ok(slot) = recipes.reserve::<u8>() {
            held.push(slot);
        }
        let selected = calls.clone();
        let decoder: RowDecoder<(), Environment> = row! {project:|_|Ok::<(),crate::RowError>(()),};
        let (refused, allocations) = crate::row::carrier_tests::counted(|| {
            sql! {query;storage:&storage,memory:&query_memory,
            statement:move||{selected.fetch_add(1,Ordering::SeqCst);sql!{text:"SELECT 1",}},decoder:decoder,}
        });
        assert_eq!(allocations, 0);
        assert!(matches!(
            refused
                .run_with_frames(env.clone(), frames.try_clone().map_err(SqlError::Memory)?)
                .await,
            Exit::Fail(SqlError::Memory(MemoryError::NoSlot))
        ));
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        drop(held);
        drop(refused);
        let selected = calls.clone();
        let decoder: RowDecoder<(), Environment> = row! {project:|_|Ok::<(),crate::RowError>(()),};
        let service_query = sql! {query;storage:&storage,memory:&query_memory,
        statement:move||{selected.fetch_add(1,Ordering::SeqCst);sql!{text:"SELECT 1",}},decoder:decoder,};
        match service_query
            .run_with_frames(env.clone(), frames.try_clone().map_err(SqlError::Memory)?)
            .await
        {
            Exit::Success(rows) => assert_eq!(rows.len(), 1),
            other => {
                return Err(SqlError::NativeInvocation(Box::new(
                    other.into_failure::<()>().err().ok_or(SqlError::Consumed)?,
                )));
            }
        }
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        drop(service_query);
        let root = env.client.kernel.session().await?;
        root.execute(sql! {text:"CREATE TABLE lease_write(value INTEGER)",}?)
            .await?;
        let native_tx = root.begin().await?;
        native_tx
            .execute(sql! {text:"INSERT INTO lease_write VALUES (7)",}?)
            .await?;
        let transaction = SqlTransaction {
            session: native_tx.try_clone_prepared().map_err(SqlError::Memory)?,
        };
        let session = SqlSession {
            session: native_tx.try_clone_prepared().map_err(SqlError::Memory)?,
        };
        let decoder: RowDecoder<(), Environment> = row! {project:|_|Ok::<(),crate::RowError>(()),};
        let transaction_query = sql! {query;client:transaction,storage:&storage,memory:&query_memory,statement:||sql!{text:"SELECT value FROM lease_write",},decoder:decoder,};
        match transaction_query
            .run_with_frames(env.clone(), frames.try_clone().map_err(SqlError::Memory)?)
            .await
        {
            Exit::Success(rows) => assert_eq!(rows.len(), 1),
            other => {
                return Err(SqlError::NativeInvocation(Box::new(
                    other.into_failure::<()>().err().ok_or(SqlError::Consumed)?,
                )));
            }
        }
        drop(transaction_query);
        let decoder: RowDecoder<(), Environment> = row! {project:|_|Ok::<(),crate::RowError>(()),};
        let session_query = sql! {query;client:session,storage:&storage,memory:&query_memory,statement:||sql!{text:"SELECT value FROM lease_write",},decoder:decoder,};
        match session_query
            .run_with_frames(env.clone(), frames.try_clone().map_err(SqlError::Memory)?)
            .await
        {
            Exit::Success(rows) => assert_eq!(rows.len(), 1),
            other => {
                return Err(SqlError::NativeInvocation(Box::new(
                    other.into_failure::<()>().err().ok_or(SqlError::Consumed)?,
                )));
            }
        }
        drop(session_query);
        native_tx.rollback().await?;
        root.close().await?;
        let (count,): (i64,) = sqlx::query_as("SELECT count(*) FROM lease_write")
            .fetch_one(&pool)
            .await?;
        assert_eq!(count, 0);
        pool.close().await;
        Ok(())
    }
    #[test]
    /// Verify that an owned statement transfers exactly once without allocating global control storage.
    fn cold_owned_statement_factory_transfers_once_without_global_control_allocation()
    -> Result<(), SqlError> {
        let statement = sql! {text:"SELECT 1",}?;
        let ((factory, first), allocations) = crate::row::carrier_tests::counted(|| {
            let factory = statement.into_factory();
            let first = factory();
            (factory, first)
        });
        assert_eq!(allocations, 0);
        assert_eq!(first?.sql(), "SELECT 1");
        let (again, allocations) = crate::row::carrier_tests::counted(factory);
        assert_eq!(allocations, 0);
        assert!(matches!(again, Err(SqlError::Consumed)));
        Ok(())
    }
    #[test]
    /// Verify that a cold owned error preserves its original diagnostic and rejects repeated consumption.
    fn cold_owned_error_factory_preserves_original_error_and_consumption() {
        let source: Result<SqlStatement, SqlError> =
            Err(SqlError::Configuration("original inert validation".into()));
        let ((factory, first), allocations) = crate::row::carrier_tests::counted(|| {
            let factory = source.into_factory();
            let first = factory();
            (factory, first)
        });
        assert_eq!(allocations, 0);
        assert!(
            matches!(first,Err(SqlError::Configuration(ref message)) if message=="original inert validation")
        );
        let (again, allocations) = crate::row::carrier_tests::counted(factory);
        assert_eq!(allocations, 0);
        assert!(matches!(again, Err(SqlError::Consumed)));
    }
}
