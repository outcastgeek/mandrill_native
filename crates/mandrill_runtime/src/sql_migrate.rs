//! Full `effect_sql::SqlMigrator` v2 (`no_tx`, custom journals, `MaintenanceProvider`
//! with `effect_drop_guard!`, `DirtyMigration` detail, `DownPlan::versions()`)
//! and `effect_sql::verifier::SqlVerifier` catalog verification.

use crate::abi::{
    MandrillSqlDirtyMigrationInfo, MandrillSqlMigrationDirection, MandrillSqlMigrationSpec,
    MandrillSqlMigrationSpecV2, MandrillSqlVerificationQuerySpec, MandrillSqlVerificationReport,
    MandrillStatus,
};
use crate::ffi::{BridgeResult, read_slice_utf8};
use crate::runtime::MandrillRuntimeEnv;
use crate::sql_telemetry::mandrill_status_code_str;
use effect::{Effect, LogLevel, effect_try_future};
use effect_sql::sqlx::migrate::{Migration, MigrationType};
use effect_sql::sqlx::{AssertSqlSafe, SqlSafeStr};
use effect_sql::{
    DirtyMigration, MaintenanceGuard, MaintenanceProvider, MigrationCatalog, MigrationDirection,
    MigrationStep, NativeFuture, Rollback, SQLX_JOURNAL, SqlError, SqlKernel,
    SqlVerificationQuery, SqlVerifier,
};
use effect_tracing::SinkFieldValue;
use std::borrow::Cow;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

/// Metadata for structured `effect_sql::migration` events.
pub struct MigrationLogEntry {
    pub version: i64,
    pub name: String,
    pub no_tx: bool,
}

/// Emit `sql.migrate.applied` (`INFO`) on target `effect_sql::migration` (zero-alloc borrowed).
pub fn log_migration_applied(
    env: &MandrillRuntimeEnv,
    dir: &'static str,
    entry: &MigrationLogEntry,
    dur_ms: f64,
) {
    env.otel_emit_borrowed(
        LogLevel::Info,
        "effect_sql::migration",
        "sql.migrate.applied",
        &[
            ("dir", SinkFieldValue::Str(dir)),
            ("version", SinkFieldValue::I64(entry.version)),
            ("name", SinkFieldValue::Str(&entry.name)),
            ("no_tx", SinkFieldValue::Bool(entry.no_tx)),
            ("dur_ms", SinkFieldValue::F64(dur_ms)),
        ],
    );
}

/// Emit `sql.migrate.failed` (`ERROR`) on target `effect_sql::migration` (zero-alloc borrowed).
pub fn log_migration_failed(
    env: &MandrillRuntimeEnv,
    dir: &'static str,
    entry: Option<&MigrationLogEntry>,
    status: MandrillStatus,
    dur_ms: f64,
) {
    let code = mandrill_status_code_str(status);
    let (version, name, no_tx) = entry.map_or((0_i64, "", false), |e| {
        (e.version, e.name.as_str(), e.no_tx)
    });
    env.otel_emit_borrowed(
        LogLevel::Error,
        "effect_sql::migration",
        "sql.migrate.failed",
        &[
            ("dir", SinkFieldValue::Str(dir)),
            ("version", SinkFieldValue::I64(version)),
            ("name", SinkFieldValue::Str(name)),
            ("no_tx", SinkFieldValue::Bool(no_tx)),
            ("code", SinkFieldValue::Str(code)),
            ("err", SinkFieldValue::Str(code)),
            ("dur_ms", SinkFieldValue::F64(dur_ms)),
        ],
    );
}

const MAX_JOURNAL_NAME_BYTES: usize = 128;

/// Owned migration declaration decoded from `MandrillSqlMigrationSpec` or `MandrillSqlMigrationSpecV2`.
#[derive(Clone)]
pub struct OwnedMigrationSpec {
    pub version: i64,
    pub reversible: bool,
    pub no_tx: bool,
    pub description: String,
    pub up_sql: String,
    pub down_sql: String,
}

