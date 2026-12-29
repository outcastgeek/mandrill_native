//! Non-interfering `effect_sql::telemetry::SqlObservation` observer wired over real
//! `effect_sql::observe`, zero-allocation borrowed `OtelBackend` structured logs,
//! single-record `OtelMetricRecorder` Golden Signal metrics, strict SQL literal redaction,
//! slow-query `WARN`, and atomic outcome-counter conservation (ACL2 Domain 20).

use crate::abi::{MandrillSqlObservationSnapshot, MandrillSqlOperationKind, MandrillStatus};
use crate::runtime::MandrillRuntimeEnv;
use effect::memory::MetadataLock;
use effect::{
    Defect, Effect, EffectConstruction, LogLevel, MetricKind, MetricValue, effect_fail,
    effect_recover,
};
use effect_sql::{SqlCompletion, SqlObservation, SqlOperation};
use effect_tracing::SinkFieldValue;
use std::sync::Arc;
use std::sync::atomic::{AtomicI32, Ordering};

/// Slow-query warning threshold in milliseconds (Addendum 15 Section 15.5.8).
pub const SQL_SLOW_QUERY_THRESHOLD_MS: f64 = 100.0;

const REDACTED_SQL_MAX_BYTES: usize = 240;
const REDACTED_SQL_BUF_BYTES: usize = 256;

/// Pure stack-buffered redacted SQL template (ZERO bound parameter values or literal strings).
pub struct RedactedSql {
    buf: [u8; REDACTED_SQL_BUF_BYTES],
    len: usize,
}

impl RedactedSql {
    #[must_use]
    pub fn as_str(&self) -> &str {
        self.buf
            .get(..self.len)
            .and_then(|bytes| core::str::from_utf8(bytes).ok())
            .unwrap_or("")
    }

    fn push_byte(&mut self, b: u8) -> bool {
        if self.len >= REDACTED_SQL_MAX_BYTES {
            return false;
        }
        if let Some(slot) = self.buf.get_mut(self.len) {
            *slot = b;
            self.len += 1;
            true
        } else {
            false
        }
    }

    fn push_space_collapsed(&mut self) -> bool {
        if self.len == 0 || self.buf.get(self.len.saturating_sub(1)) == Some(&b' ') {
            return true;
        }
        self.push_byte(b' ')
    }

    fn finish(&mut self, truncated: bool) {
        while self.len > 0 && self.buf.get(self.len - 1) == Some(&b' ') {
            self.len -= 1;
        }
        while self.len > 0
            && self
                .buf
                .get(..self.len)
                .is_none_or(|s| core::str::from_utf8(s).is_err())
        {
            self.len -= 1;
        }
        if truncated {
            for b in b"..." {
                if let Some(slot) = self.buf.get_mut(self.len) {
                    *slot = *b;
                    self.len += 1;
                }
            }
        }
    }
}

const fn is_ident_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'$' || b == b'?'
}

