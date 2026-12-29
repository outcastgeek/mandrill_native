//! Lazy Effect SQL adapters over the shared native async kernel.

use crate::prepared_rows::ReservedNativeRows;
use crate::{
    NativeSession, PreparedSqlOperationDemand, PreparedSqlRecipeDemand, PreparedSqlRows,
    PreparedSqlRowsBuilder, PreparedSqlRowsPool, RowDecoder, SqlError, SqlKernel, SqlStartupError,
    SqlStatement, demand_math,
};
use crate::{PreparedSqlBatch, PreparedSqlBatchItem, PreparedSqlRowLanes};
use crate::{
    effect_fail, effect_from_result, effect_future, effect_provide_some, effect_resource, sql,
};
use effect::__private::prepared_graph::{Description, Environment, FutureContext};
use effect::memory::{
    ErasedSharedFrame, FramePool, MemoryError, MemoryPolicy, MetadataLock, SharedFrameValue,
};
use effect::{
    CleanupFailure, Defect, Effect, EffectConstruction, Exit, Finalization, NativeContext,
    PrimaryOutcome, effect,
};
use effect::{sink, stream};
use futures_util::FutureExt;
use futures_util::lock::Mutex as InputMutex;
use sqlx::{Decode, Row, Turso, TursoPool, Type};
use std::{
    alloc::Layout,
    borrow::Borrow,
    future::Future,
    panic::{AssertUnwindSafe, catch_unwind},
    sync::{Arc, Mutex},
};

/// Exact panic diagnostic slots preclaimed by a root prepared SQL transaction
/// (`cursor`, `begin`, `transition`, `close_rollback`, `close_settle`, `close_dispose`).
pub const ROOT_TRANSACTION_PANIC_SLOTS: usize = 6;

/// Exact panic diagnostic slots preclaimed by a nested prepared SQL savepoint
/// (`begin_or_body`, `cursor`, `transition`).
pub const SAVEPOINT_PANIC_SLOTS: usize = 3;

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

    /// Combine two frame demands field-wise into the smallest demand accommodating either.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if any combined layout overflows.
    pub fn union(self, other: Self) -> Result<Self, MemoryError> {
        Ok(Self {
            outer_pending: demand_math::max_layout(self.outer_pending, other.outer_pending)?,
            outer_completion: demand_math::max_layout(
                self.outer_completion,
                other.outer_completion,
            )?,
            cursor_pending: demand_math::max_layout(self.cursor_pending, other.cursor_pending)?,
            cursor_completion: demand_math::max_layout(
                self.cursor_completion,
                other.cursor_completion,
            )?,
            cursor_output: demand_math::max_layout(self.cursor_output, other.cursor_output)?,
            cursor_store: demand_math::max_layout(self.cursor_store, other.cursor_store)?,
            cursor_entry: demand_math::max_layout(self.cursor_entry, other.cursor_entry)?,
            cursor_instrumentation: effect::memory::PreparedContextualDemand {
                entry_tag: demand_math::max_layout(
                    self.cursor_instrumentation.entry_tag,
                    other.cursor_instrumentation.entry_tag,
                )?,
                restore: demand_math::max_layout(
                    self.cursor_instrumentation.restore,
                    other.cursor_instrumentation.restore,
                )?,
                invoke: demand_math::max_layout(
                    self.cursor_instrumentation.invoke,
                    other.cursor_instrumentation.invoke,
                )?,
                restore_tag: demand_math::max_layout(
                    self.cursor_instrumentation.restore_tag,
                    other.cursor_instrumentation.restore_tag,
                )?,
            },
        })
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

/// Compute the stored future layouts and use the supplied frames to retain the recipe or its admission refusal.
fn contextual_sql_in<A, R, F, P>(
    recipes: &FramePool<'static>,
    factory: F,
    refusal: Option<MemoryError>,
) -> (Effect<A, SqlError, R>, (Layout, Layout))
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

/// Compute the stored future layouts and use caller-selected `EffectConstruction` to retain the recipe or refusal.
fn contextual_sql_with_storage<A, R, F, P>(
    storage: &EffectConstruction<R, SqlError>,
    factory: F,
    refusal: Option<MemoryError>,
) -> (Effect<A, SqlError, R>, (Layout, Layout))
where
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(Arc<R>, NativeContext) -> P + Send + Sync + 'static,
    P: Future<Output = Exit<A, SqlError>> + Send + 'static,
{
    let layouts = Effect::<A, SqlError, R>::stored_exit_future_with_context_layouts(&factory);
    let program = refusal.map_or_else(
        || effect_future! { exit_with_context; storage: storage, body: factory, },
        |error| Effect::construction_refused(storage, error),
    );
    (program, layouts)
}

/// Exact upfront recipe demand (2 frames: captured payload + contextual future recipe).
fn recipe_demand_with_capture<F>(
    factory: &F,
    capture_layout: Layout,
) -> Result<PreparedSqlRecipeDemand, MemoryError> {
    let recipe_layout = demand_math::context_future_recipe_layout::<_, SqlError>(factory);
    Ok(PreparedSqlRecipeDemand::new(
        2,
        demand_math::max_layout(capture_layout, recipe_layout)?,
    ))
}

/// Exact upfront work-frame and recipe-frame demand (2 recipe frames: capture + contextual future recipe).
fn operation_demand_with_capture<A, R, F, P>(
    factory: &F,
    capture_layout: Layout,
) -> Result<PreparedSqlOperationDemand, MemoryError>
where
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(Arc<R>, NativeContext) -> P + Send + Sync + 'static,
    P: Future<Output = Exit<A, SqlError>> + Send + 'static,
{
    let (outer_pending, outer_completion) =
        Effect::<A, SqlError, R>::stored_exit_future_with_context_layouts(factory);
    let recipe = recipe_demand_with_capture(factory, capture_layout)?;
    Ok(PreparedSqlOperationDemand {
        outer_pending,
        outer_completion,
        recipe,
    })
}

/// Extract the exact `Layout` of a function's return type without calling it.
const fn layout_of_return<Arg, Out>(_: &impl FnOnce(Arg) -> Out) -> Layout {
    Layout::new::<Out>()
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

/// Erased regional capture of any `StatementSource` factory (zero global-heap `Arc`, closure-independent outer future).
struct CapturedStatementFactory {
    /// Regional frame retaining the concrete statement factory.
    owner: ErasedSharedFrame,
    /// Invoke the retained factory to construct a fresh `SqlStatement`.
    invoke: fn(&ErasedSharedFrame) -> Result<SqlStatement, SqlError>,
}

impl CapturedStatementFactory {
    /// Invoke the erased concrete statement factory stored in `owner`.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn invoke_erased<F>(owner: &ErasedSharedFrame) -> Result<SqlStatement, SqlError>
    where
        F: Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static,
    {
        let factory = owner
            .downcast_ref::<F>()
            .ok_or(SqlError::Memory(MemoryError::InvalidLayout))?;
        factory()
    }

    /// Capture a concrete statement factory inside `recipes`.
    fn capture_in_pool<M>(
        recipes: &FramePool<'static>,
        statement: impl StatementSource<M>,
    ) -> Result<Self, MemoryError> {
        let factory = statement.into_factory();
        Self::capture_factory_in_pool(recipes, factory)
    }

    /// Capture an already-lowered statement factory closure inside `recipes`.
    fn capture_factory_in_pool<F>(
        recipes: &FramePool<'static>,
        factory: F,
    ) -> Result<Self, MemoryError>
    where
        F: Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static,
    {
        let owner = reserve_sql_capture(factory, recipes)?.into_erased();
        Ok(Self {
            owner,
            invoke: Self::invoke_erased::<F>,
        })
    }

    /// Capture a concrete statement factory inside `storage`.
    fn capture<M, R>(
        storage: &EffectConstruction<R, SqlError>,
        statement: impl StatementSource<M>,
    ) -> Result<Self, MemoryError> {
        let factory = statement.into_factory();
        Self::capture_factory(storage, factory)
    }

    /// Capture an already-lowered statement factory closure inside `storage`.
    fn capture_factory<R, F>(
        storage: &EffectConstruction<R, SqlError>,
        factory: F,
    ) -> Result<Self, MemoryError>
    where
        F: Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static,
    {
        let owner = storage.capture(factory)?.into_erased();
        Ok(Self {
            owner,
            invoke: Self::invoke_erased::<F>,
        })
    }

    /// Retain another counted owner of this captured factory.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            invoke: self.invoke,
        })
    }

    /// Execute the captured factory.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn call(&self) -> Result<SqlStatement, SqlError> {
        (self.invoke)(&self.owner)
    }
}

/// Erased regional capture of a batch statement factory (zero global-heap `Arc`).
struct CapturedBatchStatements {
    /// Regional frame owning the concrete statement-vector factory.
    owner: ErasedSharedFrame,
    /// Invoke the concrete factory stored in `owner`.
    invoke: fn(&ErasedSharedFrame) -> Result<Vec<SqlStatement>, SqlError>,
}

impl CapturedBatchStatements {
    /// Invoke the erased concrete batch factory.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn invoke_erased<F>(owner: &ErasedSharedFrame) -> Result<Vec<SqlStatement>, SqlError>
    where
        F: Fn() -> Result<Vec<SqlStatement>, SqlError> + Send + Sync + 'static,
    {
        let statements = owner
            .downcast_ref::<F>()
            .ok_or(SqlError::Memory(MemoryError::InvalidLayout))?;
        statements()
    }

    /// Capture the batch statements factory in `recipes`.
    fn capture_in_pool<F>(recipes: &FramePool<'static>, statements: F) -> Result<Self, MemoryError>
    where
        F: Fn() -> Result<Vec<SqlStatement>, SqlError> + Send + Sync + 'static,
    {
        let owner = reserve_sql_capture(statements, recipes)?.into_erased();
        Ok(Self {
            owner,
            invoke: Self::invoke_erased::<F>,
        })
    }

    /// Capture the batch statements factory in `storage`.
    fn capture<R, F>(
        storage: &EffectConstruction<R, SqlError>,
        statements: F,
    ) -> Result<Self, MemoryError>
    where
        F: Fn() -> Result<Vec<SqlStatement>, SqlError> + Send + Sync + 'static,
    {
        let owner = storage.capture(statements)?.into_erased();
        Ok(Self {
            owner,
            invoke: Self::invoke_erased::<F>,
        })
    }

    /// Retain another counted owner of this batch statements capture.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            invoke: self.invoke,
        })
    }

    /// Invoke the captured batch statements factory.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn call(&self) -> Result<Vec<SqlStatement>, SqlError> {
        (self.invoke)(&self.owner)
    }
}

/// Erased function pointer invoking a captured transaction or savepoint body closure.
type TransactionBodyInvokeFn<A, R> =
    fn(&ErasedSharedFrame, SqlTransaction) -> Result<Effect<A, SqlError, R>, SqlError>;

/// Erased regional capture of a reusable transaction or savepoint body callback.
struct CapturedTransactionBody<A: Send + 'static, R: Send + Sync + 'static> {
    /// Regional frame owning the concrete body closure.
    owner: ErasedSharedFrame,
    /// Invoke the concrete closure stored in `owner`.
    invoke: TransactionBodyInvokeFn<A, R>,
}

impl<A: Send + 'static, R: Send + Sync + 'static> CapturedTransactionBody<A, R> {
    /// Invoke the erased transaction body closure.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn invoke_erased<F>(
        owner: &ErasedSharedFrame,
        tx: SqlTransaction,
    ) -> Result<Effect<A, SqlError, R>, SqlError>
    where
        F: Fn(SqlTransaction) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    {
        let body = owner
            .downcast_ref::<F>()
            .ok_or(SqlError::Memory(MemoryError::InvalidLayout))?;
        Ok(body(tx))
    }

    /// Capture the transaction body in `recipes`.
    fn capture_in_pool<F>(recipes: &FramePool<'static>, body: F) -> Result<Self, MemoryError>
    where
        F: Fn(SqlTransaction) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    {
        let owner = reserve_sql_capture(body, recipes)?.into_erased();
        Ok(Self {
            owner,
            invoke: Self::invoke_erased::<F>,
        })
    }

    /// Capture the savepoint body in `storage`.
    fn capture<F>(storage: &EffectConstruction<R, SqlError>, body: F) -> Result<Self, MemoryError>
    where
        F: Fn(SqlTransaction) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    {
        let owner = storage.capture(body)?.into_erased();
        Ok(Self {
            owner,
            invoke: Self::invoke_erased::<F>,
        })
    }

    /// Retain another owner of this captured body.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            invoke: self.invoke,
        })
    }

    /// Invoke the captured body for `tx`.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn call(&self, tx: SqlTransaction) -> Result<Effect<A, SqlError, R>, SqlError> {
        (self.invoke)(&self.owner, tx)
    }
}

/// One-shot transfer state for `transaction_once` and `savepoint_once`.
struct OnceSlot<F> {
    /// Whether an execution has already claimed ownership of `body`.
    claimed: bool,
    /// Pending one-shot callback moved out when invoked.
    body: Option<F>,
}

/// Erased regional capture of a one-shot transaction or savepoint body callback.
struct CapturedTransactionOnceBody<A: Send + 'static, R: Send + Sync + 'static> {
    /// Regional frame owning `Mutex<OnceSlot<F>>`.
    owner: ErasedSharedFrame,
    /// Check without blocking whether the slot is already claimed or consumed.
    is_consumed_prepared: fn(&ErasedSharedFrame) -> Result<bool, MemoryError>,
    /// Claim one-shot ownership before transaction/savepoint begin; returns `Ok(false)` if already consumed.
    claim: fn(&ErasedSharedFrame, bool) -> Result<bool, MemoryError>,
    /// Take and invoke the claimed callback after releasing the slot lock.
    invoke_claimed: TransactionBodyInvokeFn<A, R>,
}

impl<A: Send + 'static, R: Send + Sync + 'static> CapturedTransactionOnceBody<A, R> {
    /// Exact regional capture layout for a one-shot body closure `F`.
    const fn capture_layout<F>() -> Layout {
        Layout::new::<Mutex<OnceSlot<F>>>()
    }

    /// Non-blocking consumption check for prepared checkout/savepoint admission.
    fn is_consumed_prepared_erased<F: Send + 'static>(
        owner: &ErasedSharedFrame,
    ) -> Result<bool, MemoryError> {
        let slot = owner
            .downcast_ref::<Mutex<OnceSlot<F>>>()
            .ok_or(MemoryError::InvalidLayout)?;
        let guard = crate::try_prepared_lock(slot)?;
        Ok(guard.claimed || guard.body.is_none())
    }

    /// Claim exclusive one-shot execution ownership before entering native transaction begin.
    fn claim_erased<F: Send + 'static>(
        owner: &ErasedSharedFrame,
        prepared: bool,
    ) -> Result<bool, MemoryError> {
        let slot = owner
            .downcast_ref::<Mutex<OnceSlot<F>>>()
            .ok_or(MemoryError::InvalidLayout)?;
        let mut guard = if prepared {
            crate::try_prepared_lock(slot)?
        } else {
            match slot.lock() {
                Ok(guard) => guard,
                Err(error) => error.into_inner(),
            }
        };
        let available = !(guard.claimed || guard.body.is_none());
        if available {
            guard.claimed = true;
        }
        drop(guard);
        Ok(available)
    }

    /// Move out the claimed closure outside the lock and invoke it for `tx`.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn invoke_claimed_erased<F>(
        owner: &ErasedSharedFrame,
        tx: SqlTransaction,
    ) -> Result<Effect<A, SqlError, R>, SqlError>
    where
        F: FnOnce(SqlTransaction) -> Effect<A, SqlError, R> + Send + 'static,
    {
        let slot = owner
            .downcast_ref::<Mutex<OnceSlot<F>>>()
            .ok_or(SqlError::Memory(MemoryError::InvalidLayout))?;
        let body = {
            let mut guard = match slot.lock() {
                Ok(guard) => guard,
                Err(error) => error.into_inner(),
            };
            guard.body.take()
        };
        let body = body.ok_or(SqlError::Consumed)?;
        Ok(body(tx))
    }

    /// Capture a one-shot transaction body in `recipes`.
    fn capture_in_pool<F>(recipes: &FramePool<'static>, body: F) -> Result<Self, MemoryError>
    where
        F: FnOnce(SqlTransaction) -> Effect<A, SqlError, R> + Send + 'static,
    {
        let owner = reserve_sql_capture(
            Mutex::new(OnceSlot {
                claimed: false,
                body: Some(body),
            }),
            recipes,
        )?
        .into_erased();
        Ok(Self {
            owner,
            is_consumed_prepared: Self::is_consumed_prepared_erased::<F>,
            claim: Self::claim_erased::<F>,
            invoke_claimed: Self::invoke_claimed_erased::<F>,
        })
    }

    /// Capture a one-shot savepoint body in `storage`.
    fn capture<F>(storage: &EffectConstruction<R, SqlError>, body: F) -> Result<Self, MemoryError>
    where
        F: FnOnce(SqlTransaction) -> Effect<A, SqlError, R> + Send + 'static,
    {
        let owner = storage
            .capture(Mutex::new(OnceSlot {
                claimed: false,
                body: Some(body),
            }))?
            .into_erased();
        Ok(Self {
            owner,
            is_consumed_prepared: Self::is_consumed_prepared_erased::<F>,
            claim: Self::claim_erased::<F>,
            invoke_claimed: Self::invoke_claimed_erased::<F>,
        })
    }

    /// Retain another owner of this one-shot capture.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            is_consumed_prepared: self.is_consumed_prepared,
            claim: self.claim,
            invoke_claimed: self.invoke_claimed,
        })
    }

    /// Non-blocking pre-check for prepared admission paths.
    fn is_consumed_prepared(&self) -> Result<bool, MemoryError> {
        (self.is_consumed_prepared)(&self.owner)
    }

    /// Claim ownership before native transaction/savepoint start.
    fn claim(&self, prepared: bool) -> Result<bool, MemoryError> {
        (self.claim)(&self.owner, prepared)
    }

    /// Invoke the previously claimed closure.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn call_claimed(&self, tx: SqlTransaction) -> Result<Effect<A, SqlError, R>, SqlError> {
        (self.invoke_claimed)(&self.owner, tx)
    }
}

/// Erased function pointer invoking a captured scoped session body closure.
type SessionBodyInvokeFn<A, R> =
    fn(&ErasedSharedFrame, SqlSession) -> Result<Effect<A, SqlError, R>, SqlError>;

/// Erased regional capture of a scoped session body callback.
struct CapturedSessionBody<A: Send + 'static, R: Send + Sync + 'static> {
    /// Regional frame owning the concrete session body closure.
    owner: ErasedSharedFrame,
    /// Invoke the concrete closure stored in `owner`.
    invoke: SessionBodyInvokeFn<A, R>,
}

impl<A: Send + 'static, R: Send + Sync + 'static> CapturedSessionBody<A, R> {
    /// Invoke the erased session body closure.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn invoke_erased<F>(
        owner: &ErasedSharedFrame,
        session: SqlSession,
    ) -> Result<Effect<A, SqlError, R>, SqlError>
    where
        F: Fn(SqlSession) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    {
        let body = owner
            .downcast_ref::<F>()
            .ok_or(SqlError::Memory(MemoryError::InvalidLayout))?;
        Ok(body(session))
    }

    /// Capture the session body in `recipes`.
    fn capture_in_pool<F>(recipes: &FramePool<'static>, body: F) -> Result<Self, MemoryError>
    where
        F: Fn(SqlSession) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    {
        let owner = reserve_sql_capture(body, recipes)?.into_erased();
        Ok(Self {
            owner,
            invoke: Self::invoke_erased::<F>,
        })
    }

    /// Retain another owner of this session body capture.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            invoke: self.invoke,
        })
    }

    /// Invoke the captured session body.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn call(&self, session: SqlSession) -> Result<Effect<A, SqlError, R>, SqlError> {
        (self.invoke)(&self.owner, session)
    }
}

/// Erased regional capture of `(acquire, body)` for [`SqlClient::with_owned_session`].
struct CapturedOwnedSession<A: Send + 'static, R: Send + Sync + 'static> {
    /// Regional frame owning `(Acquire, Body)`.
    owner: ErasedSharedFrame,
    /// Invoke the synchronous connection acquisition closure.
    acquire: fn(&ErasedSharedFrame) -> Result<sqlx::TursoConnection, SqlError>,
    /// Invoke the scoped session body closure.
    body: SessionBodyInvokeFn<A, R>,
}

impl<A: Send + 'static, R: Send + Sync + 'static> CapturedOwnedSession<A, R> {
    /// Invoke the erased acquisition closure.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn acquire_erased<Acquire, Body>(
        owner: &ErasedSharedFrame,
    ) -> Result<sqlx::TursoConnection, SqlError>
    where
        Acquire: Fn() -> Result<sqlx::TursoConnection, SqlError> + Send + Sync + 'static,
        Body: Send + Sync + 'static,
    {
        let (acquire, _) = owner
            .downcast_ref::<(Acquire, Body)>()
            .ok_or(SqlError::Memory(MemoryError::InvalidLayout))?;
        acquire()
    }

    /// Invoke the erased body closure.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn body_erased<Acquire, Body>(
        owner: &ErasedSharedFrame,
        session: SqlSession,
    ) -> Result<Effect<A, SqlError, R>, SqlError>
    where
        Acquire: Send + Sync + 'static,
        Body: Fn(SqlSession) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    {
        let (_, body) = owner
            .downcast_ref::<(Acquire, Body)>()
            .ok_or(SqlError::Memory(MemoryError::InvalidLayout))?;
        Ok(body(session))
    }

    /// Capture `(acquire, body)` in a single regional frame from `recipes`.
    fn capture_in_pool<Acquire, Body>(
        recipes: &FramePool<'static>,
        acquire: Acquire,
        body: Body,
    ) -> Result<Self, MemoryError>
    where
        Acquire: Fn() -> Result<sqlx::TursoConnection, SqlError> + Send + Sync + 'static,
        Body: Fn(SqlSession) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    {
        let owner = reserve_sql_capture((acquire, body), recipes)?.into_erased();
        Ok(Self {
            owner,
            acquire: Self::acquire_erased::<Acquire, Body>,
            body: Self::body_erased::<Acquire, Body>,
        })
    }

    /// Retain another owner of the captured `(acquire, body)` pair.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            acquire: self.acquire,
            body: self.body,
        })
    }
}

