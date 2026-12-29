//! True streaming `effect_sql::NativeCursor` actor, regional `PreparedQueue` actor
//! transport, quote-aware `sql!` statement assembly, row cell extraction, and cursor
//! linearity enforcement (ACL2 Domain 20).

use crate::abi::MandrillStatus;
use crate::ffi::map_memory_status;
use crate::memory::{clone_region_alloc, prepare_subregion_with_alloc};
use crate::runtime::MandrillRuntimeEnv;
use crate::sql::{OwnedSqlCell, OwnedSqlParam, SqlRowset, map_sql_error};
use crate::sql_telemetry::mandrill_status_code_str;
use effect::memory::{
    Bytes, Memory, MemoryError, MemoryPolicy, MetadataLock, RegionAllocator, RegionId,
};
use effect::{
    Deferred, Effect, Exit, LogLevel, PanicMessageOverflow, PreparedCleanupConfig,
    PreparedCleanupPool, PreparedPanicConfig, PreparedPanicPool, PreparedQueue,
    PreparedQueueCapacity, QueueCapacity, QueueError, QueueShutdown, effect, effect_future,
    effect_try_future,
};
use effect_server::partition_demand::{
    prepared_cleanup_pool_demand, prepared_panic_pool_demand, prepared_queue_demand,
};
use effect_sql::sqlx::{Column, Row, TursoRow, TypeInfo, ValueRef};
use effect_sql::{
    NativeCursor, NativeSession, PreparedSqlBindingRef, PreparedSqlStatement,
    PreparedSqlStatementError, PreparedSqlStatementPool, SqlError, SqlStatement, sql,
};
use effect_tracing::SinkFieldValue;
use std::future::Future;
use std::num::NonZeroUsize;
use std::pin::pin;
use std::sync::Arc;
use std::task::Poll;
use std::time::Instant;

/// Optional zero-allocation `OTel` context carried by SQL row/cursor extractors.
pub struct SqlCursorOtel {
    pub env: Arc<MandrillRuntimeEnv>,
    pub cursor_id: u64,
}

impl SqlCursorOtel {
    #[must_use]
    pub fn clone_shared(&self) -> Self {
        Self {
            env: Arc::clone(&self.env),
            cursor_id: self.cursor_id,
        }
    }
}

const SQL_ACTOR_PANIC_MSG_BYTES: usize = 128;
const SQL_ACTOR_CLEANUP_ENTRIES: usize = 4;

/// Configuration for preparing a regional `PreparedQueue` inside `REGION_SQL`.
#[derive(Clone, Copy)]
pub struct ActorQueueSpec {
    pub region: RegionId,
    pub capacity: NonZeroUsize,
    pub producers: usize,
    pub takers: usize,
    pub label: &'static str,
}

/// Regional actor command queue carved strictly from `REGION_SQL` via `PreparedQueue<T>`.
/// Field drop order retires `queue` before `memory` so all slots release back to the
/// subregion before the subregion frees its backing to `REGION_SQL`.
pub struct RegionalActorQueue<T: Send + 'static> {
    pub queue: PreparedQueue<T>,
    memory: Memory<'static>,
}