fn skip_single_quoted(bytes: &[u8], start: usize) -> usize {
    let mut i = start + 1;
    while i < bytes.len() {
        if bytes.get(i) == Some(&b'\'') {
            if bytes.get(i + 1) == Some(&b'\'') {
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

fn skip_numeric_literal(bytes: &[u8], mut i: usize) -> usize {
    if bytes.get(i) == Some(&b'0')
        && bytes
            .get(i + 1)
            .is_some_and(|b| *b == b'x' || *b == b'X')
    {
        i += 2;
        while bytes.get(i).is_some_and(u8::is_ascii_hexdigit) {
            i += 1;
        }
        return i;
    }
    while bytes.get(i).is_some_and(u8::is_ascii_digit) {
        i += 1;
    }
    if bytes.get(i) == Some(&b'.') && bytes.get(i + 1).is_some_and(u8::is_ascii_digit) {
        i += 1;
        while bytes.get(i).is_some_and(u8::is_ascii_digit) {
            i += 1;
        }
    }
    if bytes.get(i).is_some_and(|b| *b == b'e' || *b == b'E') {
        let mut j = i + 1;
        if bytes.get(j).is_some_and(|b| *b == b'+' || *b == b'-') {
            j += 1;
        }
        if bytes.get(j).is_some_and(u8::is_ascii_digit) {
            i = j;
            while bytes.get(i).is_some_and(u8::is_ascii_digit) {
                i += 1;
            }
        }
    }
    i
}

/// Pure zero-heap SQL redactor replacing `'...'`, `X'...'`, and numeric literals with `?`,
/// stripping SQL comments, collapsing whitespace, and truncating cleanly at 240 UTF-8 bytes.
#[must_use]
pub fn redact_sql_template(raw: &str) -> RedactedSql {
    let bytes = raw.as_bytes();
    let mut out = RedactedSql {
        buf: [0_u8; REDACTED_SQL_BUF_BYTES],
        len: 0,
    };
    let mut i = 0_usize;
    let mut truncated = false;
    while i < bytes.len() {
        let Some(&b) = bytes.get(i) else {
            break;
        };
        let prev_ident = i > 0 && bytes.get(i - 1).is_some_and(|p| is_ident_byte(*p));
        if b == b'\'' {
            i = skip_single_quoted(bytes, i);
            if !out.push_byte(b'?') {
                truncated = true;
                break;
            }
        } else if (b == b'x' || b == b'X') && !prev_ident && bytes.get(i + 1) == Some(&b'\'') {
            i = skip_single_quoted(bytes, i + 1);
            if !out.push_byte(b'?') {
                truncated = true;
                break;
            }
        } else if b == b'-' && bytes.get(i + 1) == Some(&b'-') {
            i = skip_line_comment(bytes, i + 2);
            if !out.push_space_collapsed() {
                truncated = true;
                break;
            }
        } else if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
            i = skip_block_comment(bytes, i + 2);
            if !out.push_space_collapsed() {
                truncated = true;
                break;
            }
        } else if b.is_ascii_whitespace() {
            i += 1;
            if !out.push_space_collapsed() {
                truncated = true;
                break;
            }
        } else if b.is_ascii_digit() && !prev_ident {
            i = skip_numeric_literal(bytes, i);
            if !out.push_byte(b'?') {
                truncated = true;
                break;
            }
        } else {
            i += 1;
            if !out.push_byte(b) {
                truncated = true;
                break;
            }
        }
    }
    out.finish(truncated);
    out
}

/// Stable low-cardinality static code string for any [`MandrillStatus`].
#[must_use]
pub const fn mandrill_status_code_str(status: MandrillStatus) -> &'static str {
    match status {
        MandrillStatus::Ok => "ok",
        MandrillStatus::InvalidArg => "invalid_arg",
        MandrillStatus::InvalidConfig => "invalid_config",
        MandrillStatus::MemoryUnderbudget => "memory_underbudget",
        MandrillStatus::NoSlot => "no_slot",
        MandrillStatus::Closed => "closed",
        MandrillStatus::Timeout => "timeout",
        MandrillStatus::Cancelled => "cancelled",
        MandrillStatus::NotFound => "not_found",
        MandrillStatus::Conflict => "conflict",
        MandrillStatus::Unauthorized => "unauthorized",
        MandrillStatus::Forbidden => "forbidden",
        MandrillStatus::CommitOutcomeUnknown => "commit_outcome_unknown",
        MandrillStatus::IoError => "io_error",
        MandrillStatus::ProtocolError => "protocol_error",
        MandrillStatus::InternalDefect => "internal_defect",
        MandrillStatus::AbiMismatch => "abi_mismatch",
        MandrillStatus::SubsystemDisabled => "subsystem_disabled",
        MandrillStatus::RowLimit => "row_limit",
        MandrillStatus::MaintenanceRequired => "maintenance_required",
        MandrillStatus::ReplicaNotAuthoritative => "replica_not_authoritative",
        MandrillStatus::RequiresTwoFactor => "requires_two_factor",
        MandrillStatus::MissingCapability => "missing_capability",
        MandrillStatus::StaleGrant => "stale_grant",
    }
}

/// Decode a stored `MandrillStatus` discriminant from an atomic `i32`.
#[must_use]
pub const fn mandrill_status_from_i32(raw: i32) -> MandrillStatus {
    match raw {
        0 => MandrillStatus::Ok,
        1 => MandrillStatus::InvalidArg,
        2 => MandrillStatus::InvalidConfig,
        3 => MandrillStatus::MemoryUnderbudget,
        4 => MandrillStatus::NoSlot,
        5 => MandrillStatus::Closed,
        6 => MandrillStatus::Timeout,
        7 => MandrillStatus::Cancelled,
        8 => MandrillStatus::NotFound,
        9 => MandrillStatus::Conflict,
        10 => MandrillStatus::Unauthorized,
        11 => MandrillStatus::Forbidden,
        12 => MandrillStatus::CommitOutcomeUnknown,
        13 => MandrillStatus::IoError,
        14 => MandrillStatus::ProtocolError,
        16 => MandrillStatus::AbiMismatch,
        17 => MandrillStatus::SubsystemDisabled,
        18 => MandrillStatus::RowLimit,
        19 => MandrillStatus::MaintenanceRequired,
        20 => MandrillStatus::ReplicaNotAuthoritative,
        21 => MandrillStatus::RequiresTwoFactor,
        22 => MandrillStatus::MissingCapability,
        23 => MandrillStatus::StaleGrant,
        _ => MandrillStatus::InternalDefect,
    }
}

#[derive(Clone, Copy, Default)]
struct ObservationCounters {
    completed: u64,
    succeeded: u64,
    failed: u64,
    defected: u64,
    interrupted: u64,
    cleanup_failed: u64,
    diagnostics_recorded: u64,
    last_duration_ns: u64,
    last_result_count: u64,
    has_last_result_count: u32,
    last_operation: u32,
    op_counts: [u64; 9],
}

/// Non-interfering `SqlObservation` implementation recording redacted counters
/// and driving Effect-native `OtelOpEnv` telemetry via `effect_sql::observe`.
pub struct MandrillSqlObserver {
    env: Arc<MandrillRuntimeEnv>,
    counters: MetadataLock<ObservationCounters>,
}

impl MandrillSqlObserver {
    #[must_use]
    pub const fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            env,
            counters: MetadataLock::new(ObservationCounters {
                completed: 0,
                succeeded: 0,
                failed: 0,
                defected: 0,
                interrupted: 0,
                cleanup_failed: 0,
                diagnostics_recorded: 0,
                last_duration_ns: 0,
                last_result_count: 0,
                has_last_result_count: 0,
                last_operation: 0,
                op_counts: [0; 9],
            }),
        }
    }

    #[must_use]
    pub const fn env(&self) -> &Arc<MandrillRuntimeEnv> {
        &self.env
    }

    /// Capture an atomically consistent snapshot of all SQL observation counters.
    #[must_use]
    pub fn snapshot(&self) -> MandrillSqlObservationSnapshot {
        self.counters.with(|c| MandrillSqlObservationSnapshot {
            completed: c.completed,
            succeeded: c.succeeded,
            failed: c.failed,
            defected: c.defected,
            interrupted: c.interrupted,
            cleanup_failed: c.cleanup_failed,
            diagnostics_recorded: c.diagnostics_recorded,
            last_duration_ns: c.last_duration_ns,
            last_result_count: c.last_result_count,
            has_last_result_count: c.has_last_result_count,
            last_operation: c.last_operation,
            op_counts: c.op_counts,
        })
    }
}