/// Erased regional capture of `(acquire, body)` for [`SqlClient::with_native_session`].
struct CapturedNativeSession<A: Send + 'static, R: Send + Sync + 'static, F> {
    /// Regional frame owning `(Acquire, Body)`.
    owner: ErasedSharedFrame,
    /// Invoke the async connection acquisition closure to obtain `F`.
    acquire: fn(&ErasedSharedFrame) -> Result<F, SqlError>,
    /// Invoke the scoped session body closure.
    body: SessionBodyInvokeFn<A, R>,
}

impl<A: Send + 'static, R: Send + Sync + 'static, F> CapturedNativeSession<A, R, F>
where
    F: Future<Output = Result<sqlx::TursoConnection, SqlError>> + Send + 'static,
{
    /// Invoke the erased async acquisition closure.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn acquire_erased<Acquire, Body>(owner: &ErasedSharedFrame) -> Result<F, SqlError>
    where
        Acquire: Fn() -> F + Send + Sync + 'static,
        Body: Send + Sync + 'static,
    {
        let (acquire, _) = owner
            .downcast_ref::<(Acquire, Body)>()
            .ok_or(SqlError::Memory(MemoryError::InvalidLayout))?;
        Ok(acquire())
    }

    /// Invoke the erased body closure.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    fn body_erased<Acquire, Body>(
        owner: &ErasedSharedFrame,
        session: SqlSession,
    ) -> Result<Effect<A, SqlError, R>, SqlError>
    where
        Acquire: Send + Sync + 'static,
        Body: Fn(SqlSession) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    {
        let (_, body) = owner
            .downcast_ref::<(Acquire, Body)>()
            .ok_or(SqlError::Memory(MemoryError::InvalidLayout))?;
        Ok(body(session))
    }

    /// Capture `(acquire, body)` in a single regional frame from `recipes`.
    fn capture_in_pool<Acquire, Body>(
        recipes: &FramePool<'static>,
        acquire: Acquire,
        body: Body,
    ) -> Result<Self, MemoryError>
    where
        Acquire: Fn() -> F + Send + Sync + 'static,
        Body: Fn(SqlSession) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    {
        let owner = reserve_sql_capture((acquire, body), recipes)?.into_erased();
        Ok(Self {
            owner,
            acquire: Self::acquire_erased::<Acquire, Body>,
            body: Self::body_erased::<Acquire, Body>,
        })
    }

    /// Retain another owner of the captured `(acquire, body)` pair.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            acquire: self.acquire,
            body: self.body,
        })
    }
}

/// Erased regional capture of a lifetime-bound native connection callback (zero global-heap `Arc`).
struct CapturedNativeCallback<A: Send + 'static> {
    /// Regional frame owning the concrete native callback.
    owner: ErasedSharedFrame,
    /// Invoke the concrete callback with a lifetime-bound connection borrow.
    invoke:
        for<'a> fn(&ErasedSharedFrame, &'a mut sqlx::TursoConnection) -> crate::NativeFuture<'a, A>,
}

impl<A: Send + 'static> CapturedNativeCallback<A> {
    /// Invoke the erased native callback closure.
    fn invoke_erased<'a, F>(
        owner: &ErasedSharedFrame,
        connection: &'a mut sqlx::TursoConnection,
    ) -> crate::NativeFuture<'a, A>
    where
        F: for<'b> Fn(&'b mut sqlx::TursoConnection) -> crate::NativeFuture<'b, A>
            + Send
            + Sync
            + 'static,
    {
        match owner.downcast_ref::<F>() {
            Some(body) => body(connection),
            None => Box::pin(async { Err(SqlError::Memory(MemoryError::InvalidLayout)) }),
        }
    }

    /// Capture the native callback inside `storage`.
    fn capture<R, F>(
        storage: &EffectConstruction<R, SqlError>,
        body: F,
    ) -> Result<Self, MemoryError>
    where
        F: for<'a> Fn(&'a mut sqlx::TursoConnection) -> crate::NativeFuture<'a, A>
            + Send
            + Sync
            + 'static,
    {
        let owner = storage.capture(body)?.into_erased();
        Ok(Self {
            owner,
            invoke: Self::invoke_erased::<F>,
        })
    }

    /// Retain another owner of this captured native callback.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            invoke: self.invoke,
        })
    }

    /// Invoke the native callback with a borrowed connection.
    fn call<'a>(&self, connection: &'a mut sqlx::TursoConnection) -> crate::NativeFuture<'a, A> {
        (self.invoke)(&self.owner, connection)
    }
}

/// Inert statement input: a fresh factory is reusable; an owned statement/Result transfers once.
///
/// This boundary never clones bindings or application payloads. Its first validation
/// failure remains the original SQL error, and later attempts report consumption.
pub trait StatementSource<Kind>: Send + 'static {
    /// Exact `Layout` of the concrete factory produced by [`StatementSource::into_factory`].
    #[must_use]
    fn factory_layout() -> Layout;

    /// Prepare a lazy factory without executing SQL or evaluating a caller factory.
    #[must_use = "the returned factory is inert until a SQL operation invokes it"]
    fn into_factory(self) -> impl Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static;
}
impl<F> StatementSource<FreshStatement> for F
where
    F: Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static,
{
    fn factory_layout() -> Layout {
        Layout::new::<F>()
    }

    /// Retain a reusable factory; it supplies a fresh native argument owner per execution.
    fn into_factory(self) -> impl Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static {
        self
    }
}
impl StatementSource<OwnedStatement> for SqlStatement {
    fn factory_layout() -> Layout {
        layout_of_return(&one_statement)
    }

    /// Retain one moved statement behind checked one-use ownership.
    fn into_factory(self) -> impl Fn() -> Result<Self, SqlError> + Send + Sync + 'static {
        one_statement(self)
    }
}
#[expect(
    clippy::result_large_err,
    reason = "retains the owned SQL error representation without an extra heap allocation"
)]
/// Wrap an owned `Result<SqlStatement, SqlError>` in a one-shot factory so `factory_layout` matches exactly.
fn result_statement_factory(
    input: Result<SqlStatement, SqlError>,
) -> impl Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static {
    let input = InputMutex::new(Some(input));
    move || {
        // No user callback runs under this gate. Its first successful claim
        // owns the only input; concurrent losing calls are already consumed.
        input
            .try_lock()
            .and_then(|mut input| input.take())
            .ok_or(SqlError::Consumed)?
    }
}
impl StatementSource<OwnedStatement> for Result<SqlStatement, SqlError> {
    fn factory_layout() -> Layout {
        layout_of_return(&result_statement_factory)
    }

    /// Retain either one moved statement or its original inert validation failure.
    fn into_factory(self) -> impl Fn() -> Self + Send + Sync + 'static {
        result_statement_factory(self)
    }
}
impl StatementSource<OwnedStatement> for crate::PreparedSqlStatement {
    fn factory_layout() -> Layout {
        layout_of_return(&prepared_statement_factory)
    }