impl<T: Send + 'static> RegionalActorQueue<T> {
    /// Prepare a bounded regional `PreparedQueue<T>` inside a `REGION_SQL` subregion.
    pub fn prepare(
        alloc: &RegionAllocator<'static>,
        spec: ActorQueueSpec,
    ) -> Result<Self, MandrillStatus> {
        let logical = QueueCapacity::Bounded(spec.capacity);
        let payloads = spec
            .capacity
            .get()
            .checked_add(spec.producers)
            .and_then(|n| n.checked_add(spec.takers))
            .ok_or(MandrillStatus::InvalidConfig)?;
        let phys = PreparedQueueCapacity {
            payloads,
            producers: spec.producers,
            takers: spec.takers,
        };
        let qd = PreparedQueue::<T>::demand(logical, phys).map_err(map_memory_status)?;
        let panic_slots = qd
            .shutdown_panic_slots
            .checked_add(
                spec.producers
                    .checked_mul(qd.offer_panic_slots)
                    .ok_or(MandrillStatus::InvalidConfig)?,
            )
            .and_then(|n| n.checked_add(spec.takers.checked_mul(qd.take_panic_slots)?))
            .ok_or(MandrillStatus::InvalidConfig)?;
        let cleanup_count = 2_usize
            .checked_add(spec.producers)
            .and_then(|n| n.checked_add(spec.takers))
            .ok_or(MandrillStatus::InvalidConfig)?;
        let panic_slots_nz = NonZeroUsize::new(panic_slots)
            .ok_or(MandrillStatus::InvalidConfig)?
            .get();
        let panic_cfg = PreparedPanicConfig {
            slots: panic_slots_nz,
            bytes_per_message: Bytes::new(SQL_ACTOR_PANIC_MSG_BYTES),
            overflow: PanicMessageOverflow::Utf8Prefix,
        };
        let demand = prepared_queue_demand::<T>(logical, phys)
            .and_then(|d| d.checked_add(prepared_panic_pool_demand(panic_cfg)?))
            .and_then(|d| {
                d.checked_add(prepared_cleanup_pool_demand::<QueueError>(
                    cleanup_count,
                    SQL_ACTOR_CLEANUP_ENTRIES,
                )?)
            })
            .map_err(map_memory_status)?;
        let cloned = clone_region_alloc(alloc, spec.label).map_err(|(st, _)| st)?;
        let prepared = prepare_subregion_with_alloc(
            cloned,
            spec.region,
            demand,
            MemoryPolicy::PreparedReuse,
            spec.label,
        )
        .map_err(|(st, _)| st)?;
        let panics = PreparedPanicPool::prepare(&prepared, spec.region, panic_cfg)
            .map_err(map_memory_status)?;
        let cleanup_pool = PreparedCleanupPool::<QueueError>::prepare(
            &prepared,
            spec.region,
            cleanup_count,
            SQL_ACTOR_CLEANUP_ENTRIES,
        )
        .map_err(map_memory_status)?;
        let cleanup_frames = prepared
            .frames(
                spec.region,
                cleanup_count,
                PreparedCleanupPool::<QueueError>::frame_layout(),
            )
            .map_err(map_memory_status)?;
        let cleanup = PreparedCleanupConfig::new(cleanup_pool, cleanup_frames);
        let queue =
            PreparedQueue::prepare(&prepared, spec.region, logical, phys, &cleanup, &panics)
                .map_err(map_memory_status)?;
        Ok(Self {
            queue,
            memory: prepared.seal(),
        })
    }

    /// Share ownership of this regional queue and its subregion backing without heap allocation.
    pub fn try_clone(&self) -> Result<Self, MandrillStatus> {
        let queue = self.queue.try_clone().map_err(map_memory_status)?;
        let memory = self.memory.try_clone().map_err(map_memory_status)?;
        Ok(Self { queue, memory })
    }

    /// Shut down the regional queue, close subregion admission, and release handles in drop order.
    pub fn close(self) {
        let _ = self.queue.shutdown_now(QueueShutdown::Discard);
        self.memory.close();
        drop(self);
    }
}

/// Convert a 5-channel `Exit<T, MandrillStatus>` into `Result<T, MandrillStatus>`.
pub fn exit_to_result<T>(exit: Exit<T, MandrillStatus>) -> Result<T, MandrillStatus> {
    match exit {
        Exit::Success(val) => Ok(val),
        Exit::Fail(st) => Err(st),
        Exit::Interrupted => Err(MandrillStatus::Cancelled),
        Exit::Die(_) | Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
    }
}

/// Build a lazy `Effect` offering a command onto a regional `PreparedQueue<T>`,
/// cooperatively honoring cancellation.
pub fn offer_prepared_command_effect<T: Send + 'static>(
    queue: PreparedQueue<T>,
    cmd: T,
) -> Effect<(), MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |cancel| async move {
            if cancel.is_requested() {
                return Err(MandrillStatus::Cancelled);
            }
            let offer = queue
                .offer_native(move || cmd)
                .map_err(|(err, _)| map_memory_status(err))?;
            let mut cancelled = cancel.reserve_wait_owned().map_err(map_memory_status)?;
            let mut offer = pin!(offer);
            let outcome = core::future::poll_fn(|cx| {
                if let Poll::Ready(exit) = offer.as_mut().poll(cx) {
                    return Poll::Ready(Some(exit));
                }
                if cancel.is_requested() || cancelled.poll_wait(cx).is_ready() {
                    return Poll::Ready(None);
                }
                Poll::Pending
            })
            .await;
            match outcome {
                Some(Exit::Success(())) => Ok(()),
                Some(Exit::Fail(QueueError::Shutdown)) => Err(MandrillStatus::Closed),
                Some(Exit::Interrupted) | None => Err(MandrillStatus::Cancelled),
                Some(Exit::Die(_) | Exit::FinalizationFailed(_)) => {
                    Err(MandrillStatus::InternalDefect)
                }
            }
        },
        on_error: core::convert::identity,
    }
}