/// Map `effect_sql::SqlOperation` to its canonical 0..=8 index (ACL2 Domain 20).
#[must_use]
pub const fn sql_operation_index(op: SqlOperation) -> usize {
    match op {
        SqlOperation::Execute => MandrillSqlOperationKind::Execute as usize,
        SqlOperation::Query => MandrillSqlOperationKind::Query as usize,
        SqlOperation::First => MandrillSqlOperationKind::First as usize,
        SqlOperation::Scalar => MandrillSqlOperationKind::Scalar as usize,
        SqlOperation::Fold => MandrillSqlOperationKind::Fold as usize,
        SqlOperation::Batch => MandrillSqlOperationKind::Batch as usize,
        SqlOperation::Transaction => MandrillSqlOperationKind::Transaction as usize,
        SqlOperation::Savepoint => MandrillSqlOperationKind::Savepoint as usize,
        SqlOperation::Migration => MandrillSqlOperationKind::Migration as usize,
    }
}

/// Low-cardinality label for `effect_sql::SqlOperation`.
#[must_use]
pub const fn sql_operation_name(op: SqlOperation) -> &'static str {
    match op {
        SqlOperation::Execute => "execute",
        SqlOperation::Query => "query",
        SqlOperation::First => "first",
        SqlOperation::Scalar => "scalar",
        SqlOperation::Fold => "fold",
        SqlOperation::Batch => "batch",
        SqlOperation::Transaction => "transaction",
        SqlOperation::Savepoint => "savepoint",
        SqlOperation::Migration => "migration",
    }
}