/// Full retained migration plan snapshot supporting both v1 and v2 detail reads.
#[derive(Clone)]
pub struct SqlMigrationPlanSnapshot {
    pub pending_count: usize,
    pub dirty: MandrillSqlDirtyMigrationInfo,
    pub down_versions: Vec<i64>,
}

/// Validate an optional custom migration journal table name (ACL2 Domain 20).
/// Empty input defaults to `effect_sql::SQLX_JOURNAL` (`"_sqlx_migrations"`).
pub fn resolve_journal_name(raw: &str) -> BridgeResult<String> {
    if raw.is_empty() {
        return Ok(String::from(SQLX_JOURNAL));
    }
    if raw.len() > MAX_JOURNAL_NAME_BYTES {
        return Err((
            MandrillStatus::InvalidArg,
            "SQL migration journal name exceeds 128 bytes",
        ));
    }
    let Some(first) = raw.bytes().next() else {
        return Err((MandrillStatus::InvalidArg, "empty SQL migration journal name"));
    };
    let valid_first = first.is_ascii_alphabetic() || first == b'_';
    let valid_all = raw
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'_');
    if !valid_first || !valid_all {
        return Err((
            MandrillStatus::InvalidArg,
            "SQL migration journal name must be a valid ASCII identifier",
        ));
    }
    Ok(raw.to_owned())
}

/// Build an `effect_sql::MigrationCatalog` honoring `no_tx` and custom `journal` names.
pub fn build_migration_catalog(
    journal: &str,
    specs: &[OwnedMigrationSpec],
    map_err: fn(&SqlError) -> MandrillStatus,
) -> BridgeResult<MigrationCatalog> {
    let journal_name = resolve_journal_name(journal)?;
    let mut steps = Vec::with_capacity(specs.len());
    for s in specs {
        let up_type = if s.reversible {
            MigrationType::ReversibleUp
        } else {
            MigrationType::Simple
        };
        let up = Migration::new(
            s.version,
            Cow::Owned(s.description.clone()),
            up_type,
            AssertSqlSafe(s.up_sql.clone()).into_sql_str(),
            s.no_tx,
        );
        let rollback = if s.reversible && !s.down_sql.trim().is_empty() {
            Rollback::Reversible(Migration::new(
                s.version,
                Cow::Owned(s.description.clone()),
                MigrationType::ReversibleDown,
                AssertSqlSafe(s.down_sql.clone()).into_sql_str(),
                s.no_tx,
            ))
        } else {
            Rollback::Irreversible
        };
        steps.push(MigrationStep::new(up, rollback));
    }
    MigrationCatalog::new(journal_name, steps)
        .map_err(|e| (map_err(&e), "invalid SQL migration catalog"))
}

/// Convert an `effect_sql::DirtyMigration` into a self-contained C-ABI `MandrillSqlDirtyMigrationInfo`.
#[must_use]
pub fn dirty_migration_to_abi(dirty: &DirtyMigration) -> MandrillSqlDirtyMigrationInfo {
    let mut info = MandrillSqlDirtyMigrationInfo::empty();
    info.has_dirty = 1;
    info.direction = match dirty.direction() {
        MigrationDirection::Up => MandrillSqlMigrationDirection::Up as u32,
        MigrationDirection::Down => MandrillSqlMigrationDirection::Down as u32,
    };
    info.version = dirty.version();

    let name_bytes = copy_utf8_prefix(dirty.name(), info.name.len());
    if let Some(dst) = info.name.get_mut(..name_bytes.len()) {
        dst.copy_from_slice(name_bytes);
        info.name_len = u32::try_from(name_bytes.len()).unwrap_or(0);
    }

    let csum = dirty.checksum();
    let csum_len = csum.len().min(info.checksum.len());
    if let (Some(src), Some(dst)) = (csum.get(..csum_len), info.checksum.get_mut(..csum_len)) {
        dst.copy_from_slice(src);
        info.checksum_len = u32::try_from(csum_len).unwrap_or(0);
    }
    info
}