/// Build a lazy `Effect` taking the next command from a regional `PreparedQueue<T>`,
/// cooperatively honoring cancellation.
pub fn take_prepared_command_effect<T: Send + 'static>(
    queue: PreparedQueue<T>,
) -> Effect<T, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |cancel| async move {
            if cancel.is_requested() {
                return Err(MandrillStatus::Cancelled);
            }
            let take = queue.take_native().map_err(map_memory_status)?;
            let mut cancelled = cancel.reserve_wait_owned().map_err(map_memory_status)?;
            let mut take = pin!(take);
            let outcome = core::future::poll_fn(|cx| {
                if let Poll::Ready(exit) = take.as_mut().poll(cx) {
                    return Poll::Ready(Some(exit));
                }
                if cancel.is_requested() || cancelled.poll_wait(cx).is_ready() {
                    return Poll::Ready(None);
                }
                Poll::Pending
            })
            .await;
            match outcome {
                Some(Exit::Success(item)) => Ok(item.into_inner()),
                Some(Exit::Fail(QueueError::Shutdown)) => Err(MandrillStatus::Closed),
                Some(Exit::Interrupted) | None => Err(MandrillStatus::Cancelled),
                Some(Exit::Die(_) | Exit::FinalizationFailed(_)) => {
                    Err(MandrillStatus::InternalDefect)
                }
            }
        },
        on_error: core::convert::identity,
    }
}

/// Build a lazy `Effect` offering `cmd` onto a regional actor queue and awaiting `reply`,
/// releasing the regional queue handle immediately after the reply resolves.
pub fn request_actor_effect<Cmd: Send + 'static, A: Send + 'static>(
    env: Arc<MandrillRuntimeEnv>,
    queue: RegionalActorQueue<Cmd>,
    cmd: Cmd,
    reply: Deferred<A, MandrillStatus>,
) -> Result<Effect<A, MandrillStatus, MandrillRuntimeEnv>, MandrillStatus> {
    let offer_queue = queue.queue.try_clone().map_err(map_memory_status)?;
    let offer_eff = offer_prepared_command_effect(offer_queue, cmd);
    let hold = Arc::new(MetadataLock::new(Some(queue)));
    Ok(effect! {
        bind;
        program: offer_eff,
        body: move |()| {
            let env_wait = Arc::clone(&env);
            let reply_wait = reply.clone();
            let hold_wait = Arc::clone(&hold);
            effect_try_future! {
                once;
                body: move |cancel| async move {
                    let res = exit_to_result(env_wait.await_deferred(&reply_wait, cancel).await);
                    drop(hold_wait.with(Option::take));
                    res
                },
                on_error: core::convert::identity,
            }
        },
    })
}

/// Command sent to a live streaming `NativeCursor` actor.
pub enum CursorCommand {
    Next {
        reply: Deferred<Option<SqlRowset>, MandrillStatus>,
    },
    Close {
        reply: Deferred<(), MandrillStatus>,
    },
}

/// Metadata entry tracking an open cursor for strict linearity checks.
pub struct LiveCursorEntry {
    pub pool_id: u64,
    pub tx_id: u64,
    pub queue: RegionalActorQueue<CursorCommand>,
}

#[derive(Clone, Copy)]
struct PlaceholderSpan {
    start: usize,
    end: usize,
    param_idx: usize,
}

/// Build an `effect_sql::SqlStatement` strictly via the `sql!` DSL macro supporting anonymous `?`,
/// numbered `?N`, and `$N` placeholders (skipping quoted literals and comments).
/// Fails closed with `MandrillStatus::InvalidArg` on any malformed or mismatched placeholders.
pub fn try_build_sql_statement(
    sql_text: &str,
    params: &[OwnedSqlParam],
) -> Result<SqlStatement, MandrillStatus> {
    let spans = find_unquoted_placeholders(sql_text, params.len())?;
    if params.is_empty() {
        return sql! { text(sql_text); }.map_err(|e| map_sql_error(&e));
    }
    let first = spans.first().ok_or(MandrillStatus::InvalidArg)?;
    let first_param = params
        .get(first.param_idx)
        .ok_or(MandrillStatus::InvalidArg)?;
    let head = sql_text.get(..first.start).unwrap_or("");
    let second_start = spans.get(1).map_or(sql_text.len(), |s| s.start);
    let after_first = sql_text.get(first.end..second_start).unwrap_or("");
    let mut stmt = build_initial_param_statement(head, first_param, after_first)?;
    for idx in 1..spans.len() {
        let Some(&span) = spans.get(idx) else {
            break;
        };
        let p = params
            .get(span.param_idx)
            .ok_or(MandrillStatus::InvalidArg)?;
        let next_start = spans
            .get(idx.saturating_add(1))
            .map_or(sql_text.len(), |s| s.start);
        let tail = sql_text.get(span.end..next_start).unwrap_or("");
        stmt = append_param_statement(stmt, p, tail)?;
    }
    Ok(stmt)
}