    /// Transfer the prepared statement into a factory that materializes it on first use.
    fn into_factory(self) -> impl Fn() -> Result<SqlStatement, SqlError> + Send + Sync + 'static {
        prepared_statement_factory(Ok(self))
    }
}
impl StatementSource<OwnedStatement>
    for Result<crate::PreparedSqlStatement, crate::PreparedSqlStatementError>
{
    fn factory_layout() -> Layout {
        layout_of_return(&prepared_statement_factory)
    }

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

/// Regional recipe frame pool owned inline by [`SqlClient`] without a global `Arc`.
enum ClientRecipes {
    /// Live caller-selected recipe frame pool.
    Ready(FramePool<'static>),
    /// Deferred ownership refusal when infallible `Clone` could not retain another handle.
    Refused(MemoryError),
}

/// Immutable SQL service configuration; each run acquires a fresh native execution owner.
#[derive(crate::EffectEnvironment)]
#[effect_environment(sql_client = self)]
#[must_use]
pub struct SqlClient {
    /// Shared native kernel; cloned clients share configuration, not leases.
    kernel: SqlKernel,
    /// Caller-selected recipe frame pool stored directly without a global `Arc`.
    recipes: ClientRecipes,
}
impl Clone for SqlClient {
    fn clone(&self) -> Self {
        Self {
            kernel: self.kernel.clone(),
            recipes: match &self.recipes {
                ClientRecipes::Ready(recipes) => match recipes.try_clone() {
                    Ok(recipes) => ClientRecipes::Ready(recipes),
                    Err(error) => ClientRecipes::Refused(error),
                },
                ClientRecipes::Refused(error) => ClientRecipes::Refused(*error),
            },
        }
    }
}
impl SqlClient {
    /// Select a caller-owned local `SQLx` pool and regional recipe authority.
    /// Construction is inert and never creates a runtime. Execute programs also
    /// require caller `RunFrames` supplied by their execution context.
    pub fn new(pool: TursoPool, recipes: FramePool<'static>) -> Self {
        Self {
            kernel: SqlKernel::new(pool),
            recipes: ClientRecipes::Ready(recipes),
        }
    }
    /// Retain another handle to this SQL client and its regional recipe pool with checked refusal.
    ///
    /// # Errors
    /// Returns a regional ownership refusal if the recipe frame pool cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let recipes = match &self.recipes {
            ClientRecipes::Ready(recipes) => recipes.try_clone()?,
            ClientRecipes::Refused(error) => return Err(*error),
        };
        Ok(Self {
            kernel: self.kernel.clone(),
            recipes: ClientRecipes::Ready(recipes),
        })
    }
    /// Borrow the client's caller-selected recipe frame pool.
    ///
    /// # Errors
    /// Returns a regional ownership refusal if an earlier infallible clone could not retain the pool.
    pub const fn recipes(&self) -> Result<&FramePool<'static>, MemoryError> {
        match &self.recipes {
            ClientRecipes::Ready(recipes) => Ok(recipes),
            ClientRecipes::Refused(error) => Err(*error),
        }
    }
    /// Construct a typed `EffectConstruction` capability backed by this client's recipe pool.
    ///
    /// # Errors
    /// Returns a regional ownership refusal if the recipe pool cannot be retained.
    pub fn construction<R: Send + Sync + 'static>(
        &self,
    ) -> Result<EffectConstruction<R, SqlError>, MemoryError> {
        let recipes = self.recipes()?;
        effect! { construction; pool: recipes, on_capacity: SqlError::Memory, }
    }
    /// Build a framed contextual SQL effect inside this client's regional recipe pool.
    fn contextual_in<A, R, F, P>(
        &self,
        factory: F,
        refusal: Option<MemoryError>,
    ) -> (Effect<A, SqlError, R>, (Layout, Layout))
    where
        A: Send + 'static,
        R: Send + Sync + 'static,
        F: Fn(Arc<R>, NativeContext) -> P + Send + Sync + 'static,
        P: Future<Output = Exit<A, SqlError>> + Send + 'static,
    {
        match &self.recipes {
            ClientRecipes::Ready(recipes) => contextual_sql_in(recipes, factory, refusal),
            ClientRecipes::Refused(error) => {
                let layouts =
                    Effect::<A, SqlError, R>::stored_exit_future_with_context_layouts(&factory);
                let error = refusal.unwrap_or(*error);
                (effect_fail! { error: SqlError::Memory(error), }, layouts)
            }
        }
    }
    /// Return a deferred construction refusal against this client's recipe pool.
    fn construction_refused<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        error: MemoryError,
    ) -> Effect<A, SqlError, R> {
        match &self.recipes {
            ClientRecipes::Ready(recipes) => {
                effect_fail! { pool: recipes, error: error, on_capacity: SqlError::Memory, }
            }
            ClientRecipes::Refused(earlier) => {
                let error = *earlier;
                effect_fail! { error: SqlError::Memory(error), }
            }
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
        ] = pool.try_reserve_group::<ROOT_TRANSACTION_PANIC_SLOTS>()?;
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

    /// Exact upfront outer and cursor work-frame demand for [`SqlClient::query_into_rows_atomic_with_frames`].
    #[must_use]
    pub fn query_into_rows_atomic_frame_demand<A: Send + 'static, R: Send + Sync + 'static>()
    -> PreparedSqlFrameDemand {
        let factory = build_client_query_rows_with_frames_factory::<A, R>(None);
        let outer_layouts =
            Effect::<PreparedSqlRows<A>, SqlError, R>::stored_exit_future_with_context_layouts(
                &factory,
            );
        let cursor_layouts = query_cursor_layouts(query_cursor::<R, RowsDestination<A, R>>);
        PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts)
    }

    /// Exact upfront recipe-pool demand for [`SqlClient::query_into_rows_atomic_with_frames`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn query_into_rows_atomic_recipe_demand<M, S, A, R>()
    -> Result<PreparedSqlRecipeDemand, MemoryError>
    where
        S: StatementSource<M>,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_client_query_rows_with_frames_factory::<A, R>(None);
        recipe_demand_with_capture(&factory, S::factory_layout())
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::query_into_rows_atomic`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn query_into_rows_atomic_demand<M, S, A, R>()
    -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_client_query_rows_selected_factory::<A, R>(None);
        operation_demand_with_capture::<PreparedSqlRows<A>, R, _, _>(&factory, S::factory_layout())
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
        let statement = self
            .recipes()
            .and_then(|recipes| CapturedStatementFactory::capture_in_pool(recipes, statement));
        let (state, refusal) = match statement {
            Ok(statement) => (Some((self.kernel.clone(), statement, decoder, rows)), None),
            Err(error) => (None, Some(error)),
        };
        let cursor_layouts = query_cursor_layouts(query_cursor::<R, RowsDestination<A, R>>);
        let factory = build_client_query_rows_with_frames_factory::<A, R>(state);
        let (program, outer_layouts) = self.contextual_in(factory, refusal);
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
        let statement = match self
            .recipes()
            .and_then(|recipes| CapturedStatementFactory::capture_in_pool(recipes, statement))
        {
            Ok(statement) => statement,
            Err(error) => return self.construction_refused(error),
        };
        let factory = build_client_query_rows_selected_factory::<A, R>(Some((
            self.kernel.clone(),
            statement,
            decoder,
            rows,
        )));
        self.contextual_in(factory, None).0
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

    /// Exact upfront outer and cursor work-frame demand for [`SqlClient::query_bytes_into_rows_atomic_with_frames`].
    #[must_use]
    pub fn query_bytes_into_rows_atomic_frame_demand<R: Send + Sync + 'static>()
    -> PreparedSqlFrameDemand {
        let factory = build_client_query_bytes_with_frames_factory::<R>(None);
        let outer_layouts = Effect::<
            PreparedSqlRows<effect::memory::BufferLease<'static>>,
            SqlError,
            R,
        >::stored_exit_future_with_context_layouts(&factory);
        let cursor_layouts = query_cursor_layouts(query_cursor::<R, BytesDestination>);
        PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts)
    }

    /// Exact upfront recipe-pool demand for [`SqlClient::query_bytes_into_rows_atomic_with_frames`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn query_bytes_into_rows_atomic_recipe_demand<M, S, R>()
    -> Result<PreparedSqlRecipeDemand, MemoryError>
    where
        S: StatementSource<M>,
        R: Send + Sync + 'static,
    {
        let factory = build_client_query_bytes_with_frames_factory::<R>(None);
        recipe_demand_with_capture(&factory, S::factory_layout())
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::query_bytes_into_rows_atomic`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn query_bytes_into_rows_atomic_demand<M, S, R>()
    -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        R: Send + Sync + 'static,
    {
        let factory = build_client_query_bytes_selected_factory::<R>(None);
        operation_demand_with_capture::<
            PreparedSqlRows<effect::memory::BufferLease<'static>>,
            R,
            _,
            _,
        >(&factory, S::factory_layout())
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
        let statement = self
            .recipes()
            .and_then(|recipes| CapturedStatementFactory::capture_in_pool(recipes, statement));
        let (state, refusal) = match statement {
            Ok(statement) => (
                Some((self.kernel.clone(), statement, column, kind, rows, buffers)),
                None,
            ),
            Err(error) => (None, Some(error)),
        };
        let cursor_layouts = query_cursor_layouts(query_cursor::<R, BytesDestination>);
        let factory = build_client_query_bytes_with_frames_factory::<R>(state);
        let (program, outer_layouts) = self.contextual_in(factory, refusal);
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
        let statement = match self
            .recipes()
            .and_then(|recipes| CapturedStatementFactory::capture_in_pool(recipes, statement))
        {
            Ok(statement) => statement,
            Err(error) => return self.construction_refused(error),
        };
        let factory = build_client_query_bytes_selected_factory::<R>(Some((
            self.kernel.clone(),
            statement,
            column,
            kind,
            rows,
            buffers,
        )));
        self.contextual_in(factory, None).0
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

    /// Exact upfront outer and cursor work-frame demand for [`SqlClient::batch_into_rows_atomic_with_frames`].
    #[must_use]
    pub fn batch_into_rows_atomic_frame_demand<A: Send + 'static, R: Send + Sync + 'static>()
    -> PreparedSqlFrameDemand {
        let factory = build_client_batch_rows_with_frames_factory::<A, R>(None);
        let outer_layouts = Effect::<
            PreparedSqlRows<PreparedSqlBatchItem<A>>,
            SqlError,
            R,
        >::stored_exit_future_with_context_layouts(&factory);
        let cursor_layouts = batch_cursor_layouts(batch_cursor::<R, BatchRowsDestination<A, R>>);
        PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts)
    }

    /// Exact upfront recipe-pool demand for [`SqlClient::batch_into_rows_atomic_with_frames`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn batch_into_rows_atomic_recipe_demand<A: Send + 'static, R: Send + Sync + 'static>()
    -> Result<PreparedSqlRecipeDemand, MemoryError> {
        let factory = build_client_batch_rows_with_frames_factory::<A, R>(None);
        recipe_demand_with_capture(&factory, Layout::new::<BatchInput>())
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::batch_into_rows_atomic`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn batch_into_rows_atomic_demand<A: Send + 'static, R: Send + Sync + 'static>()
    -> Result<PreparedSqlOperationDemand, MemoryError> {
        let factory = build_client_batch_rows_selected_factory::<A, R>(None);
        operation_demand_with_capture::<PreparedSqlRows<PreparedSqlBatchItem<A>>, R, _, _>(
            &factory,
            Layout::new::<BatchInput>(),
        )
    }

    /// Construct the atomic batch with its outer future and completion in
    /// selected run frames, returning their exact layouts.
    pub fn batch_into_rows_atomic_with_frames<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
    ) -> PreparedSqlBatchEffect<A, R> {
        let batch = self
            .recipes()
            .and_then(|recipes| reserve_sql_capture(BatchInput::new(Some(batch)), recipes));
        let (state, refusal) = match batch {
            Ok(batch) => (Some((self.kernel.clone(), batch, decoder, rows)), None),
            Err(error) => (None, Some(error)),
        };
        let cursor_layouts = batch_cursor_layouts(batch_cursor::<R, BatchRowsDestination<A, R>>);
        let factory = build_client_batch_rows_with_frames_factory::<A, R>(state);
        let (program, outer_layouts) = self.contextual_in(factory, refusal);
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
        let batch = match self
            .recipes()
            .and_then(|recipes| reserve_sql_capture(BatchInput::new(Some(batch)), recipes))
        {
            Ok(batch) => batch,
            Err(error) => return self.construction_refused(error),
        };
        let factory = build_client_batch_rows_selected_factory::<A, R>(Some((
            self.kernel.clone(),
            batch,
            decoder,
            rows,
        )));
        self.contextual_in(factory, None).0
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

    /// Exact upfront outer and cursor work-frame demand for [`SqlClient::batch_bytes_into_rows_atomic_with_frames`].
    #[must_use]
    pub fn batch_bytes_into_rows_atomic_frame_demand<R: Send + Sync + 'static>()
    -> PreparedSqlFrameDemand {
        let factory = build_client_batch_bytes_with_frames_factory::<R>(None);
        let outer_layouts = Effect::<
            PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
            SqlError,
            R,
        >::stored_exit_future_with_context_layouts(&factory);
        let cursor_layouts = batch_cursor_layouts(batch_cursor::<R, BatchBytesDestination>);
        PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts)
    }

    /// Exact upfront recipe-pool demand for [`SqlClient::batch_bytes_into_rows_atomic_with_frames`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn batch_bytes_into_rows_atomic_recipe_demand<R: Send + Sync + 'static>()
    -> Result<PreparedSqlRecipeDemand, MemoryError> {
        let factory = build_client_batch_bytes_with_frames_factory::<R>(None);
        recipe_demand_with_capture(&factory, Layout::new::<BatchInput>())
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::batch_bytes_into_rows_atomic`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn batch_bytes_into_rows_atomic_demand<R: Send + Sync + 'static>()
    -> Result<PreparedSqlOperationDemand, MemoryError> {
        let factory = build_client_batch_bytes_selected_factory::<R>(None);
        operation_demand_with_capture::<
            PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
            R,
            _,
            _,
        >(&factory, Layout::new::<BatchInput>())
    }

    /// Construct the atomic text/blob batch with its outer future and
    /// completion in selected run frames, returning their exact layouts.
    pub fn batch_bytes_into_rows_atomic_with_frames<R: Send + Sync + 'static>(
        &self,
        batch: PreparedSqlBatch,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> PreparedSqlBatchEffect<effect::memory::BufferLease<'static>, R> {
        let batch = self
            .recipes()
            .and_then(|recipes| reserve_sql_capture(BatchInput::new(Some(batch)), recipes));
        let (state, refusal) = match batch {
            Ok(batch) => (
                Some((self.kernel.clone(), batch, column, kind, rows, buffers)),
                None,
            ),
            Err(error) => (None, Some(error)),
        };
        let cursor_layouts = batch_cursor_layouts(batch_cursor::<R, BatchBytesDestination>);
        let factory = build_client_batch_bytes_with_frames_factory::<R>(state);
        let (program, outer_layouts) = self.contextual_in(factory, refusal);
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
        let batch = match self
            .recipes()
            .and_then(|recipes| reserve_sql_capture(BatchInput::new(Some(batch)), recipes))
        {
            Ok(batch) => batch,
            Err(error) => return self.construction_refused(error),
        };
        let factory = build_client_batch_bytes_selected_factory::<R>(Some((
            self.kernel.clone(),
            batch,
            column,
            kind,
            rows,
            buffers,
        )));
        self.contextual_in(factory, None).0
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::execute`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn execute_demand<M, S, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        R: Send + Sync + 'static,
    {
        let factory = build_client_execute_factory::<R>(None);
        operation_demand_with_capture::<u64, R, _, _>(&factory, S::factory_layout())
    }

    /// Execute a fresh statement factory per run, or transfer one owned statement/Result once.
    /// The service retains recipe storage; run this program with caller `RunFrames`.
    pub fn execute<M, R>(&self, statement: impl StatementSource<M>) -> Effect<u64, SqlError, R>
    where
        R: Send + Sync + 'static,
    {
        let statement = match self
            .recipes()
            .and_then(|recipes| CapturedStatementFactory::capture_in_pool(recipes, statement))
        {
            Ok(statement) => statement,
            Err(error) => return self.construction_refused(error),
        };
        let factory = build_client_execute_factory::<R>(Some((self.kernel.clone(), statement)));
        self.contextual_in(factory, None).0
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::query`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn query_demand<M, S, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_client_query_factory::<A, R>(None);
        operation_demand_with_capture::<crate::PreparedSqlQueryRows<A>, R, _, _>(
            &factory,
            S::factory_layout(),
        )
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
        let statement = match self
            .recipes()
            .and_then(|recipes| CapturedStatementFactory::capture_in_pool(recipes, statement))
        {
            Ok(statement) => statement,
            Err(error) => return self.construction_refused(error),
        };
        let memory = match memory.try_clone() {
            Ok(memory) => memory,
            Err(error) => return self.construction_refused(error),
        };
        let factory = build_client_query_factory::<A, R>(Some((
            self.kernel.clone(),
            statement,
            decoder,
            memory,
        )));
        self.contextual_in(factory, None).0
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::first`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn first_demand<M, S, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_client_first_factory::<A, R>(None);
        operation_demand_with_capture::<Option<A>, R, _, _>(&factory, S::factory_layout())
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
        let statement = match self
            .recipes()
            .and_then(|recipes| CapturedStatementFactory::capture_in_pool(recipes, statement))
        {
            Ok(statement) => statement,
            Err(error) => return self.construction_refused(error),
        };
        let factory =
            build_client_first_factory::<A, R>(Some((self.kernel.clone(), statement, decoder)));
        self.contextual_in(factory, None).0
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::first_prepared_read`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn first_prepared_read_demand<M, S, A, R>()
    -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_client_first_prepared_read_factory::<A, R>(None);
        operation_demand_with_capture::<Option<A>, R, _, _>(&factory, S::factory_layout())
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
        let statement = match self
            .recipes()
            .and_then(|recipes| CapturedStatementFactory::capture_in_pool(recipes, statement))
        {
            Ok(statement) => statement,
            Err(error) => return self.construction_refused(error),
        };
        let factory = build_client_first_prepared_read_factory::<A, R>(Some((
            self.kernel.clone(),
            statement,
            decoder,
        )));
        self.contextual_in(factory, None).0
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::scalar`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn scalar_demand<M, S, T, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
        R: Send + Sync + 'static,
    {
        let factory = build_client_scalar_factory::<T, R>(None);
        operation_demand_with_capture::<T, R, _, _>(&factory, S::factory_layout())
    }

    /// Read a required scalar from ordinal zero through `SQLx` native Type/Decode.
    pub fn scalar<M, T, R>(&self, statement: impl StatementSource<M>) -> Effect<T, SqlError, R>
    where
        T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
        R: Send + Sync + 'static,
    {
        let statement = match self
            .recipes()
            .and_then(|recipes| CapturedStatementFactory::capture_in_pool(recipes, statement))
        {
            Ok(statement) => statement,
            Err(error) => return self.construction_refused(error),
        };
        let factory = build_client_scalar_factory::<T, R>(Some((self.kernel.clone(), statement)));
        self.contextual_in(factory, None).0
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::batch`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn batch_demand<F, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        F: Fn() -> Result<Vec<SqlStatement>, SqlError> + Send + Sync + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_client_batch_factory::<R>(None);
        operation_demand_with_capture::<Vec<BatchResult>, R, _, _>(&factory, Layout::new::<F>())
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
        let statements = match self
            .recipes()
            .and_then(|recipes| CapturedBatchStatements::capture_in_pool(recipes, statements))
        {
            Ok(statements) => statements,
            Err(error) => return self.construction_refused(error),
        };
        let factory = build_client_batch_factory::<R>(Some((self.kernel.clone(), statements)));
        self.contextual_in(factory, None).0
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
        let step_storage = match storage.try_clone() {
            Ok(step_storage) => step_storage,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        sql! {
            fold_effect;
            storage: storage, execution: execution,
            client: self,
            statement: statement,
            decoder: decoder,
            initial: initial,
            step: move |state, value| effect_from_result! { once; storage: &step_storage, result: step(state, value), },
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

    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::transaction`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn transaction_demand<F, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        F: Fn(SqlTransaction) -> Effect<A, SqlError, R> + Send + Sync + 'static,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_client_transaction_factory::<A, R>(None);
        operation_demand_with_capture::<A, R, _, _>(&factory, Layout::new::<F>())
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
        self.transaction_with_mode(sqlx::TursoTransactionMode::Immediate, body)
    }

    /// Run a scoped transaction Effect in an explicitly selected [`crate::SqlTransactionMode`]
    /// (including Turso's native MVCC `SqlTransactionMode::Concurrent` -> `BEGIN CONCURRENT`).
    pub fn transaction_with_mode<A, R>(
        &self,
        mode: sqlx::TursoTransactionMode,
        body: impl Fn(SqlTransaction) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    ) -> Effect<A, SqlError, R>
    where
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let body = match self
            .recipes()
            .and_then(|recipes| CapturedTransactionBody::capture_in_pool(recipes, body))
        {
            Ok(body) => body,
            Err(error) => return self.construction_refused(error),
        };
        let factory =
            build_client_transaction_factory_with_mode::<A, R>(Some((self.kernel.clone(), mode, body)));
        self.contextual_in(factory, None).0
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::transaction_once`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn transaction_once_demand<F, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        F: FnOnce(SqlTransaction) -> Effect<A, SqlError, R> + Send + 'static,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_client_transaction_once_factory::<A, R>(None);
        operation_demand_with_capture::<A, R, _, _>(
            &factory,
            CapturedTransactionOnceBody::<A, R>::capture_layout::<F>(),
        )
    }

    /// Transfer one transaction callback and its non-Clone captures into this execution.
    /// Reuse reports consumption before acquiring a connection; reusable transaction
    /// descriptions use `transaction` with a fresh body factory.
    pub fn transaction_once<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        body: impl FnOnce(SqlTransaction) -> Effect<A, SqlError, R> + Send + 'static,
    ) -> Effect<A, SqlError, R> {
        self.transaction_once_with_mode(sqlx::TursoTransactionMode::Immediate, body)
    }

    /// Transfer one transaction callback in an explicitly selected [`crate::SqlTransactionMode`]
    /// (including Turso's native MVCC `SqlTransactionMode::Concurrent` -> `BEGIN CONCURRENT`).
    pub fn transaction_once_with_mode<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        mode: sqlx::TursoTransactionMode,
        body: impl FnOnce(SqlTransaction) -> Effect<A, SqlError, R> + Send + 'static,
    ) -> Effect<A, SqlError, R> {
        let body = match self
            .recipes()
            .and_then(|recipes| CapturedTransactionOnceBody::capture_in_pool(recipes, body))
        {
            Ok(body) => body,
            Err(error) => return self.construction_refused(error),
        };
        let factory = build_client_transaction_once_factory_with_mode::<A, R>(Some((
            self.kernel.clone(),
            mode,
            body,
        )));
        self.contextual_in(factory, None).0
    }

    /// Execute a compile-time-checked `sqlx::query!` / `sqlx::Execute` statement directly on a
    /// pooled connection lease without escaping `SqlClient`'s lifecycle management.
    pub fn execute_checked<Q, R>(
        &self,
        make_query: impl Fn() -> Q + Send + Sync + 'static,
    ) -> Effect<sqlx::TursoQueryResult, SqlError, R>
    where
        Q: sqlx::Execute<'static, Turso> + Send + 'static,
        R: Send + Sync + 'static,
    {
        let kernel = self.kernel.clone();
        let make_query = Arc::new(make_query);
        let factory = move |_env: Arc<R>, context: NativeContext| {
            let kernel = kernel.clone();
            let make_query = Arc::clone(&make_query);
            async move {
                let cancellation = match context.cancellation() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                match crate::sql! {
                    kernel_connection;
                    kernel: &kernel,
                    body: move |conn| {
                        Box::pin(async move {
                            use sqlx::Executor;
                            conn.execute(make_query()).await.map_err(SqlError::Provider)
                        })
                    },
                }
                .await
                {
                    Ok(result) => Exit::Success(result),
                    Err(error) => error.into_exit(),
                }
            }
        };
        self.contextual_in(factory, None).0
    }

    /// Fetch exactly one row from a compile-time-checked `sqlx::query!` / `sqlx::query_as!` query
    /// directly through `SqlClient`'s pooled connection lease.
    pub fn fetch_one_checked<F, A, R>(
        &self,
        make_query: impl Fn() -> sqlx::query::Map<'static, Turso, F, sqlx::TursoArguments>
        + Send
        + Sync
        + 'static,
    ) -> Effect<A, SqlError, R>
    where
        F: FnMut(sqlx::TursoRow) -> Result<A, sqlx::Error> + Send + 'static,
        A: Send + Unpin + 'static,
        R: Send + Sync + 'static,
    {
        let kernel = self.kernel.clone();
        let make_query = Arc::new(make_query);
        let factory = move |_env: Arc<R>, context: NativeContext| {
            let kernel = kernel.clone();
            let make_query = Arc::clone(&make_query);
            async move {
                let cancellation = match context.cancellation() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                match crate::sql! {
                    kernel_connection;
                    kernel: &kernel,
                    body: move |conn| {
                        Box::pin(async move {
                            make_query()
                                .fetch_one(conn)
                                .await
                                .map_err(map_checked_fetch_error)
                        })
                    },
                }
                .await
                {
                    Ok(row) => Exit::Success(row),
                    Err(error) => error.into_exit(),
                }
            }
        };
        self.contextual_in(factory, None).0
    }

    /// Fetch an optional row from a compile-time-checked `sqlx::query!` / `sqlx::query_as!` query
    /// directly through `SqlClient`'s pooled connection lease.
    pub fn fetch_optional_checked<F, A, R>(
        &self,
        make_query: impl Fn() -> sqlx::query::Map<'static, Turso, F, sqlx::TursoArguments>
        + Send
        + Sync
        + 'static,
    ) -> Effect<Option<A>, SqlError, R>
    where
        F: FnMut(sqlx::TursoRow) -> Result<A, sqlx::Error> + Send + 'static,
        A: Send + Unpin + 'static,
        R: Send + Sync + 'static,
    {
        let kernel = self.kernel.clone();
        let make_query = Arc::new(make_query);
        let factory = move |_env: Arc<R>, context: NativeContext| {
            let kernel = kernel.clone();
            let make_query = Arc::clone(&make_query);
            async move {
                let cancellation = match context.cancellation() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                match crate::sql! {
                    kernel_connection;
                    kernel: &kernel,
                    body: move |conn| {
                        Box::pin(async move {
                            make_query()
                                .fetch_optional(conn)
                                .await
                                .map_err(SqlError::Provider)
                        })
                    },
                }
                .await
                {
                    Ok(row) => Exit::Success(row),
                    Err(error) => error.into_exit(),
                }
            }
        };
        self.contextual_in(factory, None).0
    }

    /// Fetch all rows from a compile-time-checked `sqlx::query!` / `sqlx::query_as!` query directly
    /// through `SqlClient`'s pooled connection lease.
    pub fn fetch_all_checked<F, A, R>(
        &self,
        make_query: impl Fn() -> sqlx::query::Map<'static, Turso, F, sqlx::TursoArguments>
        + Send
        + Sync
        + 'static,
    ) -> Effect<Vec<A>, SqlError, R>
    where
        F: FnMut(sqlx::TursoRow) -> Result<A, sqlx::Error> + Send + 'static,
        A: Send + Unpin + 'static,
        R: Send + Sync + 'static,
    {
        let kernel = self.kernel.clone();
        let make_query = Arc::new(make_query);
        let factory = move |_env: Arc<R>, context: NativeContext| {
            let kernel = kernel.clone();
            let make_query = Arc::clone(&make_query);
            async move {
                let cancellation = match context.cancellation() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                match crate::sql! {
                    kernel_connection;
                    kernel: &kernel,
                    body: move |conn| {
                        Box::pin(async move {
                            make_query()
                                .fetch_all(conn)
                                .await
                                .map_err(SqlError::Provider)
                        })
                    },
                }
                .await
                {
                    Ok(rows) => Exit::Success(rows),
                    Err(error) => error.into_exit(),
                }
            }
        };
        self.contextual_in(factory, None).0
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::with_owned_session`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn with_owned_session_demand<Acquire, Body, A, R>()
    -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        Acquire: Fn() -> Result<sqlx::TursoConnection, SqlError> + Send + Sync + 'static,
        Body: Fn(SqlSession) -> Effect<A, SqlError, R> + Send + Sync + 'static,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_client_owned_session_factory::<A, R>(None);
        operation_demand_with_capture::<A, R, _, _>(&factory, Layout::new::<(Acquire, Body)>())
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
        let captured = match self
            .recipes()
            .and_then(|recipes| CapturedOwnedSession::capture_in_pool(recipes, acquire, body))
        {
            Ok(captured) => captured,
            Err(error) => return self.construction_refused(error),
        };
        let factory = build_client_owned_session_factory::<A, R>(Some(captured));
        self.contextual_in(factory, None).0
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
    /// Exact upfront work-frame and recipe-frame demand for [`SqlSession::execute`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn execute_demand<M, S, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        R: Send + Sync + 'static,
    {
        let factory = build_session_execute_factory::<R>(None);
        operation_demand_with_capture::<u64, R, _, _>(&factory, S::factory_layout())
    }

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
    /// Exact upfront work-frame and recipe-frame demand for [`SqlTransaction::execute`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn execute_demand<M, S, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        R: Send + Sync + 'static,
    {
        let factory = build_session_execute_factory::<R>(None);
        operation_demand_with_capture::<u64, R, _, _>(&factory, S::factory_layout())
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
    /// Exact upfront work-frame and recipe-frame demand for [`SqlTransaction::query`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn query_demand<M, S, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_session_query_factory::<A, R>(None);
        operation_demand_with_capture::<crate::PreparedSqlQueryRows<A>, R, _, _>(
            &factory,
            S::factory_layout(),
        )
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
        storage: &effect::EffectConstruction<R, SqlError>,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<A>>,
    ) -> Effect<PreparedSqlRows<A>, SqlError, R> {
        self.query_into_rows_atomic_selected(storage, statement, decoder, rows)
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

    /// Exact upfront outer and cursor work-frame demand for [`SqlTransaction::query_into_rows_atomic_with_frames`].
    #[must_use]
    pub fn query_into_rows_atomic_frame_demand<A: Send + 'static, R: Send + Sync + 'static>()
    -> PreparedSqlFrameDemand {
        let factory = build_tx_query_rows_with_frames_factory::<A, R>(None);
        let outer_layouts =
            Effect::<PreparedSqlRows<A>, SqlError, R>::stored_exit_future_with_context_layouts(
                &factory,
            );
        let cursor_layouts = query_cursor_layouts(query_cursor::<R, RowsDestination<A, R>>);
        PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts)
    }

    /// Exact upfront recipe-pool demand for [`SqlTransaction::query_into_rows_atomic_with_frames`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn query_into_rows_atomic_recipe_demand<M, S, A, R>()
    -> Result<PreparedSqlRecipeDemand, MemoryError>
    where
        S: StatementSource<M>,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_tx_query_rows_with_frames_factory::<A, R>(None);
        recipe_demand_with_capture(&factory, S::factory_layout())
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlTransaction::query_into_rows_atomic`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn query_into_rows_atomic_demand<M, S, A, R>()
    -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_tx_query_rows_selected_factory::<A, R>(None);
        operation_demand_with_capture::<PreparedSqlRows<A>, R, _, _>(&factory, S::factory_layout())
    }

    /// Construct the nested query with outer and cursor futures in selected
    /// run frames, returning their exact layouts.
    pub fn query_into_rows_atomic_with_frames<M, A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<A>>,
    ) -> (
        Effect<PreparedSqlRows<A>, SqlError, R>,
        PreparedSqlFrameDemand,
    ) {
        let statement = CapturedStatementFactory::capture(storage, statement);
        let (state, refusal) = match statement {
            Ok(statement) => (Some((self.clone(), statement, decoder, rows)), None),
            Err(error) => (None, Some(error)),
        };
        let cursor_layouts = query_cursor_layouts(query_cursor::<R, RowsDestination<A, R>>);
        let factory = build_tx_query_rows_with_frames_factory::<A, R>(state);
        let (program, outer_layouts) = contextual_sql_with_storage(storage, factory, refusal);
        (
            program,
            PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts),
        )
    }

    /// Assemble a typed query inside the existing transaction with its prepared cursor admission.
    fn query_into_rows_atomic_selected<M, A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<A>>,
    ) -> Effect<PreparedSqlRows<A>, SqlError, R> {
        let statement = match CapturedStatementFactory::capture(storage, statement) {
            Ok(statement) => statement,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_tx_query_rows_selected_factory::<A, R>(Some((
            self.clone(),
            statement,
            decoder,
            rows,
        )));
        contextual_sql_with_storage(storage, factory, None).0
    }
    /// Execute on a savepoint with all text/blob destinations preadmitted.
    pub fn query_bytes_into_rows_atomic<M, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        statement: impl StatementSource<M>,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> Effect<PreparedSqlRows<effect::memory::BufferLease<'static>>, SqlError, R> {
        self.query_bytes_into_rows_atomic_selected(storage, statement, column, kind, rows, buffers)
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

    /// Exact upfront outer and cursor work-frame demand for [`SqlTransaction::query_bytes_into_rows_atomic_with_frames`].
    #[must_use]
    pub fn query_bytes_into_rows_atomic_frame_demand<R: Send + Sync + 'static>()
    -> PreparedSqlFrameDemand {
        let factory = build_tx_query_bytes_with_frames_factory::<R>(None);
        let outer_layouts = Effect::<
            PreparedSqlRows<effect::memory::BufferLease<'static>>,
            SqlError,
            R,
        >::stored_exit_future_with_context_layouts(&factory);
        let cursor_layouts = query_cursor_layouts(query_cursor::<R, BytesDestination>);
        PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts)
    }

    /// Exact upfront recipe-pool demand for [`SqlTransaction::query_bytes_into_rows_atomic_with_frames`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn query_bytes_into_rows_atomic_recipe_demand<M, S, R>()
    -> Result<PreparedSqlRecipeDemand, MemoryError>
    where
        S: StatementSource<M>,
        R: Send + Sync + 'static,
    {
        let factory = build_tx_query_bytes_with_frames_factory::<R>(None);
        recipe_demand_with_capture(&factory, S::factory_layout())
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlTransaction::query_bytes_into_rows_atomic`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn query_bytes_into_rows_atomic_demand<M, S, R>()
    -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        R: Send + Sync + 'static,
    {
        let factory = build_tx_query_bytes_selected_factory::<R>(None);
        operation_demand_with_capture::<
            PreparedSqlRows<effect::memory::BufferLease<'static>>,
            R,
            _,
            _,
        >(&factory, S::factory_layout())
    }

    /// Construct the nested text/blob query with outer and cursor futures in
    /// selected run frames, returning their exact layouts.
    pub fn query_bytes_into_rows_atomic_with_frames<M, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        statement: impl StatementSource<M>,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> (
        Effect<PreparedSqlRows<effect::memory::BufferLease<'static>>, SqlError, R>,
        PreparedSqlFrameDemand,
    ) {
        let statement = CapturedStatementFactory::capture(storage, statement);
        let (state, refusal) = match statement {
            Ok(statement) => (
                Some((self.clone(), statement, column, kind, rows, buffers)),
                None,
            ),
            Err(error) => (None, Some(error)),
        };
        let cursor_layouts = query_cursor_layouts(query_cursor::<R, BytesDestination>);
        let factory = build_tx_query_bytes_with_frames_factory::<R>(state);
        let (program, outer_layouts) = contextual_sql_with_storage(storage, factory, refusal);
        (
            program,
            PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts),
        )
    }

    /// Assemble a byte query inside the existing transaction, sharing its session through settlement.
    fn query_bytes_into_rows_atomic_selected<M, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        statement: impl StatementSource<M>,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> Effect<PreparedSqlRows<effect::memory::BufferLease<'static>>, SqlError, R> {
        let statement = match CapturedStatementFactory::capture(storage, statement) {
            Ok(statement) => statement,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_tx_query_bytes_selected_factory::<R>(Some((
            self.clone(),
            statement,
            column,
            kind,
            rows,
            buffers,
        )));
        contextual_sql_with_storage(storage, factory, None).0
    }
    /// Run an owned batch on a nested savepoint; rows and result metadata both
    /// consume output item capacity.
    pub fn batch_into_rows_atomic<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        batch: PreparedSqlBatch,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
    ) -> Effect<PreparedSqlRows<PreparedSqlBatchItem<A>>, SqlError, R> {
        self.batch_into_rows_atomic_selected(storage, batch, decoder, rows)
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

    /// Exact upfront outer and cursor work-frame demand for [`SqlTransaction::batch_into_rows_atomic_with_frames`].
    #[must_use]
    pub fn batch_into_rows_atomic_frame_demand<A: Send + 'static, R: Send + Sync + 'static>()
    -> PreparedSqlFrameDemand {
        let factory = build_tx_batch_rows_with_frames_factory::<A, R>(None);
        let outer_layouts = Effect::<
            PreparedSqlRows<PreparedSqlBatchItem<A>>,
            SqlError,
            R,
        >::stored_exit_future_with_context_layouts(&factory);
        let cursor_layouts = batch_cursor_layouts(batch_cursor::<R, BatchRowsDestination<A, R>>);
        PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts)
    }

    /// Exact upfront recipe-pool demand for [`SqlTransaction::batch_into_rows_atomic_with_frames`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn batch_into_rows_atomic_recipe_demand<A: Send + 'static, R: Send + Sync + 'static>()
    -> Result<PreparedSqlRecipeDemand, MemoryError> {
        let factory = build_tx_batch_rows_with_frames_factory::<A, R>(None);
        recipe_demand_with_capture(&factory, Layout::new::<BatchInput>())
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlTransaction::batch_into_rows_atomic`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn batch_into_rows_atomic_demand<A: Send + 'static, R: Send + Sync + 'static>()
    -> Result<PreparedSqlOperationDemand, MemoryError> {
        let factory = build_tx_batch_rows_selected_factory::<A, R>(None);
        operation_demand_with_capture::<PreparedSqlRows<PreparedSqlBatchItem<A>>, R, _, _>(
            &factory,
            Layout::new::<BatchInput>(),
        )
    }

    /// Construct the nested atomic batch with its outer future and completion
    /// in selected run frames, returning their exact layouts.
    pub fn batch_into_rows_atomic_with_frames<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        batch: PreparedSqlBatch,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
    ) -> PreparedSqlBatchEffect<A, R> {
        let batch = storage.capture(BatchInput::new(Some(batch)));
        let (state, refusal) = match batch {
            Ok(batch) => (Some((self.clone(), batch, decoder, rows)), None),
            Err(error) => (None, Some(error)),
        };
        let cursor_layouts = batch_cursor_layouts(batch_cursor::<R, BatchRowsDestination<A, R>>);
        let factory = build_tx_batch_rows_with_frames_factory::<A, R>(state);
        let (program, outer_layouts) = contextual_sql_with_storage(storage, factory, refusal);
        (
            program,
            PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts),
        )
    }

    /// Assemble the typed batch under a savepoint on the existing transaction.
    fn batch_into_rows_atomic_selected<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        batch: PreparedSqlBatch,
        decoder: RowDecoder<A, R>,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
    ) -> Effect<PreparedSqlRows<PreparedSqlBatchItem<A>>, SqlError, R> {
        let batch = match storage.capture(BatchInput::new(Some(batch))) {
            Ok(batch) => batch,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_tx_batch_rows_selected_factory::<A, R>(Some((
            self.clone(),
            batch,
            decoder,
            rows,
        )));
        contextual_sql_with_storage(storage, factory, None).0
    }
    /// Execute a batch on a savepoint with preadmitted text/blob row buffers.
    pub fn batch_bytes_into_rows_atomic<R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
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
        self.batch_bytes_into_rows_atomic_selected(storage, batch, column, kind, rows, buffers)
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

    /// Exact upfront outer and cursor work-frame demand for [`SqlTransaction::batch_bytes_into_rows_atomic_with_frames`].
    #[must_use]
    pub fn batch_bytes_into_rows_atomic_frame_demand<R: Send + Sync + 'static>()
    -> PreparedSqlFrameDemand {
        let factory = build_tx_batch_bytes_with_frames_factory::<R>(None);
        let outer_layouts = Effect::<
            PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
            SqlError,
            R,
        >::stored_exit_future_with_context_layouts(&factory);
        let cursor_layouts = batch_cursor_layouts(batch_cursor::<R, BatchBytesDestination>);
        PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts)
    }

    /// Exact upfront recipe-pool demand for [`SqlTransaction::batch_bytes_into_rows_atomic_with_frames`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn batch_bytes_into_rows_atomic_recipe_demand<R: Send + Sync + 'static>()
    -> Result<PreparedSqlRecipeDemand, MemoryError> {
        let factory = build_tx_batch_bytes_with_frames_factory::<R>(None);
        recipe_demand_with_capture(&factory, Layout::new::<BatchInput>())
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlTransaction::batch_bytes_into_rows_atomic`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn batch_bytes_into_rows_atomic_demand<R: Send + Sync + 'static>()
    -> Result<PreparedSqlOperationDemand, MemoryError> {
        let factory = build_tx_batch_bytes_selected_factory::<R>(None);
        operation_demand_with_capture::<
            PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
            R,
            _,
            _,
        >(&factory, Layout::new::<BatchInput>())
    }

    /// Construct the nested text/blob batch with its outer future and
    /// completion in selected run frames, returning their exact layouts.
    pub fn batch_bytes_into_rows_atomic_with_frames<R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        batch: PreparedSqlBatch,
        column: crate::ColumnKey,
        kind: PreparedSqlBytesKind,
        rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>>,
        buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    ) -> PreparedSqlBatchEffect<effect::memory::BufferLease<'static>, R> {
        let batch = storage.capture(BatchInput::new(Some(batch)));
        let (state, refusal) = match batch {
            Ok(batch) => (
                Some((self.clone(), batch, column, kind, rows, buffers)),
                None,
            ),
            Err(error) => (None, Some(error)),
        };
        let cursor_layouts = batch_cursor_layouts(batch_cursor::<R, BatchBytesDestination>);
        let factory = build_tx_batch_bytes_with_frames_factory::<R>(state);
        let (program, outer_layouts) = contextual_sql_with_storage(storage, factory, refusal);
        (
            program,
            PreparedSqlFrameDemand::new(outer_layouts, cursor_layouts),
        )
    }

    /// Assemble the byte batch under a savepoint with the existing transaction's visibility.
    fn batch_bytes_into_rows_atomic_selected<R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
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
        let batch = match storage.capture(BatchInput::new(Some(batch))) {
            Ok(batch) => batch,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_tx_batch_bytes_selected_factory::<R>(Some((
            self.clone(),
            batch,
            column,
            kind,
            rows,
            buffers,
        )));
        contextual_sql_with_storage(storage, factory, None).0
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlTransaction::savepoint`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn savepoint_demand<F, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        F: Fn(Self) -> Effect<A, SqlError, R> + Send + Sync + 'static,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_tx_savepoint_factory::<A, R>(None);
        operation_demand_with_capture::<A, R, _, _>(&factory, Layout::new::<F>())
    }

    /// Run a nested savepoint and join rollback/release on any body failure.
    pub fn savepoint<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        body: impl Fn(Self) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    ) -> Effect<A, SqlError, R> {
        let body = match CapturedTransactionBody::capture(storage, body) {
            Ok(body) => body,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_tx_savepoint_factory::<A, R>(Some((self.session.clone(), body)));
        contextual_sql_with_storage(storage, factory, None).0
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlTransaction::savepoint_once`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn savepoint_once_demand<F, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        F: FnOnce(Self) -> Effect<A, SqlError, R> + Send + 'static,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_tx_savepoint_once_factory::<A, R>(None);
        operation_demand_with_capture::<A, R, _, _>(
            &factory,
            CapturedTransactionOnceBody::<A, R>::capture_layout::<F>(),
        )
    }

    /// Transfer one savepoint callback and its captures without a hidden Clone requirement.
    /// Its one-use ownership delegates the same checked frame and settlement path.
    pub fn savepoint_once<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        body: impl FnOnce(Self) -> Effect<A, SqlError, R> + Send + 'static,
    ) -> Effect<A, SqlError, R> {
        let body = match CapturedTransactionOnceBody::capture(storage, body) {
            Ok(body) => body,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_tx_savepoint_once_factory::<A, R>(Some((self.session.clone(), body)));
        contextual_sql_with_storage(storage, factory, None).0
    }

    /// Exact upfront work-frame and recipe-frame demand for [`SqlTransaction::native`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn native_demand<F, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        F: for<'a> Fn(&'a mut sqlx::TursoConnection) -> crate::NativeFuture<'a, A>
            + Send
            + Sync
            + 'static,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_session_native_factory::<A, R>(None);
        operation_demand_with_capture::<A, R, _, _>(&factory, Layout::new::<F>())
    }

    /// Borrow the native frame only within a checked async callback; no unrestricted handle escapes.
    pub fn native<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        body: impl for<'a> Fn(&'a mut sqlx::TursoConnection) -> crate::NativeFuture<'a, A>
        + Send
        + Sync
        + 'static,
    ) -> Effect<A, SqlError, R> {
        session_native(self.session.clone(), storage, body)
    }

    /// Execute a compile-time-checked `sqlx::query!` / `sqlx::Execute` statement directly inside
    /// this active transaction without bypassing transaction ownership or cleanup guarantees.
    pub fn execute_checked<Q, R>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        make_query: impl Fn() -> Q + Send + Sync + 'static,
    ) -> Effect<sqlx::TursoQueryResult, SqlError, R>
    where
        Q: sqlx::Execute<'static, Turso> + Send + 'static,
        R: Send + Sync + 'static,
    {
        let make_query = Arc::new(make_query);
        session_native(self.session.clone(), storage, move |conn| {
            let make_query = Arc::clone(&make_query);
            Box::pin(async move {
                use sqlx::Executor;
                conn.execute(make_query()).await.map_err(SqlError::Provider)
            })
        })
    }

    /// Fetch exactly one row from a compile-time-checked `sqlx::query!` / `sqlx::query_as!` query
    /// directly inside this active transaction.
    pub fn fetch_one_checked<F, A, R>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        make_query: impl Fn() -> sqlx::query::Map<'static, Turso, F, sqlx::TursoArguments>
        + Send
        + Sync
        + 'static,
    ) -> Effect<A, SqlError, R>
    where
        F: FnMut(sqlx::TursoRow) -> Result<A, sqlx::Error> + Send + 'static,
        A: Send + Unpin + 'static,
        R: Send + Sync + 'static,
    {
        let make_query = Arc::new(make_query);
        session_native(self.session.clone(), storage, move |conn| {
            let make_query = Arc::clone(&make_query);
            Box::pin(async move {
                make_query()
                    .fetch_one(conn)
                    .await
                    .map_err(map_checked_fetch_error)
            })
        })
    }

    /// Fetch an optional row from a compile-time-checked `sqlx::query!` / `sqlx::query_as!` query
    /// directly inside this active transaction.
    pub fn fetch_optional_checked<F, A, R>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        make_query: impl Fn() -> sqlx::query::Map<'static, Turso, F, sqlx::TursoArguments>
        + Send
        + Sync
        + 'static,
    ) -> Effect<Option<A>, SqlError, R>
    where
        F: FnMut(sqlx::TursoRow) -> Result<A, sqlx::Error> + Send + 'static,
        A: Send + Unpin + 'static,
        R: Send + Sync + 'static,
    {
        let make_query = Arc::new(make_query);
        session_native(self.session.clone(), storage, move |conn| {
            let make_query = Arc::clone(&make_query);
            Box::pin(async move {
                make_query()
                    .fetch_optional(conn)
                    .await
                    .map_err(SqlError::Provider)
            })
        })
    }

    /// Fetch all rows from a compile-time-checked `sqlx::query!` / `sqlx::query_as!` query directly
    /// inside this active transaction.
    pub fn fetch_all_checked<F, A, R>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        make_query: impl Fn() -> sqlx::query::Map<'static, Turso, F, sqlx::TursoArguments>
        + Send
        + Sync
        + 'static,
    ) -> Effect<Vec<A>, SqlError, R>
    where
        F: FnMut(sqlx::TursoRow) -> Result<A, sqlx::Error> + Send + 'static,
        A: Send + Unpin + 'static,
        R: Send + Sync + 'static,
    {
        let make_query = Arc::new(make_query);
        session_native(self.session.clone(), storage, move |conn| {
            let make_query = Arc::clone(&make_query);
            Box::pin(async move {
                make_query()
                    .fetch_all(conn)
                    .await
                    .map_err(SqlError::Provider)
            })
        })
    }
}

/// Map `sqlx::Error::RowNotFound` to `SqlError::RowAbsent` while preserving all other provider errors.
fn map_checked_fetch_error(error: sqlx::Error) -> SqlError {
    if matches!(error, sqlx::Error::RowNotFound) {
        SqlError::RowAbsent
    } else {
        SqlError::Provider(error)
    }
}

/// Environment-selected SQL operations used directly inside `sql_with!/effect`! bodies.
pub struct Sql;
impl Sql {
    /// Exact upfront work-frame and recipe-frame demand for [`Sql::execute`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn execute_demand<M, S, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        R: HasSqlClient + Send + Sync + 'static,
    {
        let factory = build_sql_execute_factory::<R>(None);
        operation_demand_with_capture::<u64, R, _, _>(&factory, S::factory_layout())
    }

    /// Execute a factory or transferred statement/Result in the selected client's independent session.
    pub fn execute<M, R: HasSqlClient + Send + Sync + 'static>(
        storage: &effect::EffectConstruction<R, SqlError>,
        statement: impl StatementSource<M>,
    ) -> Effect<u64, SqlError, R> {
        let statement = match CapturedStatementFactory::capture(storage, statement) {
            Ok(statement) => statement,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_sql_execute_factory::<R>(Some(statement));
        contextual_sql_with_storage(storage, factory, None).0
    }

    /// Exact upfront work-frame and recipe-frame demand for [`Sql::query`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn query_demand<M, S, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        A: Send + 'static,
        R: HasSqlClient + Send + Sync + 'static,
    {
        let factory = build_sql_query_factory::<A, R>(None);
        operation_demand_with_capture::<crate::PreparedSqlQueryRows<A>, R, _, _>(
            &factory,
            S::factory_layout(),
        )
    }

    /// Decode a fresh or transferred statement using the selected client and original R.
    pub fn query<M, A: Send + 'static, R: HasSqlClient + Send + Sync + 'static>(
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
        memory: &crate::PreparedSqlQueryMemory<A>,
        storage: &effect::EffectConstruction<R, SqlError>,
    ) -> Effect<crate::PreparedSqlQueryRows<A>, SqlError, R> {
        let statement = match CapturedStatementFactory::capture(storage, statement) {
            Ok(statement) => statement,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let memory = match memory.try_clone() {
            Ok(memory) => memory,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_sql_query_factory::<A, R>(Some((statement, decoder, memory)));
        contextual_sql_with_storage(storage, factory, None).0
    }

    /// Exact upfront work-frame and recipe-frame demand for [`Sql::first`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn first_demand<M, S, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        A: Send + 'static,
        R: HasSqlClient + Send + Sync + 'static,
    {
        let factory = build_sql_first_factory::<A, R>(None);
        operation_demand_with_capture::<Option<A>, R, _, _>(&factory, S::factory_layout())
    }

    /// Decode one optional row from a factory or owned input; only true absence becomes `None`.
    pub fn first<M, A: Send + 'static, R: HasSqlClient + Send + Sync + 'static>(
        storage: &effect::EffectConstruction<R, SqlError>,
        statement: impl StatementSource<M>,
        decoder: RowDecoder<A, R>,
    ) -> Effect<Option<A>, SqlError, R> {
        let statement = match CapturedStatementFactory::capture(storage, statement) {
            Ok(statement) => statement,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_sql_first_factory::<A, R>(Some((statement, decoder)));
        contextual_sql_with_storage(storage, factory, None).0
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
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
async fn run_savepoint<A: Send + 'static, R: Send + Sync + 'static>(
    session: NativeSession,
    reservation: Option<crate::kernel::SavepointReservation>,
    cleanup: Option<effect::CleanupFailures<SqlError>>,
    env: Arc<R>,
    context: NativeContext,
    body: impl FnOnce(SqlTransaction) -> Result<Effect<A, SqlError, R>, SqlError>,
) -> Exit<A, SqlError> {
    run_savepoint_async(session, reservation, cleanup, env, context, move |tx, env, context| async move {
        match catch_unwind(AssertUnwindSafe(|| body(tx))) {
            Ok(Ok(program)) => effect::effect! { run_in_context; context: context, program: program, environment: env, }.await,
            Ok(Err(error)) => error.into_exit(),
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
    let [begin_or_body, cursor, transition] = pool.try_reserve_group::<SAVEPOINT_PANIC_SLOTS>()?;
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

/// Open the admitted transaction lease in `mode`, execute the body and settle and dispose its session.
#[expect(
    clippy::too_many_arguments,
    clippy::result_large_err,
    reason = "internal helper mirrors run_transaction with explicit SqlTransactionMode and retains owned SQL diagnostics"
)]
async fn run_transaction_with_mode<A: Send + 'static, R: Send + Sync + 'static>(
    kernel: SqlKernel,
    mode: sqlx::TursoTransactionMode,
    reservation: Option<crate::kernel::PreparedSqlCallbackSessionReservation>,
    connection: Option<sqlx::pool::PoolConnection<Turso>>,
    cleanup: Option<effect::CleanupFailures<SqlError>>,
    env: Arc<R>,
    context: NativeContext,
    body: impl FnOnce(SqlTransaction) -> Result<Effect<A, SqlError, R>, SqlError>,
) -> Exit<A, SqlError> {
    run_transaction_async_with_mode(
        kernel,
        mode,
        reservation,
        connection,
        cleanup,
        env,
        context,
        move |tx, env, context| async move {
            match catch_unwind(AssertUnwindSafe(|| body(tx))) {
                Ok(Ok(program)) => effect::effect! { run_in_context; context: context, program: program, environment: env, }.await,
                Ok(Err(error)) => error.into_exit(),
                Err(panic) => Exit::Die(Defect::from_panic(panic)),
            }
        },
    )
    .await
}

/// Open the admitted transaction lease in `Immediate` mode, execute the body and settle and dispose its session.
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
    run_transaction_async_with_mode(
        kernel,
        sqlx::TursoTransactionMode::Immediate,
        reservation,
        connection,
        cleanup,
        env,
        context,
        body,
    )
    .await
}

/// Open the admitted transaction lease in `mode`, execute the body and settle and dispose its session.
#[expect(
    clippy::too_many_arguments,
    reason = "internal helper mirrors run_transaction_async with explicit SqlTransactionMode"
)]
async fn run_transaction_async_with_mode<A, R, F>(
    kernel: SqlKernel,
    mode: sqlx::TursoTransactionMode,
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
    let tx = match session.begin_direct_with_mode(mode).await {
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
/// Execute one statement factory on a scoped session or transaction frame.
fn session_execute<M, R: Send + Sync + 'static>(
    session: NativeSession,
    storage: &effect::EffectConstruction<R, SqlError>,
    statement: impl StatementSource<M>,
) -> Effect<u64, SqlError, R> {
    let factory = match CapturedStatementFactory::capture(storage, statement) {
        Ok(factory) => factory,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let factory = build_session_execute_factory::<R>(Some((session, factory)));
    contextual_sql_with_storage(storage, factory, None).0
}
/// Decode rows on a transaction/session frame without opening another lease.
fn session_query<M, A: Send + 'static, R: Send + Sync + 'static>(
    session: &NativeSession,
    statement: impl StatementSource<M>,
    decoder: RowDecoder<A, R>,
    memory: &crate::PreparedSqlQueryMemory<A>,
    storage: &effect::EffectConstruction<R, SqlError>,
) -> Effect<crate::PreparedSqlQueryRows<A>, SqlError, R> {
    let factory = {
        let statement = match CapturedStatementFactory::capture(storage, statement) {
            Ok(statement) => statement,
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
        build_session_query_factory::<A, R>(Some((session, statement, decoder, memory)))
    };
    contextual_sql_with_storage(storage, factory, None).0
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
    let read_storage = match storage.try_clone() {
        Ok(read_storage) => read_storage,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let source = stream! {
        pull: acquire,
        read: move |resource| {
            let decoder = match decoder.try_clone() {
                Ok(decoder) => decoder,
                Err(error) => return Effect::construction_refused(&read_storage, error),
            };
            effect_future! {
                exit_with_context; storage: &read_storage, body: move |env, context| {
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
                release_prepared_exit_future;
                body: move |_| async move {
                    owner.close().await
                },
                on_capacity: SqlError::Memory,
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
            /// Exact upfront work-frame and recipe-frame demand for `first`.
            ///
            /// # Errors
            /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
            pub fn first_demand<M, S, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
            where
                S: StatementSource<M>,
                A: Send + 'static,
                R: Send + Sync + 'static,
            {
                let factory = build_session_first_factory::<A, R>(None);
                operation_demand_with_capture::<Option<A>, R, _, _>(&factory, S::factory_layout())
            }
            /// Decode only one optional native row under this frame; `NULL`/type failures remain errors.
            pub fn first<M, A: Send + 'static, R: Send + Sync + 'static>(
                &self,
                storage: &effect::EffectConstruction<R, SqlError>,
                statement: impl StatementSource<M>,
                decoder: RowDecoder<A, R>,
            ) -> Effect<Option<A>, SqlError, R> {
                session_first(self.session.clone(), storage, statement, decoder)
            }
            /// Exact upfront work-frame and recipe-frame demand for `scalar`.
            ///
            /// # Errors
            /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
            pub fn scalar_demand<M, S, T, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
            where
                S: StatementSource<M>,
                T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
                R: Send + Sync + 'static,
            {
                let factory = build_session_scalar_factory::<T, R>(None);
                operation_demand_with_capture::<T, R, _, _>(&factory, S::factory_layout())
            }
            /// Decode a required native scalar from ordinal zero; absent rows remain `RowAbsent`.
            pub fn scalar<M, T, R>(
                &self,
                storage: &effect::EffectConstruction<R, SqlError>,
                statement: impl StatementSource<M>,
            ) -> Effect<T, SqlError, R>
            where T: Send + 'static + Type<Turso>, for<'a> T: Decode<'a, Turso>, R: Send + Sync + 'static {
                session_scalar(self.session.clone(), storage, statement)
            }
            /// Incrementally fold native rows without buffering; the enclosing scope retains the lease.
            pub fn fold_rows<M, A, S, R>(&self, storage: &effect::EffectConstruction<R,SqlError>, execution: &effect::PreparedScopedExecution<SqlError>, statement: impl StatementSource<M>, decoder: RowDecoder<A, R>, initial: impl Fn() -> S + Send + Sync + 'static, step: impl Fn(S, A) -> Result<S, SqlError> + Send + Sync + 'static) -> Effect<S, SqlError, R>
            where A: Send + 'static, S: Send + 'static, R: Send + Sync + 'static {
                let step_storage = match storage.try_clone() {
                    Ok(step_storage) => step_storage,
                    Err(error) => return Effect::construction_refused(storage, error),
                };
                sql! {
                    fold_effect;
                    storage: storage, execution: execution,
                    client: self,
                    statement: statement,
                    decoder: decoder,
                    initial: initial,
                    step: move |state, row| effect_from_result! { once; storage: &step_storage, result: step(state, row), },
                }
            }
            /// Fold rows through core Stream/Sink and the selected R; row callbacks cannot reopen this live cursor frame.
            pub fn fold_rows_effect<M, A, S, R>(&self, storage: &effect::EffectConstruction<R,SqlError>, execution: &effect::PreparedScopedExecution<SqlError>, statement: impl StatementSource<M>, decoder: RowDecoder<A, R>, initial: impl Fn() -> S + Send + Sync + 'static, step: impl Fn(S, A) -> Effect<S, SqlError, R> + Send + Sync + 'static) -> Effect<S, SqlError, R>
            where A: Send + 'static, S: Send + 'static, R: Send + Sync + 'static { session_fold(storage,execution,self.session.clone(), statement, decoder, initial, step) }
            /// Exact upfront work-frame and recipe-frame demand for `batch`.
            ///
            /// # Errors
            /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
            pub fn batch_demand<F, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
            where
                F: Fn() -> Result<Vec<SqlStatement>, SqlError> + Send + Sync + 'static,
                R: Send + Sync + 'static,
            {
                let factory = build_session_batch_factory::<R>(None);
                operation_demand_with_capture::<Vec<BatchResult>, R, _, _>(&factory, Layout::new::<F>())
            }
            /// Run ordered native statement/result sets on this frame; atomicity comes only from its enclosing transaction.
            pub fn batch<R: Send + Sync + 'static>(
                &self,
                storage: &effect::EffectConstruction<R, SqlError>,
                statements: impl Fn() -> Result<Vec<SqlStatement>, SqlError> + Send + Sync + 'static,
            ) -> Effect<Vec<BatchResult>, SqlError, R> {
                session_batch(self.session.clone(), storage, statements)
            }
        }
    };
}
scoped_operations!(SqlSession);
scoped_operations!(SqlTransaction);

impl SqlSession {
    /// Exact upfront work-frame and recipe-frame demand for [`SqlSession::query`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn query_demand<M, S, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_session_query_factory::<A, R>(None);
        operation_demand_with_capture::<crate::PreparedSqlQueryRows<A>, R, _, _>(
            &factory,
            S::factory_layout(),
        )
    }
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
    /// Exact upfront work-frame and recipe-frame demand for [`SqlSession::native`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn native_demand<F, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        F: for<'a> Fn(&'a mut sqlx::TursoConnection) -> crate::NativeFuture<'a, A>
            + Send
            + Sync
            + 'static,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_session_native_factory::<A, R>(None);
        operation_demand_with_capture::<A, R, _, _>(&factory, Layout::new::<F>())
    }
    /// Execute a checked `SQLx`/native callback under a lifetime-bound exclusive connection borrow.
    pub fn native<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        body: impl for<'a> Fn(&'a mut sqlx::TursoConnection) -> crate::NativeFuture<'a, A>
        + Send
        + Sync
        + 'static,
    ) -> Effect<A, SqlError, R> {
        session_native(self.session.clone(), storage, body)
    }

    /// Execute a compile-time-checked `sqlx::query!` / `sqlx::Execute` statement directly inside
    /// this active session.
    pub fn execute_checked<Q, R>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        make_query: impl Fn() -> Q + Send + Sync + 'static,
    ) -> Effect<sqlx::TursoQueryResult, SqlError, R>
    where
        Q: sqlx::Execute<'static, Turso> + Send + 'static,
        R: Send + Sync + 'static,
    {
        let make_query = Arc::new(make_query);
        session_native(self.session.clone(), storage, move |conn| {
            let make_query = Arc::clone(&make_query);
            Box::pin(async move {
                use sqlx::Executor;
                conn.execute(make_query()).await.map_err(SqlError::Provider)
            })
        })
    }

    /// Fetch exactly one row from a compile-time-checked `sqlx::query!` / `sqlx::query_as!` query
    /// directly inside this active session.
    pub fn fetch_one_checked<F, A, R>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        make_query: impl Fn() -> sqlx::query::Map<'static, Turso, F, sqlx::TursoArguments>
        + Send
        + Sync
        + 'static,
    ) -> Effect<A, SqlError, R>
    where
        F: FnMut(sqlx::TursoRow) -> Result<A, sqlx::Error> + Send + 'static,
        A: Send + Unpin + 'static,
        R: Send + Sync + 'static,
    {
        let make_query = Arc::new(make_query);
        session_native(self.session.clone(), storage, move |conn| {
            let make_query = Arc::clone(&make_query);
            Box::pin(async move {
                make_query()
                    .fetch_one(conn)
                    .await
                    .map_err(map_checked_fetch_error)
            })
        })
    }

    /// Fetch an optional row from a compile-time-checked `sqlx::query!` / `sqlx::query_as!` query
    /// directly inside this active session.
    pub fn fetch_optional_checked<F, A, R>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        make_query: impl Fn() -> sqlx::query::Map<'static, Turso, F, sqlx::TursoArguments>
        + Send
        + Sync
        + 'static,
    ) -> Effect<Option<A>, SqlError, R>
    where
        F: FnMut(sqlx::TursoRow) -> Result<A, sqlx::Error> + Send + 'static,
        A: Send + Unpin + 'static,
        R: Send + Sync + 'static,
    {
        let make_query = Arc::new(make_query);
        session_native(self.session.clone(), storage, move |conn| {
            let make_query = Arc::clone(&make_query);
            Box::pin(async move {
                make_query()
                    .fetch_optional(conn)
                    .await
                    .map_err(SqlError::Provider)
            })
        })
    }

    /// Fetch all rows from a compile-time-checked `sqlx::query!` / `sqlx::query_as!` query directly
    /// inside this active session.
    pub fn fetch_all_checked<F, A, R>(
        &self,
        storage: &effect::EffectConstruction<R, SqlError>,
        make_query: impl Fn() -> sqlx::query::Map<'static, Turso, F, sqlx::TursoArguments>
        + Send
        + Sync
        + 'static,
    ) -> Effect<Vec<A>, SqlError, R>
    where
        F: FnMut(sqlx::TursoRow) -> Result<A, sqlx::Error> + Send + 'static,
        A: Send + Unpin + 'static,
        R: Send + Sync + 'static,
    {
        let make_query = Arc::new(make_query);
        session_native(self.session.clone(), storage, move |conn| {
            let make_query = Arc::clone(&make_query);
            Box::pin(async move {
                make_query()
                    .fetch_all(conn)
                    .await
                    .map_err(SqlError::Provider)
            })
        })
    }
}
impl SqlClient {
    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::with_session`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn with_session_demand<F, A, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        F: Fn(SqlSession) -> Effect<A, SqlError, R> + Send + Sync + 'static,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_client_session_factory::<A, R>(None);
        operation_demand_with_capture::<A, R, _, _>(&factory, Layout::new::<F>())
    }
    /// Run an Effect under one fresh ordinary session and await its close on every complete exit.
    pub fn with_session<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        body: impl Fn(SqlSession) -> Effect<A, SqlError, R> + Send + Sync + 'static,
    ) -> Effect<A, SqlError, R> {
        let body = match self
            .recipes()
            .and_then(|recipes| CapturedSessionBody::capture_in_pool(recipes, body))
        {
            Ok(body) => body,
            Err(error) => return self.construction_refused(error),
        };
        let factory = build_client_session_factory::<A, R>(Some((self.kernel.clone(), body)));
        self.contextual_in(factory, None).0
    }
    /// Exact upfront work-frame and recipe-frame demand for [`SqlClient::with_native_session`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn with_native_session_demand<Acquire, F, Body, A, R>()
    -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        Acquire: Fn() -> F + Send + Sync + 'static,
        F: Future<Output = Result<sqlx::TursoConnection, SqlError>> + Send + 'static,
        Body: Fn(SqlSession) -> Effect<A, SqlError, R> + Send + Sync + 'static,
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let factory = build_client_native_session_factory::<A, R, F>(None);
        operation_demand_with_capture::<A, R, _, _>(&factory, Layout::new::<(Acquire, Body)>())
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
        let captured = match self
            .recipes()
            .and_then(|recipes| CapturedNativeSession::capture_in_pool(recipes, acquire, body))
        {
            Ok(captured) => captured,
            Err(error) => return self.construction_refused(error),
        };
        let factory = build_client_native_session_factory::<A, R, F>(Some(captured));
        self.contextual_in(factory, None).0
    }
}
impl Sql {
    /// Exact upfront work-frame and recipe-frame demand for [`Sql::scalar`].
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined capture and recipe layout overflows.
    pub fn scalar_demand<M, S, T, R>() -> Result<PreparedSqlOperationDemand, MemoryError>
    where
        S: StatementSource<M>,
        T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
        R: HasSqlClient + Send + Sync + 'static,
    {
        let factory = build_sql_scalar_factory::<T, R>(None);
        operation_demand_with_capture::<T, R, _, _>(&factory, S::factory_layout())
    }
    /// Read a required scalar from a factory or transferred input through the selected capability.
    pub fn scalar<M, T, R>(
        storage: &effect::EffectConstruction<R, SqlError>,
        statement: impl StatementSource<M>,
    ) -> Effect<T, SqlError, R>
    where
        T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
        R: HasSqlClient + Send + Sync + 'static,
    {
        let statement = match CapturedStatementFactory::capture(storage, statement) {
            Ok(statement) => statement,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_sql_scalar_factory::<T, R>(Some(statement));
        contextual_sql_with_storage(storage, factory, None).0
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
    storage: &effect::EffectConstruction<R, SqlError>,
    body: impl for<'a> Fn(&'a mut sqlx::TursoConnection) -> crate::NativeFuture<'a, A>
    + Send
    + Sync
    + 'static,
) -> Effect<A, SqlError, R> {
    let body = match CapturedNativeCallback::capture(storage, body) {
        Ok(body) => body,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let factory = build_session_native_factory::<A, R>(Some((session, body)));
    contextual_sql_with_storage(storage, factory, None).0
}

/// Read one required native scalar on a scoped frame without nested `bind` or `RowDecoder` hops.
fn session_scalar<M, T, R>(
    session: NativeSession,
    storage: &effect::EffectConstruction<R, SqlError>,
    statement: impl StatementSource<M>,
) -> Effect<T, SqlError, R>
where
    T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
    R: Send + Sync + 'static,
{
    let statement = match CapturedStatementFactory::capture(storage, statement) {
        Ok(statement) => statement,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let factory = build_session_scalar_factory::<T, R>(Some((session, statement)));
    contextual_sql_with_storage(storage, factory, None).0
}

/// Read one optional native row on a scoped frame while preserving original validation context.
fn session_first<M, A: Send + 'static, R: Send + Sync + 'static>(
    session: NativeSession,
    storage: &effect::EffectConstruction<R, SqlError>,
    statement: impl StatementSource<M>,
    decoder: RowDecoder<A, R>,
) -> Effect<Option<A>, SqlError, R> {
    let statement = match CapturedStatementFactory::capture(storage, statement) {
        Ok(statement) => statement,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let factory = build_session_first_factory::<A, R>(Some((session, statement, decoder)));
    contextual_sql_with_storage(storage, factory, None).0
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
    storage: &effect::EffectConstruction<R, SqlError>,
    statements: impl Fn() -> Result<Vec<SqlStatement>, SqlError> + Send + Sync + 'static,
) -> Effect<Vec<BatchResult>, SqlError, R> {
    let statements = match CapturedBatchStatements::capture(storage, statements) {
        Ok(statements) => statements,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let factory = build_session_batch_factory::<R>(Some((session, statements)));
    contextual_sql_with_storage(storage, factory, None).0
}

// ============================================================================
// Shared factory builders backing runtime SQL Effects and zero-probe demands.
// ============================================================================

/// Shared parameters for client atomic typed-row query factories.
type ClientQueryRowsState<A, R> = (
    SqlKernel,
    CapturedStatementFactory,
    RowDecoder<A, R>,
    Arc<PreparedSqlRowsPool<A>>,
);

/// Shared parameters for client atomic typed-row batch factories.
type ClientBatchRowsState<A, R> = (
    SqlKernel,
    SharedFrameValue<BatchInput>,
    RowDecoder<A, R>,
    Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
);

/// Shared parameters for client ordinary query factories.
type ClientQueryState<A, R> = (
    SqlKernel,
    CapturedStatementFactory,
    RowDecoder<A, R>,
    crate::PreparedSqlQueryMemory<A>,
);

/// Shared parameters for transaction atomic typed-row query factories.
type TxQueryRowsState<A, R> = (
    SqlTransaction,
    CapturedStatementFactory,
    RowDecoder<A, R>,
    Arc<PreparedSqlRowsPool<A>>,
);

/// Shared parameters for transaction atomic typed-row batch factories.
type TxBatchRowsState<A, R> = (
    SqlTransaction,
    SharedFrameValue<BatchInput>,
    RowDecoder<A, R>,
    Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<A>>>,
);

/// Shared parameters for session ordinary query factories.
type SessionQueryState<A, R> = (
    NativeSession,
    CapturedStatementFactory,
    RowDecoder<A, R>,
    crate::PreparedSqlQueryMemory<A>,
);

/// Shared parameters for client atomic byte-query factories.
type ClientQueryBytesState = (
    SqlKernel,
    CapturedStatementFactory,
    crate::ColumnKey,
    PreparedSqlBytesKind,
    Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
    Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
);

/// Shared parameters for client atomic byte-batch factories.
type ClientBatchBytesState = (
    SqlKernel,
    SharedFrameValue<BatchInput>,
    crate::ColumnKey,
    PreparedSqlBytesKind,
    Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>>,
    Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
);

/// Shared parameters for transaction atomic byte-query factories.
type TxQueryBytesState = (
    SqlTransaction,
    CapturedStatementFactory,
    crate::ColumnKey,
    PreparedSqlBytesKind,
    Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
    Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
);

/// Shared parameters for transaction atomic byte-batch factories.
type TxBatchBytesState = (
    SqlTransaction,
    SharedFrameValue<BatchInput>,
    crate::ColumnKey,
    PreparedSqlBytesKind,
    Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>>,
    Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
);

/// Shared factory builder for [`SqlClient::query_into_rows_atomic_with_frames`] and its demand calculators.
fn build_client_query_rows_with_frames_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<ClientQueryRowsState<A, R>>,
) -> impl demand_math::ContextFutureFactory<PreparedSqlRows<A>, SqlError, R> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state.as_ref().map(|(kernel, statement, decoder, rows)| {
            (
                kernel.clone(),
                statement.try_clone(),
                decoder.try_clone(),
                rows.clone(),
            )
        });
        async move {
            let Some((kernel, statement, decoder, rows)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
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
                let decoder = match decoder {
                    Ok(decoder) => decoder,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if !decoder.has_borrowed_decoder_with_env() {
                    return Exit::Fail(SqlError::Decode(crate::RowError::MissingBorrowedDecoder));
                }
                let connection = match acquire_transaction_connection(&kernel, cancellation).await {
                    Ok(value) => value,
                    Err(exit) => return exit,
                };
                let first = match kernel.reserve_optional_rows() {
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
                let reservation = match kernel.reserve_optional_callback_session() {
                    Ok(value) => value,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let cleanup = match kernel.reserve_optional_cleanup() {
                    Ok(value) => value,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let statement = match statement.call() {
                    Ok(statement) => statement,
                    Err(error) => return error.into_exit(),
                };
                run_transaction_async(
                    kernel,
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
    }
}

/// Shared factory builder for [`SqlClient::query_into_rows_atomic`] and its demand calculator.
fn build_client_query_rows_selected_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<ClientQueryRowsState<A, R>>,
) -> impl demand_math::ContextFutureFactory<PreparedSqlRows<A>, SqlError, R> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state.as_ref().map(|(kernel, statement, decoder, rows)| {
            (
                kernel.clone(),
                statement.try_clone(),
                decoder.try_clone(),
                rows.clone(),
            )
        });
        async move {
            let Some((kernel, statement, decoder, rows)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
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
                let decoder = match decoder {
                    Ok(decoder) => decoder,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if !decoder.has_borrowed_decoder_with_env() {
                    return Exit::Fail(SqlError::Decode(crate::RowError::MissingBorrowedDecoder));
                }
                let connection = match acquire_prepared_connection(&kernel, cancellation).await {
                    Ok(value) => value,
                    Err(exit) => return exit,
                };
                let builder = match rows.reserve() {
                    Ok(builder) => builder,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let reservation = match kernel.reserve_optional_callback_session() {
                    Ok(value) => value,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let first = match kernel.reserve_optional_rows() {
                    Ok(value) => value,
                    Err(error) => return error.into_exit(),
                };
                let cleanup = match kernel.reserve_optional_cleanup() {
                    Ok(value) => value,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let statement = match statement.call() {
                    Ok(statement) => statement,
                    Err(error) => return error.into_exit(),
                };
                run_transaction_async(
                    kernel,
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
    }
}

/// Shared factory builder for [`SqlClient::query_bytes_into_rows_atomic_with_frames`] and its demand calculators.
fn build_client_query_bytes_with_frames_factory<R: Send + Sync + 'static>(
    state: Option<ClientQueryBytesState>,
) -> impl demand_math::ContextFutureFactory<
    PreparedSqlRows<effect::memory::BufferLease<'static>>,
    SqlError,
    R,
> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state
            .as_ref()
            .map(|(kernel, statement, column, kind, rows, buffers)| {
                (
                    kernel.clone(),
                    statement.try_clone(),
                    column.try_clone(),
                    *kind,
                    rows.clone(),
                    buffers.clone(),
                )
            });
        async move {
            let Some((kernel, statement, column, kind, rows, buffers)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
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
                let connection = match acquire_transaction_connection(&kernel, cancellation).await {
                    Ok(value) => value,
                    Err(exit) => return exit,
                };
                let first = match kernel.reserve_optional_rows() {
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
                let reservation = match kernel.reserve_optional_callback_session() {
                    Ok(value) => value,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let cleanup = match kernel.reserve_optional_cleanup() {
                    Ok(value) => value,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let statement = match statement.call() {
                    Ok(statement) => statement,
                    Err(error) => return error.into_exit(),
                };
                run_transaction_async(
                    kernel,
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
    }
}

/// Shared factory builder for [`SqlClient::query_bytes_into_rows_atomic`] and its demand calculator.
fn build_client_query_bytes_selected_factory<R: Send + Sync + 'static>(
    state: Option<ClientQueryBytesState>,
) -> impl demand_math::ContextFutureFactory<
    PreparedSqlRows<effect::memory::BufferLease<'static>>,
    SqlError,
    R,
> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state
            .as_ref()
            .map(|(kernel, statement, column, kind, rows, buffers)| {
                (
                    kernel.clone(),
                    statement.try_clone(),
                    column.try_clone(),
                    *kind,
                    rows.clone(),
                    buffers.clone(),
                )
            });
        async move {
            let Some((kernel, statement, column, kind, rows, buffers)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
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
                let connection = match acquire_prepared_connection(&kernel, cancellation).await {
                    Ok(value) => value,
                    Err(exit) => return exit,
                };
                let destinations = match PreparedBytesDestinations::reserve(&rows, &buffers) {
                    Ok(value) => value,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let reservation = match kernel.reserve_optional_callback_session() {
                    Ok(value) => value,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let first = match kernel.reserve_optional_rows() {
                    Ok(value) => value,
                    Err(error) => return error.into_exit(),
                };
                let cleanup = match kernel.reserve_optional_cleanup() {
                    Ok(value) => value,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                let statement = match statement.call() {
                    Ok(statement) => statement,
                    Err(error) => return error.into_exit(),
                };
                run_transaction_async(
                    kernel,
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
    }
}

/// Shared factory builder for [`SqlClient::batch_into_rows_atomic_with_frames`] and its demand calculators.
fn build_client_batch_rows_with_frames_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<ClientBatchRowsState<A, R>>,
) -> impl demand_math::ContextFutureFactory<PreparedSqlRows<PreparedSqlBatchItem<A>>, SqlError, R> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state.as_ref().map(|(kernel, batch, decoder, rows)| {
            (
                kernel.clone(),
                batch.try_clone(),
                decoder.try_clone(),
                rows.clone(),
            )
        });
        async move {
            let Some((kernel, batch, decoder, rows)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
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
            let connection = match acquire_transaction_connection(&kernel, cancellation).await {
                Ok(connection) => connection,
                Err(exit) => return exit,
            };
            #[expect(
                clippy::result_large_err,
                reason = "retains owned SQL diagnostics without an extra heap allocation"
            )]
            let input = (|| {
                let first = reserve_batch_first_row(batch, &kernel, Some(needs_row))?;
                let frames =
                    reserve_batch_cursor(&context, batch_cursor::<R, BatchRowsDestination<A, R>>)
                        .map_err(SqlError::Memory)?;
                let builder = rows.reserve().map_err(SqlError::Memory)?;
                let reservation = kernel
                    .reserve_optional_callback_session()
                    .map_err(SqlError::Memory)?;
                let cleanup = kernel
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
                kernel,
                connection,
                frames,
                (batch, destination, reservation, first, cleanup),
                env,
                context,
                batch_cursor::<R, _>,
            )
            .await
        }
    }
}

/// Shared factory builder for [`SqlClient::batch_into_rows_atomic`] and its demand calculator.
fn build_client_batch_rows_selected_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<ClientBatchRowsState<A, R>>,
) -> impl demand_math::ContextFutureFactory<PreparedSqlRows<PreparedSqlBatchItem<A>>, SqlError, R> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state.as_ref().map(|(kernel, batch, decoder, rows)| {
            let early = kernel.early_checkout_configured();
            let admission = match context.cancellation() {
                Err(error) => Exit::Fail(SqlError::Memory(error)),
                Ok(cancellation) if cancellation.is_requested() => Exit::Interrupted,
                Ok(_) if !decoder.has_borrowed_decoder_with_env() => {
                    Exit::Fail(SqlError::Decode(crate::RowError::MissingBorrowedDecoder))
                }
                Ok(_) if early => match batch_needs_row(batch.value()) {
                    Ok(needs_row) => Exit::Success(either::Either::Left(needs_row)),
                    Err(error) => Exit::Fail(error),
                },
                Ok(_) => {
                    match prepare_batch_input_with_session(batch.value(), rows, kernel, None) {
                        Ok(input) => Exit::Success(either::Either::Right(input)),
                        Err(error) => Exit::Fail(error),
                    }
                }
            };
            (
                kernel.clone(),
                admission,
                decoder.try_clone(),
                if early {
                    batch.try_clone().map(Some)
                } else {
                    Ok(None)
                },
                rows.clone(),
            )
        });
        async move {
            let Some((kernel, admission, decoder, selected_batch, rows)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let admission = match admission.into_failure() {
                Ok(value) => value,
                Err(exit) => return exit,
            };
            let decoder = match decoder {
                Ok(decoder) => decoder,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let selected_batch = match selected_batch {
                Ok(value) => value,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let (connection, prepared) = match (selected_batch, admission) {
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
                    return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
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
    }
}

/// Shared factory builder for [`SqlClient::batch_bytes_into_rows_atomic_with_frames`] and its demand calculators.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_client_batch_bytes_with_frames_factory<R: Send + Sync + 'static>(
    state: Option<ClientBatchBytesState>,
) -> impl demand_math::ContextFutureFactory<
    PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
    SqlError,
    R,
> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state
            .as_ref()
            .map(|(kernel, batch, column, kind, rows, buffers)| {
                (
                    kernel.clone(),
                    batch.try_clone(),
                    column.try_clone(),
                    *kind,
                    rows.clone(),
                    buffers.clone(),
                )
            });
        async move {
            let Some((kernel, batch, column, kind, rows, buffers)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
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
            let connection = match acquire_transaction_connection(&kernel, cancellation).await {
                Ok(connection) => connection,
                Err(exit) => return exit,
            };
            let input = (|| {
                let first = reserve_batch_first_row(batch, &kernel, Some(needs_row))?;
                let frames =
                    reserve_batch_cursor(&context, batch_cursor::<R, BatchBytesDestination>)
                        .map_err(SqlError::Memory)?;
                let destination = BatchBytesDestination::reserve(&rows, &buffers, column, kind)
                    .map_err(SqlError::Memory)?;
                let reservation = kernel
                    .reserve_optional_callback_session()
                    .map_err(SqlError::Memory)?;
                let cleanup = kernel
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
                kernel,
                connection,
                frames,
                (batch, destination, reservation, first, cleanup),
                env,
                context,
                batch_cursor::<R, _>,
            )
            .await
        }
    }
}

/// Shared factory builder for [`SqlClient::batch_bytes_into_rows_atomic`] and its demand calculator.
fn build_client_batch_bytes_selected_factory<R: Send + Sync + 'static>(
    state: Option<ClientBatchBytesState>,
) -> impl demand_math::ContextFutureFactory<
    PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
    SqlError,
    R,
> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state
            .as_ref()
            .map(|(kernel, batch, column, kind, rows, buffers)| {
                let early = kernel.early_checkout_configured();
                let admission = match context.cancellation() {
                    Err(error) => Exit::Fail(SqlError::Memory(error)),
                    Ok(cancellation) if cancellation.is_requested() => Exit::Interrupted,
                    Ok(_) if early => match batch_needs_row(batch.value()) {
                        Ok(needs_row) => Exit::Success(either::Either::Left(needs_row)),
                        Err(error) => Exit::Fail(error),
                    },
                    Ok(_) => match column.try_clone() {
                        Err(error) => Exit::Fail(SqlError::Memory(error)),
                        Ok(column) => {
                            match BatchBytesDestination::reserve(rows, buffers, column, *kind) {
                                Err(error) => Exit::Fail(SqlError::Memory(error)),
                                Ok(destination) => match finish_bytes_batch_admission(
                                    batch.value(),
                                    kernel,
                                    destination,
                                    None,
                                )
                                .into_failure()
                                {
                                    Ok(prepared) => Exit::Success(either::Either::Right(prepared)),
                                    Err(exit) => exit,
                                },
                            }
                        }
                    },
                };
                (
                    kernel.clone(),
                    admission,
                    if early {
                        batch.try_clone().map(Some)
                    } else {
                        Ok(None)
                    },
                    column.try_clone(),
                    *kind,
                    rows.clone(),
                    buffers.clone(),
                )
            });
        async move {
            let Some((kernel, admission, selected_batch, column, kind, rows, buffers)) = prepared
            else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let column = match column {
                Ok(column) => column,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let admission = match admission.into_failure() {
                Ok(value) => value,
                Err(exit) => return exit,
            };
            let selected_batch = match selected_batch {
                Ok(value) => value,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let (connection, prepared) = match (selected_batch, admission) {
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
                    return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
                }
            };
            run_batch_transaction(kernel, connection, prepared, env, context).await
        }
    }
}

/// Shared factory builder for [`SqlClient::execute`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_client_execute_factory<R: Send + Sync + 'static>(
    state: Option<(SqlKernel, CapturedStatementFactory)>,
) -> impl demand_math::ContextFutureFactory<u64, SqlError, R> {
    move |_, context| {
        let prepared = state
            .as_ref()
            .map(|(kernel, statement)| (kernel.clone(), statement.try_clone()));
        async move {
            let Some((kernel, statement)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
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
            run_client_execute(&kernel, move || statement.call(), cancellation).await
        }
    }
}

/// Shared factory builder for [`SqlClient::query`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_client_query_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<ClientQueryState<A, R>>,
) -> impl demand_math::ContextFutureFactory<crate::PreparedSqlQueryRows<A>, SqlError, R> {
    move |environment, context| {
        let prepared = state.as_ref().map(|(kernel, statement, decoder, memory)| {
            (
                kernel.clone(),
                statement.try_clone(),
                decoder.try_clone(),
                memory.admit(),
            )
        });
        async move {
            let Some((kernel, statement, decoder, admission)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let (statement, decoder, admission) = match (statement, decoder, admission) {
                (Ok(statement), Ok(decoder), Ok(admission)) => (statement, decoder, admission),
                (Err(error), _, _) | (_, Err(error), _) | (_, _, Err(error)) => {
                    return Exit::Fail(SqlError::Memory(error));
                }
            };
            crate::query::run(
                crate::query::QueryLease::Acquire(&kernel),
                move || statement.call(),
                &decoder,
                environment,
                context,
                admission,
            )
            .await
        }
    }
}

/// Shared factory builder for [`SqlClient::first`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_client_first_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<(SqlKernel, CapturedStatementFactory, RowDecoder<A, R>)>,
) -> impl demand_math::ContextFutureFactory<Option<A>, SqlError, R> {
    move |env, context| {
        let prepared = state.as_ref().map(|(kernel, statement, decoder)| {
            (kernel.clone(), statement.try_clone(), decoder.try_clone())
        });
        async move {
            let Some((kernel, statement, decoder)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            {
                let cancellation = match context.cancellation() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
            }
            let (statement, decoder) = match (statement, decoder) {
                (Ok(statement), Ok(decoder)) => (statement, decoder),
                (Err(error), _) | (_, Err(error)) => {
                    return Exit::Fail(SqlError::Memory(error));
                }
            };
            run_client_first(&kernel, move || statement.call(), &decoder, env, context).await
        }
    }
}

/// Shared factory builder for [`SqlClient::first_prepared_read`] and its demand calculator.
fn build_client_first_prepared_read_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<(SqlKernel, CapturedStatementFactory, RowDecoder<A, R>)>,
) -> impl demand_math::ContextFutureFactory<Option<A>, SqlError, R> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state.as_ref().map(|(kernel, statement, decoder)| {
            (kernel.clone(), statement.try_clone(), decoder.try_clone())
        });
        async move {
            let Some((kernel, statement, decoder)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let (statement, decoder) = match (statement, decoder) {
                (Ok(statement), Ok(decoder)) => (statement, decoder),
                (Err(error), _) | (_, Err(error)) => {
                    return Exit::Fail(SqlError::Memory(error));
                }
            };
            if !decoder.has_borrowed_decoder_with_env() {
                return Exit::Fail(SqlError::Decode(crate::RowError::MissingBorrowedDecoder));
            }
            let first = match kernel.reserve_optional_rows() {
                Ok(Some(reservation)) => Some(reservation),
                Ok(None) => {
                    return Exit::Fail(SqlError::Memory(MemoryError::UnsupportedRunContract));
                }
                Err(error) => return error.into_exit(),
            };
            let cleanup = match kernel.reserve_optional_cleanup() {
                Ok(Some(cleanup)) => Some(cleanup),
                Ok(None) => {
                    return Exit::Fail(SqlError::Memory(MemoryError::UnsupportedRunContract));
                }
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let reservation = match kernel.reserve_optional_session() {
                Ok(Some(reservation)) => reservation,
                Ok(None) => {
                    return Exit::Fail(SqlError::Memory(MemoryError::UnsupportedRunContract));
                }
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
                    let statement = match statement.call() {
                        Ok(statement) => statement,
                        Err(error) => return error.into_exit(),
                    };
                    let mut cursor =
                        match session.incremental_cursor_reserved(statement, first).await {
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
                }
                .await;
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
    }
}

/// Shared factory builder for [`SqlClient::scalar`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_client_scalar_factory<T, R>(
    state: Option<(SqlKernel, CapturedStatementFactory)>,
) -> impl demand_math::ContextFutureFactory<T, SqlError, R>
where
    T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
    R: Send + Sync + 'static,
{
    move |_, context| {
        let prepared = state
            .as_ref()
            .map(|(kernel, statement)| (kernel.clone(), statement.try_clone()));
        async move {
            let Some((kernel, statement)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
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
            run_client_scalar(&kernel, move || statement.call(), cancellation).await
        }
    }
}

/// Shared factory builder for [`SqlClient::batch`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_client_batch_factory<R: Send + Sync + 'static>(
    state: Option<(SqlKernel, CapturedBatchStatements)>,
) -> impl demand_math::ContextFutureFactory<Vec<BatchResult>, SqlError, R> {
    move |_, context| {
        let prepared = state
            .as_ref()
            .map(|(kernel, statements)| (kernel.clone(), statements.try_clone()));
        async move {
            let Some((kernel, statements)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let statements = match statements {
                Ok(statements) => statements,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let session = match kernel.session().await {
                Ok(session) => session,
                Err(error) => return error.into_exit(),
            };
            let outcome = AssertUnwindSafe(run_session_batch(
                &session,
                move || statements.call(),
                cancellation,
            ))
            .catch_unwind()
            .await
            .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
            let outcome = append_session_close(outcome, &session).await;
            drop(session);
            outcome
        }
    }
}

/// Shared factory builder for [`SqlClient::transaction`] and its demand calculator.
fn build_client_transaction_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<(SqlKernel, CapturedTransactionBody<A, R>)>,
) -> impl demand_math::ContextFutureFactory<A, SqlError, R> {
    build_client_transaction_factory_with_mode(
        state.map(|(kernel, body)| (kernel, sqlx::TursoTransactionMode::Immediate, body)),
    )
}

/// Shared factory builder for [`SqlClient::transaction_with_mode`].
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_client_transaction_factory_with_mode<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<(
        SqlKernel,
        sqlx::TursoTransactionMode,
        CapturedTransactionBody<A, R>,
    )>,
) -> impl demand_math::ContextFutureFactory<A, SqlError, R> {
    move |env, context| {
        let prepared = state
            .as_ref()
            .map(|(kernel, mode, body)| (kernel.clone(), *mode, body.try_clone()));
        async move {
            let Some((kernel, mode, body)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let body = match body {
                Ok(body) => body,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let connection = match acquire_prepared_connection_in(&kernel, &context).await {
                Ok(value) => value,
                Err(exit) => return exit,
            };
            let reservation = if connection.is_some() {
                match kernel.reserve_optional_callback_session() {
                    Ok(value) => value,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                }
            } else {
                None
            };
            let cleanup = match kernel.reserve_optional_cleanup() {
                Ok(value) => value,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            run_transaction_with_mode(
                kernel,
                mode,
                reservation,
                connection,
                cleanup,
                env,
                context,
                move |transaction| body.call(transaction),
            )
            .await
        }
    }
}

/// Shared factory builder for [`SqlClient::transaction_once`] and its demand calculator.
fn build_client_transaction_once_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<(SqlKernel, CapturedTransactionOnceBody<A, R>)>,
) -> impl demand_math::ContextFutureFactory<A, SqlError, R> {
    build_client_transaction_once_factory_with_mode(
        state.map(|(kernel, body)| (kernel, sqlx::TursoTransactionMode::Immediate, body)),
    )
}

/// Shared factory builder for [`SqlClient::transaction_once_with_mode`].
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_client_transaction_once_factory_with_mode<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<(
        SqlKernel,
        sqlx::TursoTransactionMode,
        CapturedTransactionOnceBody<A, R>,
    )>,
) -> impl demand_math::ContextFutureFactory<A, SqlError, R> {
    move |env, context| {
        let prepared = state
            .as_ref()
            .map(|(kernel, mode, body)| (kernel.clone(), *mode, body.try_clone()));
        async move {
            let Some((kernel, mode, body)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let body = match body {
                Ok(body) => body,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if kernel.early_checkout_configured() {
                match body.is_consumed_prepared() {
                    Ok(true) => return Exit::Fail(SqlError::Consumed),
                    Ok(false) => {}
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                }
            }
            let connection = match acquire_prepared_connection(&kernel, cancellation).await {
                Ok(value) => value,
                Err(exit) => return exit,
            };
            let reservation = if connection.is_some() {
                match kernel.reserve_optional_callback_session() {
                    Ok(value) => value,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                }
            } else {
                None
            };
            let cleanup = match kernel.reserve_optional_cleanup() {
                Ok(value) => value,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            match body.claim(connection.is_some()) {
                Ok(true) => {}
                Ok(false) => return Exit::Fail(SqlError::Consumed),
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            }
            run_transaction_with_mode(
                kernel,
                mode,
                reservation,
                connection,
                cleanup,
                env,
                context,
                move |transaction| body.call_claimed(transaction),
            )
            .await
        }
    }
}

/// Shared factory builder for [`SqlClient::with_owned_session`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_client_owned_session_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<CapturedOwnedSession<A, R>>,
) -> impl demand_math::ContextFutureFactory<A, SqlError, R> {
    move |env, context| {
        let prepared = state.as_ref().map(CapturedOwnedSession::try_clone);
        async move {
            let Some(prepared) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let captured = match prepared {
                Ok(captured) => captured,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let session = match (captured.acquire)(&captured.owner) {
                Ok(connection) => NativeSession::adopt(connection),
                Err(error) => return error.into_exit(),
            };
            let outcome = match catch_unwind(AssertUnwindSafe(|| {
                (captured.body)(
                    &captured.owner,
                    SqlSession {
                        session: session.clone(),
                    },
                )
            })) {
                Ok(Ok(program)) => {
                    effect::effect! { run_in_context; context: context, program: program, environment: env, }.await
                }
                Ok(Err(error)) => error.into_exit(),
                Err(panic) => Exit::Die(Defect::from_panic(panic)),
            };
            append_session_close(outcome, &session).await
        }
    }
}

/// Shared factory builder for [`SqlClient::with_session`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_client_session_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<(SqlKernel, CapturedSessionBody<A, R>)>,
) -> impl demand_math::ContextFutureFactory<A, SqlError, R> {
    move |env, context| {
        let prepared = state
            .as_ref()
            .map(|(kernel, body)| (kernel.clone(), body.try_clone()));
        async move {
            let Some((kernel, body)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let body = match body {
                Ok(body) => body,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let session = match kernel.session().await {
                Ok(session) => session,
                Err(error) => return error.into_exit(),
            };
            let outcome = match catch_unwind(AssertUnwindSafe(|| {
                body.call(SqlSession {
                    session: session.clone(),
                })
            })) {
                Ok(Ok(program)) => {
                    effect::effect! { run_in_context; context: context, program: program, environment: env, }.await
                }
                Ok(Err(error)) => error.into_exit(),
                Err(panic) => Exit::Die(Defect::from_panic(panic)),
            };
            append_session_close(outcome, &session).await
        }
    }
}

/// Shared factory builder for [`SqlClient::with_native_session`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_client_native_session_factory<A, R, F>(
    state: Option<CapturedNativeSession<A, R, F>>,
) -> impl demand_math::ContextFutureFactory<A, SqlError, R>
where
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: Future<Output = Result<sqlx::TursoConnection, SqlError>> + Send + 'static,
{
    move |env, context| {
        let prepared = state.as_ref().map(CapturedNativeSession::try_clone);
        async move {
            let Some(prepared) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let captured = match prepared {
                Ok(captured) => captured,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let acquire_future = match (captured.acquire)(&captured.owner) {
                Ok(future) => future,
                Err(error) => return error.into_exit(),
            };
            let session = match acquire_future.await {
                Ok(connection) => NativeSession::adopt(connection),
                Err(error) => return error.into_exit(),
            };
            let outcome = match catch_unwind(AssertUnwindSafe(|| {
                (captured.body)(
                    &captured.owner,
                    SqlSession {
                        session: session.clone(),
                    },
                )
            })) {
                Ok(Ok(program)) => {
                    effect::effect! { run_in_context; context: context, program: program, environment: env, }.await
                }
                Ok(Err(error)) => error.into_exit(),
                Err(panic) => Exit::Die(Defect::from_panic(panic)),
            };
            append_session_close(outcome, &session).await
        }
    }
}

/// Shared factory builder for [`SqlTransaction::query_into_rows_atomic_with_frames`] and its demand calculators.
fn build_tx_query_rows_with_frames_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<TxQueryRowsState<A, R>>,
) -> impl demand_math::ContextFutureFactory<PreparedSqlRows<A>, SqlError, R> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state
            .as_ref()
            .map(|(transaction, statement, decoder, rows)| {
                let selected_session = match context.cancellation() {
                    Ok(cancellation) => {
                        if transaction.session.is_prepared() {
                            (!cancellation.is_requested()
                                && decoder.has_borrowed_decoder_with_env())
                            .then(|| transaction.session.try_clone_prepared())
                        } else {
                            Some(Ok(transaction.session.clone()))
                        }
                    }
                    Err(error) => Some(Err(error)),
                };
                (
                    selected_session,
                    statement.try_clone(),
                    decoder.try_clone(),
                    rows.clone(),
                )
            });
        async move {
            let Some((selected_session, statement, decoder, rows)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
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
                let decoder = match decoder {
                    Ok(decoder) => decoder,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if !decoder.has_borrowed_decoder_with_env() {
                    return Exit::Fail(SqlError::Decode(crate::RowError::MissingBorrowedDecoder));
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
                let statement = match statement.call() {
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
    }
}

/// Shared factory builder for [`SqlTransaction::query_into_rows_atomic`] and its demand calculator.
fn build_tx_query_rows_selected_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<TxQueryRowsState<A, R>>,
) -> impl demand_math::ContextFutureFactory<PreparedSqlRows<A>, SqlError, R> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state
            .as_ref()
            .map(|(transaction, statement, decoder, rows)| {
                let selected_session = match context.cancellation() {
                    Ok(cancellation) => {
                        if transaction.session.is_prepared() {
                            (!cancellation.is_requested()
                                && decoder.has_borrowed_decoder_with_env())
                            .then(|| transaction.session.try_clone_prepared())
                        } else {
                            Some(Ok(transaction.session.clone()))
                        }
                    }
                    Err(error) => Some(Err(error)),
                };
                (
                    selected_session,
                    statement.try_clone(),
                    decoder.try_clone(),
                    rows.clone(),
                )
            });
        async move {
            let Some((selected_session, statement, decoder, rows)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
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
                let decoder = match decoder {
                    Ok(decoder) => decoder,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if !decoder.has_borrowed_decoder_with_env() {
                    return Exit::Fail(SqlError::Decode(crate::RowError::MissingBorrowedDecoder));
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
                let statement = match statement.call() {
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
    }
}

/// Prepared synchronous state handed to [`run_tx_query_bytes_with_frames`].
struct PreparedTxQueryBytes {
    /// Checked transaction session clone selected before polling.
    selected_session: Option<Result<NativeSession, MemoryError>>,
    /// Retained statement factory clone.
    statement: Result<CapturedStatementFactory, MemoryError>,
    /// Retained target column key clone.
    column: Result<crate::ColumnKey, MemoryError>,
    /// Selected UTF-8 or blob byte extraction mode.
    kind: PreparedSqlBytesKind,
    /// Preadmitted row output pool.
    rows: Arc<PreparedSqlRowsPool<effect::memory::BufferLease<'static>>>,
    /// Preadmitted byte buffer pool.
    buffers: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
}

/// Run one framed byte-row savepoint query after synchronous admission checks.
async fn run_tx_query_bytes_with_frames<R: Send + Sync + 'static>(
    prepared: PreparedTxQueryBytes,
    env: Arc<R>,
    context: NativeContext,
) -> Exit<PreparedSqlRows<effect::memory::BufferLease<'static>>, SqlError> {
    let PreparedTxQueryBytes {
        selected_session,
        statement,
        column,
        kind,
        rows,
        buffers,
    } = prepared;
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
        let statement = match statement.call() {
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

/// Shared factory builder for [`SqlTransaction::query_bytes_into_rows_atomic_with_frames`] and its demand calculators.
fn build_tx_query_bytes_with_frames_factory<R: Send + Sync + 'static>(
    state: Option<TxQueryBytesState>,
) -> impl demand_math::ContextFutureFactory<
    PreparedSqlRows<effect::memory::BufferLease<'static>>,
    SqlError,
    R,
> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared =
            state
                .as_ref()
                .map(|(transaction, statement, column, kind, rows, buffers)| {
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
                    PreparedTxQueryBytes {
                        selected_session,
                        statement: statement.try_clone(),
                        column: column.try_clone(),
                        kind: *kind,
                        rows: rows.clone(),
                        buffers: buffers.clone(),
                    }
                });
        async move {
            let Some(prepared) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            run_tx_query_bytes_with_frames(prepared, env, context).await
        }
    }
}

/// Shared factory builder for [`SqlTransaction::query_bytes_into_rows_atomic`] and its demand calculator.
fn build_tx_query_bytes_selected_factory<R: Send + Sync + 'static>(
    state: Option<TxQueryBytesState>,
) -> impl demand_math::ContextFutureFactory<
    PreparedSqlRows<effect::memory::BufferLease<'static>>,
    SqlError,
    R,
> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared =
            state
                .as_ref()
                .map(|(transaction, statement, column, kind, rows, buffers)| {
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
                    (
                        selected_session,
                        statement.try_clone(),
                        column.try_clone(),
                        *kind,
                        rows.clone(),
                        buffers.clone(),
                    )
                });
        async move {
            let Some((selected_session, statement, column, kind, rows, buffers)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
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
                let statement = match statement.call() {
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
    }
}

/// Shared factory builder for [`SqlTransaction::batch_into_rows_atomic_with_frames`] and its demand calculators.
fn build_tx_batch_rows_with_frames_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<TxBatchRowsState<A, R>>,
) -> impl demand_math::ContextFutureFactory<PreparedSqlRows<PreparedSqlBatchItem<A>>, SqlError, R> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state.as_ref().map(|(transaction, batch, decoder, rows)| {
            #[expect(
                clippy::result_large_err,
                reason = "retains owned SQL diagnostics without an extra heap allocation"
            )]
            let admission = context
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
                            let needs_row = batch_needs_row(batch.value()).map_err(Exit::Fail)?;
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
                                let (batch, builder) = take_batch_input(batch.value(), builder)?;
                                Ok((frames, reservation, batch, builder, first, cleanup))
                            })
                            .into_failure()
                        })()
                    }
                });
            let ordinary_session =
                (!transaction.session.is_prepared()).then(|| transaction.session.clone());
            (admission, ordinary_session, decoder.try_clone())
        });
        async move {
            let Some((admission, ordinary_session, decoder)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let (session, (frames, reservation, batch, builder, first, cleanup)) = match admission {
                Ok(value) => value,
                Err(exit) => return exit,
            };
            let decoder = match decoder {
                Ok(decoder) => decoder,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let Some(session) = session.or(ordinary_session) else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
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
    }
}

/// Shared factory builder for [`SqlTransaction::batch_into_rows_atomic`] and its demand calculator.
fn build_tx_batch_rows_selected_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<TxBatchRowsState<A, R>>,
) -> impl demand_math::ContextFutureFactory<PreparedSqlRows<PreparedSqlBatchItem<A>>, SqlError, R> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state.as_ref().map(|(transaction, batch, decoder, rows)| {
            #[expect(
                clippy::result_large_err,
                reason = "retains owned SQL diagnostics without an extra heap allocation"
            )]
            let admission = context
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
                                    let needs_row =
                                        batch_needs_row(batch.value()).map_err(Exit::Fail)?;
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
                                let input =
                                    prepare_batch_input(batch.value(), rows, active, needs_row)?;
                                Ok((reservation, input))
                            })
                            .into_failure()
                        })()
                    }
                });
            let ordinary_session =
                (!transaction.session.is_prepared()).then(|| transaction.session.clone());
            (admission, ordinary_session, decoder.try_clone())
        });
        async move {
            let Some((admission, ordinary_session, decoder)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let (session, (reservation, (batch, builder, first, cleanup))) = match admission {
                Ok(value) => value,
                Err(exit) => return exit,
            };
            let decoder = match decoder {
                Ok(decoder) => decoder,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let Some(session) = session.or(ordinary_session) else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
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
    }
}

/// Shared factory builder for [`SqlTransaction::batch_bytes_into_rows_atomic_with_frames`] and its demand calculators.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_tx_batch_bytes_with_frames_factory<R: Send + Sync + 'static>(
    state: Option<TxBatchBytesState>,
) -> impl demand_math::ContextFutureFactory<
    PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
    SqlError,
    R,
> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state
            .as_ref()
            .map(|(transaction, batch, column, kind, rows, buffers)| {
                let admission = context
                    .cancellation()
                    .map_err(|error| Exit::Fail(SqlError::Memory(error)))
                    .and_then(|cancellation| {
                        if cancellation.is_requested() {
                            Err(Exit::Interrupted)
                        } else {
                            (|| {
                                let needs_row =
                                    batch_needs_row(batch.value()).map_err(Exit::Fail)?;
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
                                        rows,
                                        buffers,
                                        column.try_clone().map_err(SqlError::Memory)?,
                                        *kind,
                                    )
                                    .map_err(SqlError::Memory)?;
                                    let cleanup = active
                                        .reserve_optional_cleanup()
                                        .map_err(SqlError::Memory)?;
                                    let (batch, destination) =
                                        take_bytes_batch(batch.value(), destination)?;
                                    Ok((frames, reservation, batch, destination, first, cleanup))
                                })
                                .into_failure()
                            })()
                        }
                    });
                let ordinary_session =
                    (!transaction.session.is_prepared()).then(|| transaction.session.clone());
                (admission, ordinary_session)
            });
        async move {
            let Some((admission, ordinary_session)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let (session, (frames, reservation, batch, destination, first, cleanup)) =
                match admission {
                    Ok(value) => value,
                    Err(exit) => return exit,
                };
            let Some(session) = session.or(ordinary_session) else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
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
    }
}