fn copy_utf8_prefix(text: &str, max_bytes: usize) -> &[u8] {
    if text.len() <= max_bytes {
        return text.as_bytes();
    }
    let mut end = max_bytes;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    text.as_bytes().get(..end).unwrap_or(&[])
}

type MaintenanceDropGuard = core::mem::DropGuard<Arc<AtomicBool>, fn(Arc<AtomicBool>)>;

fn clear_maintenance_flag(flag: Arc<AtomicBool>) {
    flag.store(false, Ordering::Release);
    drop(flag);
}

/// Exclusive maintenance guard backed by `effect::effect_drop_guard!` so the lock
/// is ALWAYS released across all 5 `Exit` channels (Succeed, Fail, Die, Interrupt,
/// `FinalizationFailed`) with ZERO manual `impl Drop`.
struct RuntimeMaintenanceGuard {
    guard: Option<MaintenanceDropGuard>,
}

impl MaintenanceGuard for RuntimeMaintenanceGuard {
    fn release(mut self: Box<Self>) -> NativeFuture<'static, ()> {
        Box::pin(async move {
            if let Some(g) = self.guard.take() {
                drop(g);
            }
            Ok(())
        })
    }
}

/// Per-pool exclusive maintenance authority for `no_tx` migrations.
pub struct RuntimeMaintenanceProvider {
    in_maintenance: Arc<AtomicBool>,
}

impl RuntimeMaintenanceProvider {
    #[must_use]
    pub const fn new(in_maintenance: Arc<AtomicBool>) -> Self {
        Self { in_maintenance }
    }
}

impl MaintenanceProvider for RuntimeMaintenanceProvider {
    fn acquire(&self, kernel: SqlKernel) -> NativeFuture<'static, Box<dyn MaintenanceGuard>> {
        let flag = Arc::clone(&self.in_maintenance);
        Box::pin(async move {
            kernel.require_authoritative()?;
            if flag
                .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
                .is_err()
            {
                return Err(SqlError::MaintenanceRequired);
            }
            let cleanup: fn(Arc<AtomicBool>) = clear_maintenance_flag;
            let guard = effect::effect_drop_guard! {
                value: flag,
                cleanup: cleanup,
            };
            let boxed: Box<dyn MaintenanceGuard> = Box::new(RuntimeMaintenanceGuard {
                guard: Some(guard),
            });
            Ok(boxed)
        })
    }
}

/// Build a lazy `Effect` running `effect_sql::verifier::SqlVerifier` on a migration catalog
/// and query list.
pub fn verify_catalog_effect(
    catalog: MigrationCatalog,
    queries: Vec<SqlVerificationQuery>,
    verify_reversibility: bool,
    env: Arc<MandrillRuntimeEnv>,
) -> Effect<MandrillSqlVerificationReport, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let started = Instant::now();
            let report = match SqlVerifier::verify_catalog_and_queries(
                catalog,
                &queries,
                verify_reversibility,
            )
            .await
            {
                Ok(report) => report,
                Err(e) => {
                    let st = crate::sql::map_sql_error(&e);
                    let dur_ms = started.elapsed().as_secs_f64() * 1_000.0;
                    log_migration_failed(&env, "verify", None, st, dur_ms);
                    return Err(st);
                }
            };
            Ok(MandrillSqlVerificationReport {
                migrations_applied: u64::try_from(report.migrations_applied).unwrap_or(u64::MAX),
                queries_verified: u64::try_from(report.queries_verified).unwrap_or(u64::MAX),
                reversibility_verified: u32::from(report.reversibility_verified),
                pad: 0,
            })
        },
        on_error: core::convert::identity,
    }
}