fn to_prepared_binding_ref(param: &OwnedSqlParam) -> PreparedSqlBindingRef<'_> {
    match param {
        OwnedSqlParam::Null => PreparedSqlBindingRef::Null,
        OwnedSqlParam::Int64(v) => PreparedSqlBindingRef::Integer(*v),
        OwnedSqlParam::Float64(v) => PreparedSqlBindingRef::Real(*v),
        OwnedSqlParam::Bool(v) => PreparedSqlBindingRef::Integer(i64::from(*v)),
        OwnedSqlParam::Text(s) => PreparedSqlBindingRef::Text(s),
        OwnedSqlParam::Blob(b) => PreparedSqlBindingRef::Blob(b),
    }
}

fn finish_staged_statement(
    res: Result<PreparedSqlStatement, PreparedSqlStatementError>,
) -> Result<Option<PreparedSqlStatement>, MandrillStatus> {
    match res {
        Ok(stmt) => Ok(Some(stmt)),
        Err(PreparedSqlStatementError::Memory(err)) => {
            if matches!(err, MemoryError::ValueTooLarge { .. } | MemoryError::NoSlot) {
                Ok(None)
            } else {
                Err(map_memory_status(err))
            }
        }
        Err(
            PreparedSqlStatementError::InvalidIdentifier | PreparedSqlStatementError::InvalidSql,
        ) => Err(MandrillStatus::InvalidArg),
    }
}

/// Stage a parameterized SQL statement inside `pool` (`REGION_SQL`) using the same quote-aware
/// placeholder scanner as [`try_build_sql_statement`]. Returns `Ok(None)` if the pool has no
/// free slot or the statement exceeds fixed per-slot capacity, and `Err` on validation failure.
pub fn try_stage_prepared_sql_statement(
    pool: &PreparedSqlStatementPool,
    sql_text: &str,
    params: &[OwnedSqlParam],
) -> Result<Option<PreparedSqlStatement>, MandrillStatus> {
    let spans = find_unquoted_placeholders(sql_text, params.len())?;
    if params.is_empty() {
        return finish_staged_statement(sql! {
            prepared_statement;
            pool: pool,
            text(sql_text);
        });
    }
    let mut normalized = String::with_capacity(sql_text.len());
    let mut bindings = Vec::with_capacity(spans.len());
    let mut cursor: usize = 0;
    for span in spans {
        normalized.push_str(sql_text.get(cursor..span.start).unwrap_or(""));
        normalized.push('?');
        let param = params
            .get(span.param_idx)
            .ok_or(MandrillStatus::InvalidArg)?;
        bindings.push(to_prepared_binding_ref(param));
        cursor = span.end;
    }
    normalized.push_str(sql_text.get(cursor..).unwrap_or(""));
    finish_staged_statement(sql! {
        prepared_statement;
        pool: pool,
        text(normalized.as_str());
        bindings(bindings);
    })
}