/// Shared factory builder for [`SqlTransaction::batch_bytes_into_rows_atomic`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_tx_batch_bytes_selected_factory<R: Send + Sync + 'static>(
    state: Option<TxBatchBytesState>,
) -> impl demand_math::ContextFutureFactory<
    PreparedSqlRows<PreparedSqlBatchItem<effect::memory::BufferLease<'static>>>,
    SqlError,
    R,
> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state
            .as_ref()
            .map(|(transaction, batch, column, kind, rows, buffers)| {
                let admission = context
                    .cancellation()
                    .map_err(|error| Exit::Fail(SqlError::Memory(error)))
                    .and_then(|cancellation| {
                        if cancellation.is_requested() {
                            Err(Exit::Interrupted)
                        } else {
                            (|| {
                                let (session, needs_row) = if transaction.session.is_prepared() {
                                    let needs_row =
                                        batch_needs_row(batch.value()).map_err(Exit::Fail)?;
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
                                        rows,
                                        buffers,
                                        column.try_clone().map_err(SqlError::Memory)?,
                                        *kind,
                                    )
                                    .map_err(SqlError::Memory)?;
                                    let first = if needs_row
                                        .map_or_else(|| batch_needs_row(batch.value()), Ok)?
                                    {
                                        active.reserve_optional_rows()?
                                    } else {
                                        None
                                    };
                                    let cleanup = active
                                        .reserve_optional_cleanup()
                                        .map_err(SqlError::Memory)?;
                                    let (batch, destination) =
                                        take_bytes_batch(batch.value(), destination)?;
                                    Ok((reservation, batch, destination, first, cleanup))
                                })
                                .into_failure()
                            })()
                        }
                    });
                let ordinary_session =
                    (!transaction.session.is_prepared()).then(|| transaction.session.clone());
                (admission, ordinary_session)
            });
        async move {
            let Some((admission, ordinary_session)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let (session, (reservation, batch, destination, first, cleanup)) = match admission {
                Ok(value) => value,
                Err(exit) => return exit,
            };
            let Some(session) = session.or(ordinary_session) else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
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
    }
}

