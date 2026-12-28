//! True streaming `effect_sql::NativeCursor` actor, regional `PreparedQueue` actor
//! transport, quote-aware `sql!` statement assembly, row cell extraction, and cursor
//! linearity enforcement (ACL2 Domain 20).

use crate::abi::MandrillStatus;
use crate::ffi::map_memory_status;
use crate::memory::{clone_region_alloc, prepare_subregion_with_alloc};
use crate::runtime::MandrillRuntimeEnv;
use crate::sql::{OwnedSqlCell, OwnedSqlParam, SqlRowset, map_sql_error};
use effect::memory::{Bytes, Memory, MemoryPolicy, RegionAllocator, RegionId};
use effect::{
    Cancellation, Deferred, Exit, PanicMessageOverflow, PreparedCleanupConfig,
    PreparedCleanupPool, PreparedPanicConfig, PreparedPanicPool, PreparedQueue,
    PreparedQueueCapacity, QueueCapacity, QueueError, QueueShutdown,
};
use effect_server::partition_demand::{
    prepared_cleanup_pool_demand, prepared_panic_pool_demand, prepared_queue_demand,
};
use effect_sql::sqlx::{Column, Row, TursoRow, TypeInfo, ValueRef};
use effect_sql::{NativeCursor, NativeSession, SqlError, SqlStatement, sql};
use std::future::Future;
use std::num::NonZeroUsize;
use std::pin::pin;
use std::sync::Arc;
use std::task::Poll;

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
        let panic_cfg = PreparedPanicConfig {
            slots: panic_slots.max(1),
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

/// Offer a command onto a regional `PreparedQueue<T>` cooperatively honoring `cancel`.
pub async fn offer_prepared_command<T: Send + 'static>(
    queue: &PreparedQueue<T>,
    cmd: T,
    cancel: &Cancellation,
) -> Result<(), MandrillStatus> {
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
        Some(Exit::Die(_) | Exit::FinalizationFailed(_)) => Err(MandrillStatus::InternalDefect),
    }
}

/// Take the next command from a regional `PreparedQueue<T>` cooperatively honoring `cancel`.
pub async fn take_prepared_command<T: Send + 'static>(
    queue: &PreparedQueue<T>,
    cancel: &Cancellation,
) -> Result<T, MandrillStatus> {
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
        Some(Exit::Die(_) | Exit::FinalizationFailed(_)) => Err(MandrillStatus::InternalDefect),
    }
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

/// Build an `effect_sql::SqlStatement` via the `sql!` DSL macro supporting anonymous `?`,
/// numbered `?N`, and `$N` placeholders (skipping quoted literals and comments).
pub fn try_build_sql_statement(
    sql_text: &str,
    params: &[OwnedSqlParam],
) -> Result<Option<SqlStatement>, MandrillStatus> {
    if params.is_empty() {
        return sql! { text(sql_text); }
            .map(Some)
            .map_err(|e| map_sql_error(&e));
    }
    let Some(spans) = find_unquoted_placeholders(sql_text, params.len()) else {
        return Ok(None);
    };
    let Some(&first) = spans.first() else {
        return Ok(None);
    };
    let Some(first_param) = params.get(first.param_idx) else {
        return Ok(None);
    };
    let head = sql_text.get(..first.start).unwrap_or("");
    let second_start = spans.get(1).map_or(sql_text.len(), |s| s.start);
    let after_first = sql_text.get(first.end..second_start).unwrap_or("");
    let mut stmt = build_initial_param_statement(head, first_param, after_first)?;
    for idx in 1..spans.len() {
        let Some(&span) = spans.get(idx) else {
            break;
        };
        let Some(p) = params.get(span.param_idx) else {
            return Ok(None);
        };
        let next_start = spans
            .get(idx.saturating_add(1))
            .map_or(sql_text.len(), |s| s.start);
        let tail = sql_text.get(span.end..next_start).unwrap_or("");
        stmt = append_param_statement(stmt, p, tail)?;
    }
    Ok(Some(stmt))
}