/// Scan `sql_text` for unquoted `?`, `?N`, and `$N` placeholders, skipping quoted strings,
/// quoted identifiers, and SQL comments. Rejects malformed or mismatched placeholders fail-closed.
fn find_unquoted_placeholders(
    sql_text: &str,
    param_count: usize,
) -> Result<Vec<PlaceholderSpan>, MandrillStatus> {
    let bytes = sql_text.as_bytes();
    let mut out = Vec::new();
    let mut next_auto: usize = 0;
    let mut any_numbered = false;
    let mut i = 0;
    while i < bytes.len() {
        let Some(&b) = bytes.get(i) else {
            break;
        };
        if b == b'\'' || b == b'"' || b == b'`' {
            i = skip_quoted(bytes, i, b);
        } else if b == b'-' && bytes.get(i + 1) == Some(&b'-') {
            i = skip_line_comment(bytes, i + 2);
        } else if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
            i = skip_block_comment(bytes, i + 2);
        } else if b == b'?' {
            let (end, param_idx, numbered) =
                parse_placeholder_at(sql_text, bytes, i, param_count, &mut next_auto)?;
            any_numbered |= numbered;
            out.push(PlaceholderSpan {
                start: i,
                end,
                param_idx,
            });
            i = end;
        } else if b == b'$' && bytes.get(i + 1).is_some_and(u8::is_ascii_digit) {
            let (end, param_idx) =
                parse_dollar_placeholder_at(sql_text, bytes, i, param_count, &mut next_auto)?;
            any_numbered = true;
            out.push(PlaceholderSpan {
                start: i,
                end,
                param_idx,
            });
            i = end;
        } else {
            i += 1;
        }
    }
    if param_count == 0 {
        return Ok(out);
    }
    if out.is_empty() || (!any_numbered && out.len() != param_count) {
        return Err(MandrillStatus::InvalidArg);
    }
    Ok(out)
}

fn parse_dollar_placeholder_at(
    sql_text: &str,
    bytes: &[u8],
    start: usize,
    param_count: usize,
    next_auto: &mut usize,
) -> Result<(usize, usize), MandrillStatus> {
    let mut end = start + 1;
    while bytes.get(end).is_some_and(u8::is_ascii_digit) {
        end += 1;
    }
    let n = sql_text
        .get(start + 1..end)
        .and_then(|s| s.parse::<usize>().ok())
        .ok_or(MandrillStatus::InvalidArg)?;
    if n == 0 || n > param_count {
        return Err(MandrillStatus::InvalidArg);
    }
    *next_auto = (*next_auto).max(n);
    Ok((end, n - 1))
}

fn parse_placeholder_at(
    sql_text: &str,
    bytes: &[u8],
    start: usize,
    param_count: usize,
    next_auto: &mut usize,
) -> Result<(usize, usize, bool), MandrillStatus> {
    let mut end = start + 1;
    while bytes.get(end).is_some_and(u8::is_ascii_digit) {
        end += 1;
    }
    if end > start + 1 {
        let n = sql_text
            .get(start + 1..end)
            .and_then(|s| s.parse::<usize>().ok())
            .ok_or(MandrillStatus::InvalidArg)?;
        if n == 0 || n > param_count {
            return Err(MandrillStatus::InvalidArg);
        }
        *next_auto = (*next_auto).max(n);
        Ok((end, n - 1, true))
    } else {
        let idx = *next_auto;
        if idx >= param_count {
            return Err(MandrillStatus::InvalidArg);
        }
        *next_auto = idx + 1;
        Ok((end, idx, false))
    }
}

fn skip_quoted(bytes: &[u8], start: usize, quote: u8) -> usize {
    let mut i = start + 1;
    while i < bytes.len() {
        if bytes.get(i) == Some(&quote) {
            if bytes.get(i + 1) == Some(&quote) {
                i += 2;
                continue;
            }
            return i + 1;
        }
        i += 1;
    }
    bytes.len()
}

fn skip_line_comment(bytes: &[u8], mut i: usize) -> usize {
    while i < bytes.len() {
        if bytes.get(i) == Some(&b'\n') {
            return i + 1;
        }
        i += 1;
    }
    bytes.len()
}

fn skip_block_comment(bytes: &[u8], mut i: usize) -> usize {
    while i + 1 < bytes.len() {
        if bytes.get(i) == Some(&b'*') && bytes.get(i + 1) == Some(&b'/') {
            return i + 2;
        }
        i += 1;
    }
    bytes.len()
}

fn build_initial_param_statement(
    head: &str,
    param: &OwnedSqlParam,
    tail: &str,
) -> Result<SqlStatement, MandrillStatus> {
    let res = match param {
        OwnedSqlParam::Null => sql! { text(head); param(Option::<i64>::None); text(tail); },
        OwnedSqlParam::Int64(v) => sql! { text(head); param(*v); text(tail); },
        OwnedSqlParam::Float64(v) => sql! { text(head); param(*v); text(tail); },
        OwnedSqlParam::Bool(v) => sql! { text(head); param(*v); text(tail); },
        OwnedSqlParam::Text(s) => sql! { text(head); param(s.clone()); text(tail); },
        OwnedSqlParam::Blob(b) => sql! { text(head); param(b.clone()); text(tail); },
    };
    res.map_err(|e| map_sql_error(&e))
}