/// Decode legacy C-ABI `MandrillSqlMigrationSpec` array into owned specs (`no_tx = false`).
///
/// # Safety
/// `ptr..count` and all referenced byte slices must be readable for the call.
pub unsafe fn read_migration_specs_v1(
    ptr: *const MandrillSqlMigrationSpec,
    count: usize,
) -> Result<Vec<OwnedMigrationSpec>, MandrillStatus> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `ptr..count` is readable.
    let raw = unsafe { core::slice::from_raw_parts(ptr, count) };
    let mut out = Vec::with_capacity(count);
    for &m in raw {
        // SAFETY: caller guarantees slices valid.
        let description = unsafe { read_slice_utf8(m.description)? }.to_owned();
        // SAFETY: caller guarantees slices valid.
        let up_sql = unsafe { read_slice_utf8(m.up_sql)? }.to_owned();
        // SAFETY: caller guarantees slices valid.
        let down_sql = unsafe { read_slice_utf8(m.down_sql)? }.to_owned();
        out.push(OwnedMigrationSpec {
            version: m.version,
            reversible: m.reversible != 0,
            no_tx: false,
            description,
            up_sql,
            down_sql,
        });
    }
    Ok(out)
}

/// Decode R13 C-ABI `MandrillSqlMigrationSpecV2` array into owned specs (preserving `no_tx`).
///
/// # Safety
/// `ptr..count` and all referenced byte slices must be readable for the call.
pub unsafe fn read_migration_specs_v2(
    ptr: *const MandrillSqlMigrationSpecV2,
    count: usize,
) -> Result<Vec<OwnedMigrationSpec>, MandrillStatus> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `ptr..count` is readable.
    let raw = unsafe { core::slice::from_raw_parts(ptr, count) };
    let mut out = Vec::with_capacity(count);
    for &m in raw {
        if m.reversible > 1 || m.no_tx > 1 {
            return Err(MandrillStatus::InvalidArg);
        }
        // SAFETY: caller guarantees slices valid.
        let description = unsafe { read_slice_utf8(m.description)? }.to_owned();
        // SAFETY: caller guarantees slices valid.
        let up_sql = unsafe { read_slice_utf8(m.up_sql)? }.to_owned();
        // SAFETY: caller guarantees slices valid.
        let down_sql = unsafe { read_slice_utf8(m.down_sql)? }.to_owned();
        out.push(OwnedMigrationSpec {
            version: m.version,
            reversible: m.reversible == 1,
            no_tx: m.no_tx == 1,
            description,
            up_sql,
            down_sql,
        });
    }
    Ok(out)
}

/// Decode C-ABI `MandrillSqlVerificationQuerySpec` array into `Vec<SqlVerificationQuery>`.
///
/// # Safety
/// `ptr..count` and all referenced byte slices must be readable for the call.
pub unsafe fn read_verification_queries(
    ptr: *const MandrillSqlVerificationQuerySpec,
    count: usize,
) -> Result<Vec<SqlVerificationQuery>, MandrillStatus> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `ptr..count` is readable.
    let raw = unsafe { core::slice::from_raw_parts(ptr, count) };
    let mut out = Vec::with_capacity(count);
    for &q in raw {
        if q.check_expected_params > 1 {
            return Err(MandrillStatus::InvalidArg);
        }
        // SAFETY: caller guarantees slices valid.
        let name = unsafe { read_slice_utf8(q.name)? }.to_owned();
        // SAFETY: caller guarantees slices valid.
        let sql_text = unsafe { read_slice_utf8(q.sql)? }.to_owned();
        let expected = if q.check_expected_params == 1 {
            Some(usize::try_from(q.expected_params).map_err(|_| MandrillStatus::InvalidArg)?)
        } else {
            None
        };
        out.push(SqlVerificationQuery::owned(name, sql_text, expected));
    }
    Ok(out)
}