impl SqlObservation for MandrillSqlObserver {
    fn completed(&self, completion: SqlCompletion) {
        let op_idx = sql_operation_index(completion.operation);
        let dur_ns = u64::try_from(completion.duration.as_nanos()).unwrap_or(u64::MAX);

        self.counters.with(|c| {
            c.completed = c.completed.saturating_add(1);
            if completion.business.succeeded {
                c.succeeded = c.succeeded.saturating_add(1);
            } else if completion.business.defected {
                c.defected = c.defected.saturating_add(1);
            } else if completion.business.interrupted {
                c.interrupted = c.interrupted.saturating_add(1);
            } else {
                c.failed = c.failed.saturating_add(1);
            }
            if completion.cleanup_failed {
                c.cleanup_failed = c.cleanup_failed.saturating_add(1);
            }
            if let Some(bucket) = c.op_counts.get_mut(op_idx) {
                *bucket = bucket.saturating_add(1);
            }
            c.last_duration_ns = dur_ns;
            c.last_operation = u32::try_from(op_idx).unwrap_or(0);
            if let Some(cnt) = completion.result_count {
                c.has_last_result_count = 1;
                c.last_result_count = cnt;
            } else {
                c.has_last_result_count = 0;
                c.last_result_count = 0;
            }
        });
    }

    fn diagnostic(&self, _defect: Defect) {
        self.counters.with(|c| {
            c.diagnostics_recorded = c.diagnostics_recorded.saturating_add(1);
        });
    }
}

/// Per-operation structured metadata attached to `wrap_observed` (`effect_sql::observe`).
pub struct SqlOpTelemetryMeta {
    pub pool_id: u64,
    pub tx_id: u64,
    pub name: &'static str,
    pub stmt_sql: Option<String>,
    pub param_count: usize,
    pub suppress_failure_log: bool,
}

impl SqlOpTelemetryMeta {
    #[must_use]
    pub const fn minimal(pool_id: u64, tx_id: u64, name: &'static str) -> Self {
        Self {
            pool_id,
            tx_id,
            name,
            stmt_sql: None,
            param_count: 0,
            suppress_failure_log: false,
        }
    }
}

struct SqlOpObserver {
    shared: Arc<MandrillSqlObserver>,
    meta: SqlOpTelemetryMeta,
    last_error: Arc<AtomicI32>,
}

impl SqlOpObserver {
    fn redacted_stmt(&self) -> RedactedSql {
        self.meta
            .stmt_sql
            .as_deref()
            .map_or_else(|| redact_sql_template(""), redact_sql_template)
    }

    fn record_metrics(&self, completion: &SqlCompletion, dur_ms: f64, err_status: MandrillStatus) {
        let env = self.shared.env();
        let op_label = sql_operation_name(completion.operation);
        let outcome = if completion.business.succeeded {
            "ok"
        } else if completion.business.interrupted {
            "interrupted"
        } else if completion.business.defected {
            "defect"
        } else {
            "error"
        };
        let labels = [("op", op_label), ("outcome", outcome)];
        env.otel_record_metric_once(
            "sql_ops_total",
            MetricKind::Counter,
            &labels,
            MetricValue::Counter(1),
        );
        env.otel_record_metric_once(
            "sql_op_duration_ms",
            MetricKind::Latency,
            &labels,
            MetricValue::Latency(completion.duration),
        );
        if dur_ms > SQL_SLOW_QUERY_THRESHOLD_MS {
            env.otel_record_metric_once(
                "sql_slow_queries_total",
                MetricKind::Counter,
                &[("op", op_label)],
                MetricValue::Counter(1),
            );
        }
        if !completion.business.succeeded && err_status == MandrillStatus::Conflict {
            env.otel_record_metric_once(
                "sql_tx_conflicts_total",
                MetricKind::Counter,
                &[("op", op_label)],
                MetricValue::Counter(1),
            );
        }
    }

    fn emit_completion_log(
        &self,
        completion: &SqlCompletion,
        dur_ms: f64,
        err_status: MandrillStatus,
    ) {
        if completion.business.succeeded {
            self.emit_success_log(completion, dur_ms);
        } else {
            self.emit_failure_log(completion, dur_ms, err_status);
        }
    }

