//! True streaming `effect_sql::NativeCursor` actor, quote-aware `sql!` statement
//! assembly, row cell extraction, and cursor linearity enforcement (ACL2 Domain 20).

use crate::abi::MandrillStatus;
use crate::runtime::MandrillRuntimeEnv;
use crate::sql::{OwnedSqlCell, OwnedSqlParam, SqlRowset, map_sql_error};
use effect::{AsyncQueue, Cancellation, Deferred, Exit, QueueError};
use effect_sql::sqlx::{Column, Row, TursoRow, TypeInfo, ValueRef};
use effect_sql::{NativeCursor, NativeSession, SqlError, SqlStatement, sql};
use std::sync::Arc;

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
    pub queue: AsyncQueue<CursorCommand>,
}

#[derive(Clone, Copy)]
struct PlaceholderSpan {
    start: usize,
    end: usize,
    param_idx: usize,
}

/// Build an `effect_sql::SqlStatement` via the `sql!` DSL macro supporting both anonymous `?`
/// and numbered `?N` placeholders (skipping quoted literals and comments).
#[expect(
    clippy::result_large_err,
    reason = "preserves effect_sql::SqlError across statement construction"
)]
pub fn try_build_sql_statement(
    sql_text: &str,
    params: &[OwnedSqlParam],
) -> Result<Option<SqlStatement>, SqlError> {
    if params.is_empty() {
        return sql! { text(sql_text); }.map(Some);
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
        } else {
            i += 1;
        }
    }
    if out.is_empty() || (!any_numbered && out.len() != param_count) {
        return None;
    }
    Some(out)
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

#[expect(
    clippy::result_large_err,
    reason = "preserves effect_sql::SqlError from sql! macro"
)]
fn build_initial_param_statement(
    head: &str,
    param: &OwnedSqlParam,
    tail: &str,
) -> Result<SqlStatement, SqlError> {
    match param {
        OwnedSqlParam::Null => sql! { text(head); param(Option::<i64>::None); text(tail); },
        OwnedSqlParam::Int64(v) => sql! { text(head); param(*v); text(tail); },
        OwnedSqlParam::Float64(v) => sql! { text(head); param(*v); text(tail); },
        OwnedSqlParam::Bool(v) => sql! { text(head); param(*v); text(tail); },
        OwnedSqlParam::Text(s) => sql! { text(head); param(s.clone()); text(tail); },
        OwnedSqlParam::Blob(b) => sql! { text(head); param(b.clone()); text(tail); },
    }
}

#[expect(
    clippy::result_large_err,
    reason = "preserves effect_sql::SqlError from sql! macro"
)]
fn append_param_statement(
    prev: SqlStatement,
    param: &OwnedSqlParam,
    tail: &str,
) -> Result<SqlStatement, SqlError> {
    match param {
        OwnedSqlParam::Null => sql! { fragment(prev); param(Option::<i64>::None); text(tail); },
        OwnedSqlParam::Int64(v) => sql! { fragment(prev); param(*v); text(tail); },
        OwnedSqlParam::Float64(v) => sql! { fragment(prev); param(*v); text(tail); },
        OwnedSqlParam::Bool(v) => sql! { fragment(prev); param(*v); text(tail); },
        OwnedSqlParam::Text(s) => sql! { fragment(prev); param(s.clone()); text(tail); },
        OwnedSqlParam::Blob(b) => sql! { fragment(prev); param(b.clone()); text(tail); },
    }
}

/// Extract a single `TursoRow` into a 1-row `SqlRowset` without buffering any subsequent rows.
#[expect(
    clippy::result_large_err,
    reason = "preserves effect_sql::SqlError across row extraction"
)]
pub fn extract_single_row(row: &TursoRow) -> Result<SqlRowset, SqlError> {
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
#[expect(
    clippy::result_large_err,
    reason = "preserves effect_sql::SqlError across native cell decode"
)]
pub fn extract_cell(row: &TursoRow, idx: usize) -> Result<OwnedSqlCell, SqlError> {
    let raw = row.try_get_raw(idx).map_err(SqlError::Provider)?;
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
    let blob = row.try_get::<Vec<u8>, _>(idx).map_err(SqlError::Provider)?;
    Ok(OwnedSqlCell::Blob(blob.into_boxed_slice()))
}

/// Drain a `NativeCursor` into a `SqlRowset`, enforcing optional `max_rows` (`SqlError::RowLimit`).
#[expect(
    clippy::result_large_err,
    reason = "preserves effect_sql::SqlError including RowLimit"
)]
pub async fn collect_cursor_rowset(
    mut cursor: NativeCursor,
    max_rows: usize,
) -> Result<SqlRowset, SqlError> {
    let mut col_names: Vec<String> = Vec::new();
    let mut rows: Vec<Vec<OwnedSqlCell>> = Vec::new();
    let res = loop {
        match cursor.next_row().await {
            Ok(Some(row)) => {
                if max_rows > 0 && rows.len() >= max_rows {
                    break Err(SqlError::RowLimit { limit: max_rows });
                }
                if col_names.is_empty() {
                    col_names = row.columns().iter().map(|c| c.name().to_owned()).collect();
                }
                let mut cells = Vec::with_capacity(row.len());
                for col_idx in 0..row.len() {
                    cells.push(extract_cell(&row, col_idx)?);
                }
                rows.push(cells);
            }
            Ok(None) => break Ok(SqlRowset { col_names, rows }),
            Err(e) => break Err(e),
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
    cmd_rx: &AsyncQueue<CursorCommand>,
    cancel: &Cancellation,
) -> u64 {
    let mut yielded: u64 = 0;
    let mut close_reply: Option<Deferred<(), MandrillStatus>> = None;
    loop {
        let Ok(step_cancel) = cancel.try_clone() else {
            break;
        };
        let Exit::Success(cmd) = env.take_queue(cmd_rx, step_cancel).await else {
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
            let rowset = extract_single_row(&row).map_err(|e| map_sql_error(&e))?;
            *yielded = yielded.saturating_add(1);
            Ok(Some(rowset))
        }
        Ok(None) => Ok(None),
        Err(e) => Err(map_sql_error(&e)),
    }
}

/// Offer a `CursorCommand` onto a cursor actor's `AsyncQueue`.
pub async fn offer_cursor_command(
    env: &Arc<MandrillRuntimeEnv>,
    queue: &AsyncQueue<CursorCommand>,
    cmd: CursorCommand,
    cancel: Cancellation,
) -> Result<(), MandrillStatus> {
    match env.offer_queue(queue, cmd, cancel).await {
        Exit::Success(()) => Ok(()),
        Exit::Fail(QueueError::Shutdown) => Err(MandrillStatus::Closed),
        Exit::Interrupted => Err(MandrillStatus::Cancelled),
        Exit::Die(_) | Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
    }
}