/// Scan `sql_text` for unquoted `?` and `?N` placeholders, skipping string literals and SQL comments.
fn find_unquoted_placeholders(sql_text: &str, param_count: usize) -> Option<Vec<PlaceholderSpan>> {
    let bytes = sql_text.as_bytes();
    let mut out = Vec::new();
    let mut next_auto: usize = 0;
    let mut any_numbered = false;
    let mut i = 0;
    while i < bytes.len() {
        let Some(&b) = bytes.get(i) else {
            break;
        };
        if b == b'\'' || b == b'"' {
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
            let (end, param_idx) = parse_dollar_placeholder_at(sql_text, bytes, i, param_count)?;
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
    if out.is_empty() || (!any_numbered && out.len() != param_count) {
        return None;
    }
    Some(out)
}

fn parse_dollar_placeholder_at(
    sql_text: &str,
    bytes: &[u8],
    start: usize,
    param_count: usize,
) -> Option<(usize, usize)> {
    let mut end = start + 1;
    while bytes.get(end).is_some_and(u8::is_ascii_digit) {
        end += 1;
    }
    let n = sql_text.get(start + 1..end)?.parse::<usize>().ok()?;
    if n == 0 || n > param_count {
        return None;
    }
    Some((end, n - 1))
}

fn parse_placeholder_at(
    sql_text: &str,
    bytes: &[u8],
    start: usize,
    param_count: usize,
    next_auto: &mut usize,
) -> Option<(usize, usize, bool)> {
    let mut end = start + 1;
    while bytes.get(end).is_some_and(u8::is_ascii_digit) {
        end += 1;
    }
    if end > start + 1 {
        let n = sql_text.get(start + 1..end)?.parse::<usize>().ok()?;
        if n == 0 || n > param_count {
            return None;
        }
        *next_auto = n;
        Some((end, n - 1, true))
    } else {
        let idx = *next_auto;
        if idx >= param_count {
            return None;
        }
        *next_auto = idx + 1;
        Some((end, idx, false))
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

/// Extract a single `TursoRow` into a 1-row `SqlRowset` without buffering any subsequent rows.
pub fn extract_single_row(row: &TursoRow) -> Result<SqlRowset, MandrillStatus> {
    let col_names: Vec<String> = row.columns().iter().map(|c| c.name().to_owned()).collect();
    let mut cells = Vec::with_capacity(row.len());
    for col_idx in 0..row.len() {
        cells.push(extract_cell(row, col_idx)?);
    }
    Ok(SqlRowset {
        col_names,
        rows: vec![cells],
    })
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

/// Drain a `NativeCursor` into a `SqlRowset`, enforcing optional `max_rows` (`MandrillStatus::RowLimit`).
pub async fn collect_cursor_rowset(
    mut cursor: NativeCursor,
    max_rows: usize,
) -> Result<SqlRowset, MandrillStatus> {
    let mut col_names: Vec<String> = Vec::new();
    let mut rows: Vec<Vec<OwnedSqlCell>> = Vec::new();
    let res = loop {
        match cursor.next_row().await {
            Ok(Some(row)) => {
                if max_rows > 0 && rows.len() >= max_rows {
                    break Err(MandrillStatus::RowLimit);
                }
                if col_names.is_empty() {
                    col_names = row.columns().iter().map(|c| c.name().to_owned()).collect();
                }
                let mut cells = Vec::with_capacity(row.len());
                let mut cell_err = None;
                for col_idx in 0..row.len() {
                    match extract_cell(&row, col_idx) {
                        Ok(cell) => cells.push(cell),
                        Err(st) => {
                            cell_err = Some(st);
                            break;
                        }
                    }
                }
                if let Some(st) = cell_err {
                    break Err(st);
                }
                rows.push(cells);
            }
            Ok(None) => break Ok(SqlRowset { col_names, rows }),
            Err(e) => break Err(map_sql_error(&e)),
        }
    };
    let _ = cursor.close().await;
    res
}

/// Drive a streaming `NativeCursor` command loop, yielding ONE row per `Next` command
/// with zero `fetch_all` buffering and enforcing `max_rows` (`RowLimit`).
pub async fn drive_cursor_actor(
    env: &Arc<MandrillRuntimeEnv>,
    mut cursor: NativeCursor,
    owned_session: Option<NativeSession>,
    max_rows: usize,
    cmd_rx: &PreparedQueue<CursorCommand>,
    cancel: &Cancellation,
) -> u64 {
    let mut yielded: u64 = 0;
    let mut close_reply: Option<Deferred<(), MandrillStatus>> = None;
    loop {
        let Ok(cmd) = take_prepared_command(cmd_rx, cancel).await else {
            break;
        };
        match cmd {
            CursorCommand::Next { reply } => {
                let res = pull_one_cursor_row(&mut cursor, max_rows, &mut yielded).await;
                let exit = match res {
                    Ok(opt) => Exit::Success(opt),
                    Err(st) => Exit::Fail(st),
                };
                let _ = env.complete_deferred_now(&reply, exit);
            }
            CursorCommand::Close { reply } => {
                close_reply = Some(reply);
                break;
            }
        }
    }
    let _ = cursor.close().await;
    if let Some(session) = owned_session {
        let _ = session.close().await;
    }
    if let Some(reply) = close_reply {
        let _ = env.complete_deferred_now(&reply, Exit::Success(()));
    }
    yielded
}

async fn pull_one_cursor_row(
    cursor: &mut NativeCursor,
    max_rows: usize,
    yielded: &mut u64,
) -> Result<Option<SqlRowset>, MandrillStatus> {
    match cursor.next_row().await {
        Ok(Some(row)) => {
            let max_u64 = u64::try_from(max_rows).unwrap_or(u64::MAX);
            if max_rows > 0 && *yielded >= max_u64 {
                return Err(MandrillStatus::RowLimit);
            }
            let rowset = extract_single_row(&row)?;
            *yielded = yielded.saturating_add(1);
            Ok(Some(rowset))
        }
        Ok(None) => Ok(None),
        Err(e) => Err(map_sql_error(&e)),
    }
}

/// Offer a `CursorCommand` onto a cursor actor's regional `PreparedQueue`.
pub async fn offer_cursor_command(
    queue: &PreparedQueue<CursorCommand>,
    cmd: CursorCommand,
    cancel: &Cancellation,
) -> Result<(), MandrillStatus> {
    offer_prepared_command(queue, cmd, cancel).await
}