    fn emit_kernel_failure_log(
        &self,
        pool_i64: i64,
        tx_i64: i64,
        code: &'static str,
        dur_ms: f64,
        err_status: MandrillStatus,
    ) -> bool {
        let env = self.shared.env();
        if err_status == MandrillStatus::CommitOutcomeUnknown {
            env.otel_emit_borrowed(
                LogLevel::Error,
                "effect_sql::kernel",
                "sql.tx.commit_outcome_unknown",
                &[
                    ("pool", SinkFieldValue::I64(pool_i64)),
                    ("tx", SinkFieldValue::I64(tx_i64)),
                    ("code", SinkFieldValue::Str(code)),
                    ("retryable", SinkFieldValue::Bool(false)),
                    ("action", SinkFieldValue::Str("reconcile_by_idempotency_key")),
                    ("dur_ms", SinkFieldValue::F64(dur_ms)),
                ],
            );
            return true;
        }
        if err_status == MandrillStatus::Conflict {
            let stmt = self.redacted_stmt();
            env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_sql::kernel",
                "sql.tx.conflict",
                &[
                    ("pool", SinkFieldValue::I64(pool_i64)),
                    ("tx", SinkFieldValue::I64(tx_i64)),
                    ("name", SinkFieldValue::Str(self.meta.name)),
                    ("code", SinkFieldValue::Str(code)),
                    ("retry", SinkFieldValue::Bool(false)),
                    ("dur_ms", SinkFieldValue::F64(dur_ms)),
                    ("stmt", SinkFieldValue::Str(stmt.as_str())),
                ],
            );
            return true;
        }
        false
    }

    fn emit_failure_log(
        &self,
        completion: &SqlCompletion,
        dur_ms: f64,
        err_status: MandrillStatus,
    ) {
        if self.meta.suppress_failure_log
            && err_status != MandrillStatus::CommitOutcomeUnknown
            && err_status != MandrillStatus::Conflict
        {
            return;
        }
        let pool_i64 = i64::try_from(self.meta.pool_id).unwrap_or(i64::MAX);
        let tx_i64 = i64::try_from(self.meta.tx_id).unwrap_or(i64::MAX);
        let params_i64 = i64::try_from(self.meta.param_count).unwrap_or(i64::MAX);
        let code = if completion.business.interrupted {
            "cancelled"
        } else if completion.business.defected {
            "internal_defect"
        } else {
            mandrill_status_code_str(err_status)
        };
        if self.emit_kernel_failure_log(pool_i64, tx_i64, code, dur_ms, err_status) {
            return;
        }
        let level = if completion.business.interrupted
            || err_status == MandrillStatus::Timeout
            || err_status == MandrillStatus::Cancelled
        {
            LogLevel::Warn
        } else {
            LogLevel::Error
        };
        let (target, event) = match completion.operation {
            SqlOperation::Migration => ("effect_sql::migration", "sql.migrate.failed"),
            SqlOperation::Batch => ("effect_sql::prepared_batch", "sql.batch.failed"),
            SqlOperation::Transaction | SqlOperation::Savepoint => {
                ("effect_sql::kernel", "sql.query.failed")
            }
            SqlOperation::Execute
            | SqlOperation::Query
            | SqlOperation::First
            | SqlOperation::Scalar
            | SqlOperation::Fold => ("effect_sql::query", "sql.query.failed"),
        };
        let stmt = self.redacted_stmt();
        self.shared.env().otel_emit_borrowed(
            level,
            target,
            event,
            &[
                ("pool", SinkFieldValue::I64(pool_i64)),
                ("tx", SinkFieldValue::I64(tx_i64)),
                ("name", SinkFieldValue::Str(self.meta.name)),
                ("params", SinkFieldValue::I64(params_i64)),
                ("code", SinkFieldValue::Str(code)),
                ("err", SinkFieldValue::Str(code)),
                ("dur_ms", SinkFieldValue::F64(dur_ms)),
                ("stmt", SinkFieldValue::Str(stmt.as_str())),
            ],
        );
    }

    fn emit_success_log(&self, completion: &SqlCompletion, dur_ms: f64) {
        let env = self.shared.env();
        let pool_i64 = i64::try_from(self.meta.pool_id).unwrap_or(i64::MAX);
        let tx_i64 = i64::try_from(self.meta.tx_id).unwrap_or(i64::MAX);
        let params_i64 = i64::try_from(self.meta.param_count).unwrap_or(i64::MAX);
        let rows_i64 = completion
            .result_count
            .map_or(0_i64, |n| i64::try_from(n).unwrap_or(i64::MAX));
        if dur_ms > SQL_SLOW_QUERY_THRESHOLD_MS {
            let stmt = self.redacted_stmt();
            env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_sql::query",
                "sql.query.slow",
                &[
                    ("pool", SinkFieldValue::I64(pool_i64)),
                    ("tx", SinkFieldValue::I64(tx_i64)),
                    ("name", SinkFieldValue::Str(self.meta.name)),
                    ("rows", SinkFieldValue::I64(rows_i64)),
                    ("params", SinkFieldValue::I64(params_i64)),
                    ("dur_ms", SinkFieldValue::F64(dur_ms)),
                    ("threshold_ms", SinkFieldValue::F64(SQL_SLOW_QUERY_THRESHOLD_MS)),
                    ("stmt", SinkFieldValue::Str(stmt.as_str())),
                ],
            );
            return;
        }
        if matches!(
            completion.operation,
            SqlOperation::Execute
                | SqlOperation::Query
                | SqlOperation::First
                | SqlOperation::Scalar
                | SqlOperation::Fold
                | SqlOperation::Batch
        ) {
            if !env.otel_allows("effect_sql::query", LogLevel::Debug) {
                return;
            }
            let stmt = self.redacted_stmt();
            env.otel_emit_borrowed(
                LogLevel::Debug,
                "effect_sql::query",
                "sql.query.ok",
                &[
                    ("pool", SinkFieldValue::I64(pool_i64)),
                    ("tx", SinkFieldValue::I64(tx_i64)),
                    ("name", SinkFieldValue::Str(self.meta.name)),
                    ("rows", SinkFieldValue::I64(rows_i64)),
                    ("params", SinkFieldValue::I64(params_i64)),
                    ("dur_ms", SinkFieldValue::F64(dur_ms)),
                    ("stmt", SinkFieldValue::Str(stmt.as_str())),
                ],
            );
        }
    }
}