/// Shared factory builder for [`SqlTransaction::savepoint`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_tx_savepoint_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<(NativeSession, CapturedTransactionBody<A, R>)>,
) -> impl demand_math::ContextFutureFactory<A, SqlError, R> {
    move |env, context| {
        let prepared = state
            .as_ref()
            .map(|(session, body)| (session.try_clone_prepared(), body.try_clone()));
        async move {
            let Some((session, body)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let (session, body) = match (session, body) {
                (Ok(session), Ok(body)) => (session, body),
                (Err(error), _) | (_, Err(error)) => return Exit::Fail(SqlError::Memory(error)),
            };
            let reservation = if session.is_prepared() {
                match session.reserve_savepoint_wait().await {
                    Ok(value) => value,
                    Err(error) => return error.into_exit(),
                }
            } else {
                None
            };
            if reservation.is_some() && cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let cleanup = match session.reserve_optional_cleanup() {
                Ok(value) => value,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            run_savepoint(session, reservation, cleanup, env, context, move |tx| {
                body.call(tx)
            })
            .await
        }
    }
}

/// Shared factory builder for [`SqlTransaction::savepoint_once`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_tx_savepoint_once_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<(NativeSession, CapturedTransactionOnceBody<A, R>)>,
) -> impl demand_math::ContextFutureFactory<A, SqlError, R> {
    move |env, context| {
        let prepared = state.as_ref().map(|(session, body)| {
            let selected_session = match context.cancellation() {
                Err(error) => Exit::Fail(SqlError::Memory(error)),
                Ok(cancellation) if session.is_prepared() => {
                    if cancellation.is_requested() {
                        Exit::Interrupted
                    } else {
                        match body.is_consumed_prepared() {
                            Ok(true) => Exit::Fail(SqlError::Consumed),
                            Ok(false) => match session.try_clone_prepared() {
                                Ok(session) => Exit::Success(session),
                                Err(error) => Exit::Fail(SqlError::Memory(error)),
                            },
                            Err(error) => Exit::Fail(SqlError::Memory(error)),
                        }
                    }
                }
                Ok(_) => Exit::Success(session.clone()),
            };
            (selected_session, body.try_clone())
        });
        async move {
            let Some((selected_session, body)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let session = match selected_session.into_failure() {
                Ok(session) => session,
                Err(exit) => return exit,
            };
            let body = match body {
                Ok(body) => body,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            let reservation = if session.is_prepared() {
                match session.reserve_savepoint_wait().await {
                    Ok(value) => value,
                    Err(error) => return error.into_exit(),
                }
            } else {
                None
            };
            if reservation.is_some() && cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let cleanup = match session.reserve_optional_cleanup() {
                Ok(value) => value,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            match body.claim(session.is_prepared()) {
                Ok(true) => {}
                Ok(false) => return Exit::Fail(SqlError::Consumed),
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            }
            run_savepoint(session, reservation, cleanup, env, context, move |tx| {
                body.call_claimed(tx)
            })
            .await
        }
    }
}

/// Shared factory builder for [`SqlSession::execute`] / [`SqlTransaction::execute`] and their demand calculators.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_session_execute_factory<R: Send + Sync + 'static>(
    state: Option<(NativeSession, CapturedStatementFactory)>,
) -> impl demand_math::ContextFutureFactory<u64, SqlError, R> {
    move |_, context| {
        let prepared = state
            .as_ref()
            .map(|(session, factory)| (session.try_clone_prepared(), factory.try_clone()));
        async move {
            let Some((session, factory)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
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
            let statement = match catch_unwind(AssertUnwindSafe(|| factory.call())) {
                Ok(Ok(statement)) => statement,
                Ok(Err(error)) => return error.into_exit(),
                Err(panic) => return Exit::Die(Defect::from_panic(panic)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            match session.execute(statement).await {
                Ok(result) if !cancellation.is_requested() => Exit::Success(result.rows_affected()),
                Ok(_) => Exit::Interrupted,
                Err(error) => error.into_exit(),
            }
        }
    }
}

/// Shared factory builder for [`SqlSession::query`] / [`SqlTransaction::query`] and their demand calculators.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_session_query_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<SessionQueryState<A, R>>,
) -> impl demand_math::ContextFutureFactory<crate::PreparedSqlQueryRows<A>, SqlError, R> {
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state.as_ref().map(|(session, factory, decoder, memory)| {
            (
                session.try_clone_prepared(),
                factory.try_clone(),
                decoder.try_clone(),
                memory.admit(),
            )
        });
        async move {
            let Some((session, factory, decoder, admission)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let (session, factory, decoder, admission) =
                match (session, factory, decoder, admission) {
                    (Ok(session), Ok(factory), Ok(decoder), Ok(admission)) => {
                        (session, factory, decoder, admission)
                    }
                    (Err(error), _, _, _)
                    | (_, Err(error), _, _)
                    | (_, _, Err(error), _)
                    | (_, _, _, Err(error)) => return Exit::Fail(SqlError::Memory(error)),
                };
            crate::query::run(
                crate::query::QueryLease::Existing(&session),
                move || factory.call(),
                &decoder,
                env,
                context,
                admission,
            )
            .await
        }
    }
}

/// Shared factory builder for [`SqlSession::first`] / [`SqlTransaction::first`] and their demand calculators.
fn build_session_first_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<(NativeSession, CapturedStatementFactory, RowDecoder<A, R>)>,
) -> impl demand_math::ContextFutureFactory<Option<A>, SqlError, R> {
    move |env, context| {
        let prepared = state.as_ref().map(|(session, statement, decoder)| {
            (
                session.try_clone_prepared(),
                statement.try_clone(),
                decoder.try_clone(),
            )
        });
        async move {
            let Some((session, statement, decoder)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let (session, statement, decoder) = match (session, statement, decoder) {
                (Ok(session), Ok(statement), Ok(decoder)) => (session, statement, decoder),
                (Err(error), _, _) | (_, Err(error), _) | (_, _, Err(error)) => {
                    return Exit::Fail(SqlError::Memory(error));
                }
            };
            let statement = match statement.call() {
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
                    .into_failure()
                {
                    Ok(value) => Exit::Success(Some(value)),
                    Err(exit) => exit,
                },
                Err(error) => error.into_exit(),
            }
        }
    }
}

/// Shared factory builder for [`SqlSession::scalar`] / [`SqlTransaction::scalar`] and their demand calculators.
fn build_session_scalar_factory<T, R>(
    state: Option<(NativeSession, CapturedStatementFactory)>,
) -> impl demand_math::ContextFutureFactory<T, SqlError, R>
where
    T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
    R: Send + Sync + 'static,
{
    move |_, context| {
        let prepared = state
            .as_ref()
            .map(|(session, statement)| (session.try_clone_prepared(), statement.try_clone()));
        async move {
            let Some((session, statement)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let (session, statement) = match (session, statement) {
                (Ok(session), Ok(statement)) => (session, statement),
                (Err(error), _) | (_, Err(error)) => {
                    return Exit::Fail(SqlError::Memory(error));
                }
            };
            let statement = match statement.call() {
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
    }
}

/// Shared factory builder for [`SqlSession::batch`] / [`SqlTransaction::batch`] and their demand calculators.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_session_batch_factory<R: Send + Sync + 'static>(
    state: Option<(NativeSession, CapturedBatchStatements)>,
) -> impl demand_math::ContextFutureFactory<Vec<BatchResult>, SqlError, R> {
    move |_, context| {
        let prepared = state
            .as_ref()
            .map(|(session, statements)| (session.try_clone_prepared(), statements.try_clone()));
        async move {
            let Some((session, statements)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let (session, statements) = match (session, statements) {
                (Ok(session), Ok(statements)) => (session, statements),
                (Err(error), _) | (_, Err(error)) => {
                    return Exit::Fail(SqlError::Memory(error));
                }
            };
            run_session_batch(&session, move || statements.call(), cancellation).await
        }
    }
}

/// Shared factory builder for [`SqlSession::native`] / [`SqlTransaction::native`] and their demand calculators.
fn build_session_native_factory<A: Send + 'static, R: Send + Sync + 'static>(
    state: Option<(NativeSession, CapturedNativeCallback<A>)>,
) -> impl demand_math::ContextFutureFactory<A, SqlError, R> {
    move |_, context| {
        let prepared = state
            .as_ref()
            .map(|(session, body)| (session.try_clone_prepared(), body.try_clone()));
        async move {
            let Some((session, body)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let (session, body) = match (session, body) {
                (Ok(session), Ok(body)) => (session, body),
                (Err(error), _) | (_, Err(error)) => {
                    return Exit::Fail(SqlError::Memory(error));
                }
            };
            match sql! { session_native; session: session, body: |connection| body.call(connection), }.await
            {
                Ok(value) => Exit::Success(value),
                Err(error) => error.into_exit(),
            }
        }
    }
}

/// Shared factory builder for [`Sql::execute`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_sql_execute_factory<R: HasSqlClient + Send + Sync + 'static>(
    state: Option<CapturedStatementFactory>,
) -> impl demand_math::ContextFutureFactory<u64, SqlError, R> {
    move |environment: Arc<R>, context: NativeContext| {
        let statement = state.as_ref().map(CapturedStatementFactory::try_clone);
        async move {
            let Some(statement) = statement else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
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
            let kernel =
                match catch_unwind(AssertUnwindSafe(|| environment.sql_client().kernel.clone())) {
                    Ok(kernel) => kernel,
                    Err(panic) => return Exit::Die(Defect::from_panic(panic)),
                };
            run_client_execute(&kernel, move || statement.call(), cancellation).await
        }
    }
}

/// Shared factory builder for [`Sql::query`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_sql_query_factory<A: Send + 'static, R: HasSqlClient + Send + Sync + 'static>(
    state: Option<(
        CapturedStatementFactory,
        RowDecoder<A, R>,
        crate::PreparedSqlQueryMemory<A>,
    )>,
) -> impl demand_math::ContextFutureFactory<crate::PreparedSqlQueryRows<A>, SqlError, R> {
    move |environment: Arc<R>, context: NativeContext| {
        let prepared = state.as_ref().map(|(statement, decoder, memory)| {
            (statement.try_clone(), decoder.try_clone(), memory.admit())
        });
        async move {
            let Some((statement, decoder, admission)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            let cancellation = match context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return Exit::Fail(SqlError::Memory(error)),
            };
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            let (statement, decoder, admission) = match (statement, decoder, admission) {
                (Ok(statement), Ok(decoder), Ok(admission)) => (statement, decoder, admission),
                (Err(error), _, _) | (_, Err(error), _) | (_, _, Err(error)) => {
                    return Exit::Fail(SqlError::Memory(error));
                }
            };
            let kernel =
                match catch_unwind(AssertUnwindSafe(|| environment.sql_client().kernel.clone())) {
                    Ok(kernel) => kernel,
                    Err(panic) => return Exit::Die(Defect::from_panic(panic)),
                };
            crate::query::run(
                crate::query::QueryLease::Acquire(&kernel),
                move || statement.call(),
                &decoder,
                environment,
                context,
                admission,
            )
            .await
        }
    }
}

/// Shared factory builder for [`Sql::first`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_sql_first_factory<A: Send + 'static, R: HasSqlClient + Send + Sync + 'static>(
    state: Option<(CapturedStatementFactory, RowDecoder<A, R>)>,
) -> impl demand_math::ContextFutureFactory<Option<A>, SqlError, R> {
    move |environment: Arc<R>, context: NativeContext| {
        let prepared = state
            .as_ref()
            .map(|(statement, decoder)| (statement.try_clone(), decoder.try_clone()));
        async move {
            let Some((statement, decoder)) = prepared else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
            {
                let cancellation = match context.cancellation() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return Exit::Fail(SqlError::Memory(error)),
                };
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
            }
            let (statement, decoder) = match (statement, decoder) {
                (Ok(statement), Ok(decoder)) => (statement, decoder),
                (Err(error), _) | (_, Err(error)) => return Exit::Fail(SqlError::Memory(error)),
            };
            let kernel =
                match catch_unwind(AssertUnwindSafe(|| environment.sql_client().kernel.clone())) {
                    Ok(kernel) => kernel,
                    Err(panic) => return Exit::Die(Defect::from_panic(panic)),
                };
            run_client_first(
                &kernel,
                move || statement.call(),
                &decoder,
                environment,
                context,
            )
            .await
        }
    }
}

/// Shared factory builder for [`Sql::scalar`] and its demand calculator.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn build_sql_scalar_factory<T, R>(
    state: Option<CapturedStatementFactory>,
) -> impl demand_math::ContextFutureFactory<T, SqlError, R>
where
    T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
    R: HasSqlClient + Send + Sync + 'static,
{
    move |environment: Arc<R>, context: NativeContext| {
        let statement = state.as_ref().map(CapturedStatementFactory::try_clone);
        async move {
            let Some(statement) = statement else {
                return Exit::Fail(SqlError::Memory(MemoryError::InvalidLayout));
            };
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
            let kernel =
                match catch_unwind(AssertUnwindSafe(|| environment.sql_client().kernel.clone())) {
                    Ok(kernel) => kernel,
                    Err(panic) => return Exit::Die(Defect::from_panic(panic)),
                };
            run_client_scalar(&kernel, move || statement.call(), cancellation).await
        }
    }
}

#[cfg(test)]
#[expect(
    clippy::result_large_err,
    reason = "tests retain unboxed native SqlError and RowError"
)]
#[expect(
    clippy::significant_drop_tightening,
    reason = "test fixtures retain prepared handles until assertions finish"
)]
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
            let input = reserve_sql_capture(BatchInput::new(Some(batch)), &frames)?;
            let alias = input.try_clone()?;
            assert!(matches!(
                reserve_sql_capture(BatchInput::new(Some(rejected)), &frames),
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

    /// Drive an asynchronous client unit test on an explicit current-thread Tokio reactor.
    fn run_async<T>(
        future: impl std::future::Future<Output = Result<T, SqlError>>,
    ) -> Result<T, SqlError> {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|error| SqlError::Configuration(error.to_string()))?;
        runtime.block_on(future)
    }

    /// Fixture environment supplying the configured SQL client service.
    struct ServiceQueryEnvironment {
        /// SQL client capability retained by the scoped operation.
        client: SqlClient,
    }
    impl HasSqlClient for ServiceQueryEnvironment {
        /// Borrow the configured client for the scoped lease operation.
        fn sql_client(&self) -> &SqlClient {
            &self.client
        }
    }

    /// Prepared regional pools and execution frames for service-selected query tests.
    struct ServiceQueryFixture {
        /// Backing regional memory kept alive across all fixture operations.
        _memory: effect::memory::PreparedMemory<'static>,
        /// Shared recipe pool backing client construction and exhaustion checks.
        recipes: FramePool<'static>,
        /// Effect construction handle bound to `recipes`.
        storage: effect::EffectConstruction<ServiceQueryEnvironment, SqlError>,
        /// Interpreter work, cleanup, and cancellation frames.
        frames: effect::memory::RunFrames,
        /// Prepared query staging and output pool.
        query_memory: crate::PreparedSqlQueryMemory<()>,
    }

    /// Allocate the bounded regional pools used by service query refusal and visibility checks.
    fn prepare_service_query_fixture() -> Result<ServiceQueryFixture, SqlError> {
        use effect::memory::{Bytes, MemoryPlan, Partition, RegionId, RunFrames};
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
        .and_then(MemoryPlan::prepare)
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
        Ok(ServiceQueryFixture {
            _memory: memory,
            recipes,
            storage,
            frames,
            query_memory,
        })
    }

    /// Verify that transaction and session lease queries observe uncommitted writes and roll back cleanly.
    async fn verify_lease_queries_keep_transaction_visibility(
        env: &Arc<ServiceQueryEnvironment>,
        fixture: &ServiceQueryFixture,
        pool: &TursoPool,
    ) -> Result<(), SqlError> {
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
        let decoder: RowDecoder<(), ServiceQueryEnvironment> =
            row! {project:|_|Ok::<(),crate::RowError>(()),};
        let transaction_query = sql! {query;client:transaction,storage:&fixture.storage,memory:&fixture.query_memory,statement:||sql!{text:"SELECT value FROM lease_write",},decoder:decoder,};
        match transaction_query
            .run_with_frames(
                env.clone(),
                fixture.frames.try_clone().map_err(SqlError::Memory)?,
            )
            .await
        {
            Exit::Success(rows) => assert_eq!(rows.len(), 1),
            other @ (Exit::Fail(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_)) => {
                return Err(SqlError::NativeInvocation(Box::new(
                    other.into_failure::<()>().err().ok_or(SqlError::Consumed)?,
                )));
            }
        }
        drop(transaction_query);
        let decoder: RowDecoder<(), ServiceQueryEnvironment> =
            row! {project:|_|Ok::<(),crate::RowError>(()),};
        let session_query = sql! {query;client:session,storage:&fixture.storage,memory:&fixture.query_memory,statement:||sql!{text:"SELECT value FROM lease_write",},decoder:decoder,};
        match session_query
            .run_with_frames(
                env.clone(),
                fixture.frames.try_clone().map_err(SqlError::Memory)?,
            )
            .await
        {
            Exit::Success(rows) => assert_eq!(rows.len(), 1),
            other @ (Exit::Fail(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_)) => {
                return Err(SqlError::NativeInvocation(Box::new(
                    other.into_failure::<()>().err().ok_or(SqlError::Consumed)?,
                )));
            }
        }
        drop(session_query);
        native_tx.rollback().await?;
        root.close().await?;
        let (count,): (i64,) = sqlx::query_as("SELECT count(*) FROM lease_write")
            .fetch_one(pool)
            .await?;
        assert_eq!(count, 0);
        pool.close().await;
        Ok(())
    }

    #[test]
    #[expect(
        clippy::too_many_lines,
        reason = "verifies cold execute, first, and query admission/abandonment contracts together"
    )]
    /// Verify that constructing or abandoning a client command leaves the provider and factory untouched.
    fn normal_client_execute_construction_and_abandonment_are_cold_and_inert()
    -> Result<(), SqlError> {
        run_async(async {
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
        .and_then(MemoryPlan::prepare)
        .map_err(SqlError::Memory)?;
        let layout = std::alloc::Layout::from_size_align(4096, 8)
            .map_err(|_| SqlError::Memory(MemoryError::InvalidLayout))?;
        let recipes = memory.frames(region, 2, layout).map_err(SqlError::Memory)?;
        let native =
            sqlx::TursoPoolOptions::new().connect_lazy_with(sqlx::TursoConnectOptions::new());
        let client = SqlClient::new(native, recipes);
        let client_recipes = client.recipes().map_err(SqlError::Memory)?;
        let calls = Arc::new(AtomicUsize::new(0));
        let selected = calls.clone();
        let ((), allocations) = crate::row::carrier_tests::counted(|| {
            let program: Effect<u64, SqlError, ()> = sql! {execute;client:client,statement:move || {
                selected.fetch_add(1,Ordering::SeqCst);
                sql!{text:"SELECT 1",}
            },};
            drop(program);
        });
        assert_eq!(allocations, 0);
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert_eq!(client_recipes.active(), 0);
        // Occupy one of the two physical cells: the factory recipe can be
        // retained, but the outer execute recipe cannot be admitted. No native
        // session or factory may be invoked by this construction refusal.
        let held = client_recipes.reserve::<u8>().map_err(SqlError::Memory)?;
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
        assert_eq!(client_recipes.active(), 0);
        // This noncapturing caller decoder is an inline function pointer. Its
        // construction is separate from the operation-wrapper measurement.
        let decoder: RowDecoder<(), ()> = row! {project:|_|Ok::<(),crate::RowError>(()),};
        let selected = calls.clone();
        let ((), allocations) = crate::row::carrier_tests::counted(|| {
            let program: Effect<Option<()>, SqlError, ()> = sql! {first;client:client,
                statement:move || {selected.fetch_add(1,Ordering::SeqCst);sql!{text:"SELECT 1",}},
                decoder:decoder,
            };
            drop(program);
        });
        assert_eq!(allocations, 0);
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert_eq!(client_recipes.active(), 0);
        let decoder: RowDecoder<(), ()> = row! {project:|_|Ok::<(),crate::RowError>(()),};
        let held = client_recipes.reserve::<u8>().map_err(SqlError::Memory)?;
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
        assert_eq!(client_recipes.active(), 0);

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
        let ((), allocations) = crate::row::carrier_tests::counted(|| {
            let program: Effect<crate::PreparedSqlQueryRows<()>, SqlError, ()> = sql! {query;client:client,
                memory:&query_memory,statement:move||{selected.fetch_add(1,Ordering::SeqCst);sql!{text:"SELECT 1",}},decoder:decoder,
            };
            drop(program);
        });
        assert_eq!(allocations, 0);
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert_eq!(client_recipes.active(), 0);
        let held = client_recipes.reserve::<u8>().map_err(SqlError::Memory)?;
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
        assert_eq!(client_recipes.active(), 0);

        Ok(())
        })
    }
    #[test]
    /// Verify construction refusal precedes factory invocation and that lease queries retain transaction visibility.
    fn service_construction_refuses_before_factory_and_lease_queries_keep_transaction_visibility()
    -> Result<(), SqlError> {
        run_async(async {
            use std::sync::atomic::{AtomicUsize, Ordering};
            let fixture = prepare_service_query_fixture()?;
            let pool = sqlx::TursoPoolOptions::new()
                .max_connections(1)
                .connect_with(sqlx::TursoConnectOptions::new())
                .await?;
            let env = Arc::new(ServiceQueryEnvironment {
                client: SqlClient::new(
                    pool.clone(),
                    fixture.recipes.try_clone().map_err(SqlError::Memory)?,
                ),
            });
            let calls = Arc::new(AtomicUsize::new(0));
            let (positive, allocations) =
                crate::row::carrier_tests::counted(|| std::hint::black_box(Arc::new(17_u64)));
            assert!(allocations > 0);
            drop(positive);
            let selected = calls.clone();
            let decoder: RowDecoder<(), ServiceQueryEnvironment> =
                row! {project:|_|Ok::<(),crate::RowError>(()),};
            let (program, allocations) = crate::row::carrier_tests::counted(|| {
                sql! {query;storage:&fixture.storage,memory:&fixture.query_memory,
                statement:move||{selected.fetch_add(1,Ordering::SeqCst);sql!{text:"SELECT 1",}},decoder:decoder,}
            });
            assert_eq!(allocations, 0);
            assert_eq!(calls.load(Ordering::SeqCst), 0);
            drop(program);
            let mut held = Vec::new();
            while let Ok(slot) = fixture.recipes.reserve::<u8>() {
                held.push(slot);
            }
            let selected = calls.clone();
            let decoder: RowDecoder<(), ServiceQueryEnvironment> =
                row! {project:|_|Ok::<(),crate::RowError>(()),};
            let (refused, allocations) = crate::row::carrier_tests::counted(|| {
                sql! {query;storage:&fixture.storage,memory:&fixture.query_memory,
                statement:move||{selected.fetch_add(1,Ordering::SeqCst);sql!{text:"SELECT 1",}},decoder:decoder,}
            });
            assert_eq!(allocations, 0);
            assert!(matches!(
                refused
                    .run_with_frames(
                        env.clone(),
                        fixture.frames.try_clone().map_err(SqlError::Memory)?,
                    )
                    .await,
                Exit::Fail(SqlError::Memory(MemoryError::NoSlot))
            ));
            assert_eq!(calls.load(Ordering::SeqCst), 0);
            drop(held);
            drop(refused);
            let selected = calls.clone();
            let decoder: RowDecoder<(), ServiceQueryEnvironment> =
                row! {project:|_|Ok::<(),crate::RowError>(()),};
            let service_query = sql! {query;storage:&fixture.storage,memory:&fixture.query_memory,
            statement:move||{selected.fetch_add(1,Ordering::SeqCst);sql!{text:"SELECT 1",}},decoder:decoder,};
            match service_query
                .run_with_frames(
                    env.clone(),
                    fixture.frames.try_clone().map_err(SqlError::Memory)?,
                )
                .await
            {
                Exit::Success(rows) => assert_eq!(rows.len(), 1),
                other @ (Exit::Fail(_)
                | Exit::Die(_)
                | Exit::Interrupted
                | Exit::FinalizationFailed(_)) => {
                    return Err(SqlError::NativeInvocation(Box::new(
                        other.into_failure::<()>().err().ok_or(SqlError::Consumed)?,
                    )));
                }
            }
            assert_eq!(calls.load(Ordering::SeqCst), 1);
            drop(service_query);
            verify_lease_queries_keep_transaction_visibility(&env, &fixture, &pool).await
        })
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

    /// Prepare a two-partition region with an exact payload budget for demand verification tests.
    fn prepare_exact_payload(
        meta: effect::memory::RegionId,
        data: effect::memory::RegionId,
        payload: effect::memory::Bytes,
    ) -> Result<effect::memory::PreparedMemory<'static>, MemoryError> {
        use effect::memory::{Bytes, MemoryPlan, Partition};
        let meta_cap = Bytes::new(64 * 1024);
        let total = meta_cap.checked_add(payload)?;
        MemoryPlan::new(
            total,
            &[
                Partition {
                    id: meta,
                    capacity: meta_cap,
                },
                Partition {
                    id: data,
                    capacity: payload,
                },
            ],
        )?
        .metadata(meta)?
        .prepare()
    }

    #[test]
    #[expect(
        clippy::too_many_lines,
        reason = "verifies exact partition demands across every prepared SQL pool type"
    )]
    /// Verify upfront `partition_demand` calculators tightly size exact `PreparedMemory` partitions.
    fn upfront_pool_partition_demands_fit_exact_partitions() -> Result<(), SqlError> {
        use effect::memory::{Bytes, RegionId};
        let meta = RegionId(0);
        let data = RegionId(1);

        let rows_cap = crate::PreparedSqlRowsCapacity {
            outputs: 3,
            rows_per_output: 5,
        };
        let rows_bytes = crate::PreparedSqlRowsPool::<u64>::partition_demand(rows_cap)
            .map_err(SqlError::Memory)?;
        let mem = prepare_exact_payload(meta, data, rows_bytes).map_err(SqlError::Memory)?;
        let _rows: PreparedSqlRowsPool<u64> = sql! {
            prepared_rows; memory: mem, region: data, capacity: rows_cap,
        }
        .map_err(SqlError::Memory)?;

        let stmt_cap = crate::PreparedSqlStatementCapacity {
            statements: 2,
            sql_bytes: 128,
            bindings: 4,
            binding_bytes: 64,
        };
        let stmt_bytes = crate::PreparedSqlStatementPool::partition_demand(stmt_cap)
            .map_err(SqlError::Memory)?;
        let mem = prepare_exact_payload(meta, data, stmt_bytes).map_err(SqlError::Memory)?;
        let _stmts = sql! {
            prepared_statement_pool; memory: mem, region: data, capacity: stmt_cap,
        }
        .map_err(SqlError::Memory)?;

        let batch_cap = crate::PreparedSqlBatchCapacity {
            batches: 2,
            statements_per_batch: 3,
        };
        let batch_bytes =
            crate::PreparedSqlBatchPool::partition_demand(batch_cap).map_err(SqlError::Memory)?;
        let mem = prepare_exact_payload(meta, data, batch_bytes).map_err(SqlError::Memory)?;
        let _batches = sql! {
            prepared_batch_pool; memory: mem, region: data, capacity: batch_cap,
        }
        .map_err(SqlError::Memory)?;

        let lane_cap = sqlx::PreparedTursoRowsCapacity {
            rows: 2,
            max_columns: 4,
            bytes_per_row: 64,
            column_name_bytes: 32,
            column_type_bytes: 32,
        };
        let lane_bytes = crate::PreparedSqlRowLanes::partition_demand(2, lane_cap)
            .map_err(|_| SqlError::Memory(MemoryError::InvalidLayout))?;
        let mem = prepare_exact_payload(meta, data, lane_bytes).map_err(SqlError::Memory)?;
        let _lanes = sql! {
            prepared_native_rows; memory: mem, region: data, capacity: lane_cap, lanes: 2,
        }
        .map_err(|_| SqlError::Memory(MemoryError::InvalidLayout))?;

        let query_cap = crate::PreparedSqlQueryCapacity {
            runs: 2,
            native_rows: 4,
            decoded_rows: 4,
        };
        let query_demand = query_cap.demand::<u64>().map_err(SqlError::Memory)?;
        assert_eq!(
            query_demand.panic_slots_per_run,
            crate::QUERY_PANIC_SLOTS_PER_RUN
        );
        assert_eq!(
            query_demand.total_panic_slots,
            2 * crate::QUERY_PANIC_SLOTS_PER_RUN
        );
        assert_eq!(
            query_demand.cleanup_buffers_per_run,
            crate::QUERY_CLEANUP_BUFFERS_PER_RUN
        );
        assert_eq!(
            query_demand.total_cleanup_buffers,
            2 * crate::QUERY_CLEANUP_BUFFERS_PER_RUN
        );
        let mem = prepare_exact_payload(meta, data, query_demand.partition_bytes)
            .map_err(SqlError::Memory)?;
        let cleanup = effect::PreparedCleanupConfig::new(
            effect::PreparedCleanupPool::<SqlError>::prepare(
                &mem,
                meta,
                query_demand.total_cleanup_buffers,
                2,
            )
            .map_err(SqlError::Memory)?,
            mem.frames(
                meta,
                query_demand.total_cleanup_buffers,
                effect::PreparedCleanupPool::<SqlError>::frame_layout(),
            )
            .map_err(SqlError::Memory)?,
        );
        let panics = effect::PreparedPanicPool::prepare(
            &mem,
            meta,
            effect::PreparedPanicConfig {
                slots: query_demand.total_panic_slots,
                bytes_per_message: Bytes::new(64),
                overflow: effect::PanicMessageOverflow::Utf8Prefix,
            },
        )
        .map_err(SqlError::Memory)?;
        let _query_mem =
            crate::PreparedSqlQueryMemory::<u64>::prepare(&mem, data, query_cap, &panics, &cleanup)
                .map_err(SqlError::Memory)?;

        let captured_value = 7_u64;
        let captured_fn = move |_: &sqlx::TursoRow| Ok::<u64, crate::RowError>(captured_value);
        let decoder_demand =
            RowDecoder::<u64, ()>::pure_in_demand_for(&captured_fn).map_err(SqlError::Memory)?;
        let mem = prepare_exact_payload(meta, data, decoder_demand.partition_bytes)
            .map_err(SqlError::Memory)?;
        let _decoder: RowDecoder<u64, ()> = row! {
            project: captured_fn,
            memory: mem,
            region: data,
        }
        .map_err(SqlError::Memory)?;
        Ok(())
    }

    #[test]
    #[expect(
        clippy::too_many_lines,
        reason = "verifies upfront frame and recipe demands match runtime query and batch values"
    )]
    /// Verify upfront zero-probe `SqlClient` frame and recipe demands match runtime layouts and frame counts.
    fn upfront_client_frame_and_recipe_demands_match_runtime() -> Result<(), SqlError> {
        run_async(async {
        use effect::memory::RegionId;
        let meta = RegionId(0);
        let data = RegionId(1);

        let query_frame_demand = SqlClient::query_into_rows_atomic_frame_demand::<u64, ()>();
        let query_recipe_demand = SqlClient::query_into_rows_atomic_recipe_demand::<
            _,
            crate::PreparedSqlStatement,
            u64,
            (),
        >()
        .map_err(SqlError::Memory)?;
        let batch_frame_demand = SqlClient::batch_into_rows_atomic_frame_demand::<u64, ()>();
        let batch_recipe_demand = SqlClient::batch_into_rows_atomic_recipe_demand::<u64, ()>()
            .map_err(SqlError::Memory)?;
        let combined_recipe = query_recipe_demand
            .union(batch_recipe_demand)
            .map_err(SqlError::Memory)?;

        let recipe_bytes = combined_recipe
            .partition_bytes(1)
            .map_err(SqlError::Memory)?;
        let mem = prepare_exact_payload(meta, data, recipe_bytes).map_err(SqlError::Memory)?;
        let recipes = mem
            .frames(
                data,
                combined_recipe.frame_count,
                combined_recipe.frame_layout,
            )
            .map_err(SqlError::Memory)?;
        let observer = recipes.try_clone().map_err(SqlError::Memory)?;
        let native =
            sqlx::TursoPoolOptions::new().connect_lazy_with(sqlx::TursoConnectOptions::new());
        let client = SqlClient::new(native, recipes);

        let stmts = sql! {
            prepared_statement_pool;
            memory: mem,
            region: meta,
            capacity: crate::PreparedSqlStatementCapacity {
                statements: 1,
                sql_bytes: 32,
                bindings: 1,
                binding_bytes: 16,
            },
        }
        .map_err(SqlError::Memory)?;
        let batches = sql! {
            prepared_batch_pool;
            memory: mem,
            region: meta,
            capacity: crate::PreparedSqlBatchCapacity {
                batches: 1,
                statements_per_batch: 1,
            },
        }
        .map_err(SqlError::Memory)?;

        let stmt = sql! { prepared_statement; pool: stmts, text("SELECT 1"); }
            .map_err(SqlError::PreparedStatement)?;
        let rows_pool: Arc<PreparedSqlRowsPool<u64>> = Arc::new(
            sql! {
                prepared_rows;
                memory: mem,
                region: meta,
                capacity: crate::PreparedSqlRowsCapacity {
                    outputs: 1,
                    rows_per_output: 1,
                },
            }
            .map_err(SqlError::Memory)?,
        );
        let decoder: RowDecoder<u64, ()> = row! { project: |_| Ok::<u64, crate::RowError>(1), };
        let (query_effect, runtime_query_demand) =
            client.query_into_rows_atomic_with_frames(stmt, decoder, rows_pool);
        assert_eq!(observer.active(), query_recipe_demand.frame_count);
        assert_eq!(
            runtime_query_demand.outer_pending,
            query_frame_demand.outer_pending
        );
        assert_eq!(
            runtime_query_demand.outer_completion,
            query_frame_demand.outer_completion
        );
        assert_eq!(
            runtime_query_demand.cursor_pending,
            query_frame_demand.cursor_pending
        );
        assert_eq!(
            runtime_query_demand
                .maximum_layout()
                .map_err(SqlError::Memory)?,
            query_frame_demand
                .maximum_layout()
                .map_err(SqlError::Memory)?
        );
        drop(query_effect);
        assert_eq!(observer.active(), 0);

        let batch = sql! { prepared_batch; pool: batches, }.map_err(SqlError::PreparedStatement)?;
        let batch_rows: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<u64>>> = Arc::new(
            sql! {
                prepared_rows;
                memory: mem,
                region: meta,
                capacity: crate::PreparedSqlRowsCapacity {
                    outputs: 1,
                    rows_per_output: 1,
                },
            }
            .map_err(SqlError::Memory)?,
        );
        let decoder: RowDecoder<u64, ()> = row! { project: |_| Ok::<u64, crate::RowError>(1), };
        let (batch_effect, runtime_batch_demand) =
            client.batch_into_rows_atomic_with_frames(batch, decoder, batch_rows);
        assert_eq!(observer.active(), batch_recipe_demand.frame_count);
        assert_eq!(
            runtime_batch_demand.outer_pending,
            batch_frame_demand.outer_pending
        );
        assert_eq!(
            runtime_batch_demand.outer_completion,
            batch_frame_demand.outer_completion
        );
        assert_eq!(
            runtime_batch_demand
                .maximum_layout()
                .map_err(SqlError::Memory)?,
            batch_frame_demand
                .maximum_layout()
                .map_err(SqlError::Memory)?
        );
        drop(batch_effect);
        assert_eq!(observer.active(), 0);

        Ok(())
        })
    }
}