fn append_param_statement(
    prev: SqlStatement,
    param: &OwnedSqlParam,
    tail: &str,
) -> Result<SqlStatement, MandrillStatus> {
    let res = match param {
        OwnedSqlParam::Null => sql! { fragment(prev); param(Option::<i64>::None); text(tail); },
        OwnedSqlParam::Int64(v) => sql! { fragment(prev); param(*v); text(tail); },
        OwnedSqlParam::Float64(v) => sql! { fragment(prev); param(*v); text(tail); },
        OwnedSqlParam::Bool(v) => sql! { fragment(prev); param(*v); text(tail); },
        OwnedSqlParam::Text(s) => sql! { fragment(prev); param(s.clone()); text(tail); },
        OwnedSqlParam::Blob(b) => sql! { fragment(prev); param(b.clone()); text(tail); },
    };
    res.map_err(|e| map_sql_error(&e))
}

fn emit_row_decode_failed(otel: Option<&SqlCursorOtel>, row: &TursoRow, idx: usize, st: MandrillStatus) {
    let Some(ctx) = otel else {
        return;
    };
    let col_name = row.columns().get(idx).map_or("", Column::name);
    ctx.env.otel_emit_borrowed(
        LogLevel::Error,
        "effect_sql::row",
        "sql.row.decode_failed",
        &[
            ("column", SinkFieldValue::Str(col_name)),
            (
                "ordinal",
                SinkFieldValue::I64(i64::try_from(idx).unwrap_or(i64::MAX)),
            ),
            ("err", SinkFieldValue::Str(mandrill_status_code_str(st))),
        ],
    );
}

fn extract_row_cells(
    row: &TursoRow,
    otel: Option<&SqlCursorOtel>,
) -> Result<Vec<OwnedSqlCell>, MandrillStatus> {
    let mut cells = Vec::with_capacity(row.len());
    for col_idx in 0..row.len() {
        cells.push(extract_cell_observed(row, col_idx, otel)?);
    }
    Ok(cells)
}

/// Extract a single `TursoRow` into a 1-row `SqlRowset` without buffering any subsequent rows.
pub fn extract_single_row(
    row: &TursoRow,
    otel: Option<&SqlCursorOtel>,
) -> Result<SqlRowset, MandrillStatus> {
    let col_names: Vec<String> = row.columns().iter().map(|c| c.name().to_owned()).collect();
    let cells = extract_row_cells(row, otel)?;
    Ok(SqlRowset {
        col_names,
        rows: vec![cells],
    })
}

fn extract_cell_observed(
    row: &TursoRow,
    idx: usize,
    otel: Option<&SqlCursorOtel>,
) -> Result<OwnedSqlCell, MandrillStatus> {
    let res = extract_cell(row, idx);
    if let Err(st) = res {
        emit_row_decode_failed(otel, row, idx, st);
    }
    res
}

/// Extract one typed cell from `row` at `idx`.
pub fn extract_cell(row: &TursoRow, idx: usize) -> Result<OwnedSqlCell, MandrillStatus> {
    let raw = row
        .try_get_raw(idx)
        .map_err(|e| map_sql_error(&SqlError::Provider(e)))?;
    if raw.is_null() {
        return Ok(OwnedSqlCell::Null);
    }
    let type_name = raw.type_info().name().to_ascii_uppercase();
    if (type_name == "BOOLEAN" || type_name == "BOOL")
        && let Ok(b) = row.try_get::<bool, _>(idx)
    {
        return Ok(OwnedSqlCell::Bool(b));
    }
    if type_name.contains("INT")
        && let Ok(v) = row.try_get::<i64, _>(idx)
    {
        return Ok(OwnedSqlCell::Int64(v));
    }
    if (type_name.contains("REAL") || type_name.contains("FLOAT") || type_name.contains("DOUB"))
        && let Ok(v) = row.try_get::<f64, _>(idx)
    {
        return Ok(OwnedSqlCell::Float64(v));
    }
    if type_name.contains("BLOB")
        && let Ok(v) = row.try_get::<Vec<u8>, _>(idx)
    {
        return Ok(OwnedSqlCell::Blob(v.into_boxed_slice()));
    }
    if let Ok(s) = row.try_get::<String, _>(idx) {
        return Ok(OwnedSqlCell::Text(s.into_bytes().into_boxed_slice()));
    }
    if let Ok(v) = row.try_get::<i64, _>(idx) {
        return Ok(OwnedSqlCell::Int64(v));
    }
    if let Ok(v) = row.try_get::<f64, _>(idx) {
        return Ok(OwnedSqlCell::Float64(v));
    }
    let blob = row
        .try_get::<Vec<u8>, _>(idx)
        .map_err(|e| map_sql_error(&SqlError::Provider(e)))?;
    Ok(OwnedSqlCell::Blob(blob.into_boxed_slice()))
}

