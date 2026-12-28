//! Non-interfering `effect_sql::telemetry::SqlObservation` observer with strict
//! redaction (ZERO SQL text, parameters, or connection strings) and atomic
//! outcome-counter conservation (ACL2 Domain 20).

use crate::abi::{MandrillSqlObservationSnapshot, MandrillSqlOperationKind, MandrillStatus};
use crate::event_ring::StackFmt;
use crate::runtime::MandrillRuntimeEnv;
use effect::memory::MetadataLock;
use effect::{Defect, Effect, EffectConstruction, memory_write};
use effect_sql::{SqlCompletion, SqlObservation, SqlOperation};
use std::sync::Arc;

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
/// and emitting redacted `effect_tracing` debug summaries.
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

const fn sql_operation_label(op: SqlOperation) -> &'static str {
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
        let outcome_label = if completion.business.succeeded {
            "succeeded"
        } else if completion.business.defected {
            "defected"
        } else if completion.business.interrupted {
            "interrupted"
        } else {
            "failed"
        };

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

        // Strictly redacted zero-heap telemetry emitted via composed OTel/tracing and opt-in EventRing.
        let op_name = sql_operation_label(completion.operation);
        let count_val = completion.result_count.unwrap_or(0);
        let mut buf = StackFmt::<160>::new();
        let _ = memory_write! {
            into: buf,
            format: format_args!(
                "sql op={op_name} outcome={outcome_label} duration_ns={dur_ns} count={count_val}"
            ),
        };
        self.env.emit_subsystem_log(
            effect_otel::Level::DEBUG,
            "effect_sql::observe",
            buf.as_str(),
        );
        if self.env.event_ring.is_trace_enabled() {
            self.env.event_ring.emit_ring_trace_str(0, 0, 0, buf.as_str());
        }
    }

    fn diagnostic(&self, _defect: Defect) {
        self.counters.with(|c| {
            c.diagnostics_recorded = c.diagnostics_recorded.saturating_add(1);
        });
        self.env.emit_subsystem_log(
            effect_otel::Level::WARN,
            "effect_sql::observe",
            "sql observer diagnostic recorded",
        );
        self.env
            .event_ring
            .emit_ring_debug("sql observer diagnostic recorded");
    }
}

/// Wrap any SQL `Effect` with real `effect_sql::observe` when regional storage is available.
pub fn wrap_observed<A>(
    storage: Option<&EffectConstruction<MandrillRuntimeEnv, MandrillStatus>>,
    observer: &Arc<MandrillSqlObserver>,
    operation: SqlOperation,
    program: Effect<A, MandrillStatus, MandrillRuntimeEnv>,
    count: impl Fn(&A) -> Option<u64> + Send + Sync + 'static,
) -> Effect<A, MandrillStatus, MandrillRuntimeEnv>
where
    A: Send + 'static,
{
    let Some(storage) = storage else {
        return program;
    };
    let obs_inner = Arc::clone(observer);
    let obs: Arc<dyn SqlObservation> = obs_inner;
    effect_sql::observe(
        storage,
        program,
        operation,
        move |_env: &MandrillRuntimeEnv| Arc::clone(&obs),
        count,
    )
}