impl SqlObservation for SqlOpObserver {
    fn completed(&self, completion: SqlCompletion) {
        let dur_ms = completion.duration.as_secs_f64() * 1_000.0;
        let err_status = mandrill_status_from_i32(self.last_error.load(Ordering::Acquire));
        self.record_metrics(&completion, dur_ms, err_status);
        self.emit_completion_log(&completion, dur_ms, err_status);
        self.shared.completed(completion);
    }

    fn diagnostic(&self, defect: Defect) {
        self.shared.env().otel_emit_borrowed(
            LogLevel::Warn,
            "effect_sql::observe",
            "sql.observe.diagnostic",
            &[
                (
                    "pool",
                    SinkFieldValue::I64(i64::try_from(self.meta.pool_id).unwrap_or(i64::MAX)),
                ),
                ("name", SinkFieldValue::Str(self.meta.name)),
                ("err", SinkFieldValue::Str("observer_defect")),
            ],
        );
        self.shared.diagnostic(defect);
    }
}

/// Wrap any SQL `Effect` with real `effect_sql::observe`, Golden Signal metrics,
/// slow-query warnings, failure logging, and redacted counter conservation.
pub fn wrap_observed<A>(
    storage: Option<&EffectConstruction<MandrillRuntimeEnv, MandrillStatus>>,
    observer: &Arc<MandrillSqlObserver>,
    operation: SqlOperation,
    meta: SqlOpTelemetryMeta,
    program: Effect<A, MandrillStatus, MandrillRuntimeEnv>,
    count: impl Fn(&A) -> Option<u64> + Send + Sync + 'static,
) -> Effect<A, MandrillStatus, MandrillRuntimeEnv>
where
    A: Send + 'static,
{
    let Some(storage) = storage else {
        return program;
    };
    let last_error = Arc::new(AtomicI32::new(MandrillStatus::Ok.as_i32()));
    let err_capture = Arc::clone(&last_error);
    let fail_storage = match storage.try_clone() {
        Ok(cloned) => cloned,
        Err(err) => return Effect::construction_refused(storage, err),
    };
    let tracked = effect_recover! {
        storage: storage,
        program: program,
        recover: move |st: MandrillStatus| {
            err_capture.store(st.as_i32(), Ordering::Release);
            effect_fail! {
                storage: &fail_storage,
                error: st,
            }
        },
    };
    let op_obs: Arc<dyn SqlObservation> = Arc::new(SqlOpObserver {
        shared: Arc::clone(observer),
        meta,
        last_error,
    });
    effect_sql::observe(
        storage,
        tracked,
        operation,
        move |_env: &MandrillRuntimeEnv| Arc::clone(&op_obs),
        count,
    )
}