fn log_cursor_closed(
    otel: Option<&SqlCursorOtel>,
    yielded: u64,
    hit_eof: bool,
    started: Instant,
) {
    let Some(ctx) = otel else {
        return;
    };
    let dur_ms = started.elapsed().as_secs_f64() * 1_000.0;
    let close_reason = if hit_eof { "eof" } else { "early_drop" };
    ctx.env.otel_emit_borrowed(
        LogLevel::Debug,
        "effect_sql::cursor",
        "sql.cursor.closed",
        &[
            (
                "cursor",
                SinkFieldValue::I64(i64::try_from(ctx.cursor_id).unwrap_or(i64::MAX)),
            ),
            (
                "yielded",
                SinkFieldValue::I64(i64::try_from(yielded).unwrap_or(i64::MAX)),
            ),
            ("close_reason", SinkFieldValue::Str(close_reason)),
            ("dur_ms", SinkFieldValue::F64(dur_ms)),
        ],
    );
}

/// Build a lazy `Effect` draining a `NativeCursor` into a `SqlRowset`, enforcing optional
/// `max_rows` (`MandrillStatus::RowLimit`) and closing the cursor on completion.
pub fn collect_cursor_rowset_effect(
    mut cursor: NativeCursor,
    max_rows: usize,
    otel: Option<SqlCursorOtel>,
) -> Effect<SqlRowset, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let started = Instant::now();
            let mut col_names: Vec<String> = Vec::new();
            let mut rows: Vec<Vec<OwnedSqlCell>> = Vec::new();
            let mut hit_eof = false;
            let res = loop {
                match cursor.next_row().await {
                    Ok(Some(row)) => {
                        if max_rows > 0 && rows.len() >= max_rows {
                            break Err(MandrillStatus::RowLimit);
                        }
                        if col_names.is_empty() {
                            col_names =
                                row.columns().iter().map(|c| c.name().to_owned()).collect();
                        }
                        match extract_row_cells(&row, otel.as_ref()) {
                            Ok(cells) => rows.push(cells),
                            Err(st) => break Err(st),
                        }
                    }
                    Ok(None) => {
                        hit_eof = true;
                        break Ok(SqlRowset { col_names, rows });
                    }
                    Err(e) => break Err(map_sql_error(&e)),
                }
            };
            let yielded = res.as_ref().map_or(0_u64, |rs| {
                u64::try_from(rs.rows.len()).unwrap_or(u64::MAX)
            });
            let _ = cursor.close().await;
            log_cursor_closed(otel.as_ref(), yielded, hit_eof, started);
            res
        },
        on_error: core::convert::identity,
    }
}

type CursorRowOutcome = Result<Option<SqlRowset>, MandrillStatus>;
type CursorStepOutcome = (NativeCursor, CursorRowOutcome);

fn pull_one_cursor_row_effect(
    mut cursor: NativeCursor,
    max_rows: usize,
    yielded: u64,
    otel: Option<SqlCursorOtel>,
) -> Effect<CursorStepOutcome, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let res = match cursor.next_row().await {
                Ok(Some(row)) => {
                    let max_u64 = u64::try_from(max_rows).unwrap_or(u64::MAX);
                    if max_rows > 0 && yielded >= max_u64 {
                        Err(MandrillStatus::RowLimit)
                    } else {
                        extract_single_row(&row, otel.as_ref()).map(Some)
                    }
                }
                Ok(None) => Ok(None),
                Err(e) => Err(map_sql_error(&e)),
            };
            Ok((cursor, res))
        },
        on_error: core::convert::identity,
    }
}

fn finish_cursor_step(
    env: &Arc<MandrillRuntimeEnv>,
    reply: &Deferred<Option<SqlRowset>, MandrillStatus>,
    step_exit: Exit<CursorStepOutcome, MandrillStatus>,
    yielded: &mut u64,
    hit_eof: &mut bool,
) -> Option<NativeCursor> {
    match step_exit {
        Exit::Success((next_cur, res)) => {
            if matches!(res, Ok(Some(_))) {
                *yielded = yielded.saturating_add(1);
            } else if matches!(res, Ok(None)) {
                *hit_eof = true;
            }
            let reply_exit = match res {
                Ok(opt) => Exit::Success(opt),
                Err(st) => Exit::Fail(st),
            };
            let _ = env.complete_deferred_now(reply, reply_exit);
            Some(next_cur)
        }
        Exit::Fail(st) => {
            let _ = env.complete_deferred_now(reply, Exit::Fail(st));
            None
        }
        Exit::Interrupted => {
            let _ = env.complete_deferred_now(reply, Exit::Fail(MandrillStatus::Cancelled));
            None
        }
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            let _ = env.complete_deferred_now(reply, Exit::Fail(MandrillStatus::InternalDefect));
            None
        }
    }
}

struct CursorActorClose {
    cursor_opt: Option<NativeCursor>,
    owned_session: Option<NativeSession>,
    otel: Option<SqlCursorOtel>,
    yielded: u64,
    hit_eof: bool,
    started: Instant,
    close_reply: Option<Deferred<(), MandrillStatus>>,
}

async fn close_cursor_actor_resources(env: &Arc<MandrillRuntimeEnv>, close: CursorActorClose) {
    if let Some(cur) = close.cursor_opt {
        let _ = cur.close().await;
    }
    if let Some(session) = close.owned_session {
        let _ = session.close().await;
        drop(session);
    }
    log_cursor_closed(
        close.otel.as_ref(),
        close.yielded,
        close.hit_eof,
        close.started,
    );
    if let Some(reply) = close.close_reply {
        let _ = env.complete_deferred_now(&reply, Exit::Success(()));
        drop(reply);
    }
}

/// Build a lazy `Effect` driving a streaming `NativeCursor` command loop, yielding ONE row per
/// `Next` command with zero `fetch_all` buffering and enforcing `max_rows` (`RowLimit`).
pub fn drive_cursor_actor_effect(
    cursor: NativeCursor,
    owned_session: Option<NativeSession>,
    max_rows: usize,
    cmd_rx: PreparedQueue<CursorCommand>,
    otel: Option<SqlCursorOtel>,
) -> Effect<u64, MandrillStatus, MandrillRuntimeEnv> {
    let state = Arc::new(MetadataLock::new(Some((cursor, owned_session, cmd_rx, otel))));
    effect_future! {
        exit_with_context;
        body: move |env: Arc<MandrillRuntimeEnv>, ctx| {
            let state = Arc::clone(&state);
            async move {
                let Some((cursor, owned_session, cmd_rx, otel)) = state.with(Option::take) else {
                    return Exit::Fail(MandrillStatus::Closed);
                };
                let started = Instant::now();
                let mut cursor_opt = Some(cursor);
                let mut yielded: u64 = 0;
                let mut hit_eof = false;
                let mut close_reply: Option<Deferred<(), MandrillStatus>> = None;
                loop {
                    let Ok(take_q) = cmd_rx.try_clone() else { break; };
                    let cmd_exit = effect! { run_in_context; context: ctx, program: take_prepared_command_effect(take_q), environment: Arc::clone(&env) }.await;
                    let Exit::Success(cmd) = cmd_exit else { break; };
                    match cmd {
                        CursorCommand::Next { reply } => {
                            let Some(cur) = cursor_opt.take() else {
                                let _ = env.complete_deferred_now(&reply, Exit::Fail(MandrillStatus::Closed));
                                drop(reply);
                                break;
                            };
                            let step_prog = pull_one_cursor_row_effect(cur, max_rows, yielded, otel.as_ref().map(SqlCursorOtel::clone_shared));
                            let step_exit = effect! { run_in_context; context: ctx, program: step_prog, environment: Arc::clone(&env) }.await;
                            cursor_opt = finish_cursor_step(&env, &reply, step_exit, &mut yielded, &mut hit_eof);
                            drop(reply);
                            if cursor_opt.is_none() { break; }
                        }
                        CursorCommand::Close { reply } => { close_reply = Some(reply); break; }
                    }
                }
                drop(cmd_rx);
                close_cursor_actor_resources(&env, CursorActorClose { cursor_opt, owned_session, otel, yielded, hit_eof, started, close_reply }).await;
                Exit::Success(yielded)
            }
        },
    }
}
