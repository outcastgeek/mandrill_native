//! Monomorphic C-ABI types, status codes, and compile-time layout locks for `mpkgs/effect_sql`.
//!
//! Paired 1-for-1 with `mpkgs/effect_sql/include/effect_sql_bridge.h` and
//! `mpkgs/effect_sql/effect_sql/ffi.mojo`.

use core::ffi::c_void;
use core::mem::{align_of, offset_of, size_of};
use effect::memory::MemoryError;
use effect_sql::sqlx::error::ErrorKind as SqlxErrorKind;
use effect_sql::{MigrationPhase, PreparedSqlStatementError, RowError, SqlError, SqlStartupError};
use mojo_effect_bridge::abi::{MojoRegionUsage, MojoSlice, MojoWakeFn};

/// Parameter kind discriminants for `SqlParam.kind`.
pub const SQL_PARAM_NULL: u8 = 0;
pub const SQL_PARAM_INT64: u8 = 1;
pub const SQL_PARAM_FLOAT64: u8 = 2;
pub const SQL_PARAM_TEXT: u8 = 3;
pub const SQL_PARAM_BLOB: u8 = 4;

/// Migration direction discriminants for `SqlDirtyMigrationInfo.direction`.
pub const SQL_MIGRATION_DIR_NONE: u8 = 0;
pub const SQL_MIGRATION_DIR_UP: u8 = 1;
pub const SQL_MIGRATION_DIR_DOWN: u8 = 2;

/// Recovery decision discriminants for `effect_sql_migrator_recover_*`.
pub const SQL_RECOVERY_STEP_APPLIED: u8 = 1;
pub const SQL_RECOVERY_STEP_NOT_APPLIED: u8 = 2;

/// Migration phase discriminants matching `effect_sql::MigrationPhase`.
pub const SQL_PHASE_NONE: u8 = 0;
pub const SQL_PHASE_VALIDATE: u8 = 1;
pub const SQL_PHASE_LOCK: u8 = 2;
pub const SQL_PHASE_HISTORY: u8 = 3;
pub const SQL_PHASE_RECOVERY: u8 = 4;
pub const SQL_PHASE_APPLY: u8 = 5;
pub const SQL_PHASE_JOURNAL: u8 = 6;
pub const SQL_PHASE_COMMIT: u8 = 7;
pub const SQL_PHASE_CLEANUP: u8 = 8;

/// Outer Mojo Effect driver callback types (matching `mojo_effect_bridge` / `asgi`).
pub type SqlDriverPollFn = unsafe extern "C" fn(*mut c_void) -> i32;
pub type SqlDriverCancelFn = unsafe extern "C" fn(*mut c_void);
pub type SqlDriverDestroyFn = unsafe extern "C" fn(*mut c_void);
pub type SqlDriverInstallWakerFn = unsafe extern "C" fn(*mut c_void, *mut c_void, MojoWakeFn);

/// Typed SQL bridge status codes preserving every distinct `effect_sql::SqlError` contract.
#[repr(i32)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum SqlStatus {
    Ok = 0,
    Pending = 1,
    Invalid = 2,
    MemoryNoSlot = 3,
    MemoryTooLarge = 4,
    MemoryBudget = 5,
    MemoryClosed = 6,
    MemoryBusy = 7,
    RowAbsent = 8,
    Constraint = 9,
    Provider = 10,
    Decode = 11,
    CommitOutcomeUnknown = 12,
    ReplicaNotAuthoritative = 13,
    MaintenanceRequired = 14,
    InactiveSession = 15,
    Consumed = 16,
    RowLimit = 17,
    Migration = 18,
    Cleanup = 19,
    Identifier = 20,
    Binding = 21,
    Config = 22,
    NativeMemoryUnacknowledged = 23,
    PreparedRowNoSlot = 24,
    PreparedRowCapacity = 25,
    UnsupportedFeature = 26,
    Cancelled = 27,
    Defect = 28,
}

impl SqlStatus {
    /// Convert this status variant into its stable C-ABI `i32` discriminant.
    #[must_use]
    pub const fn as_i32(self) -> i32 {
        self as i32
    }

    /// Decode a C-ABI `i32` status discriminant, mapping unknown codes to `SqlStatus::Defect`.
    #[must_use]
    pub const fn from_code(code: i32) -> Self {
        match code {
            0 => Self::Ok,
            1 => Self::Pending,
            2 => Self::Invalid,
            3 => Self::MemoryNoSlot,
            4 => Self::MemoryTooLarge,
            5 => Self::MemoryBudget,
            6 => Self::MemoryClosed,
            7 => Self::MemoryBusy,
            8 => Self::RowAbsent,
            9 => Self::Constraint,
            10 => Self::Provider,
            11 => Self::Decode,
            12 => Self::CommitOutcomeUnknown,
            13 => Self::ReplicaNotAuthoritative,
            14 => Self::MaintenanceRequired,
            15 => Self::InactiveSession,
            16 => Self::Consumed,
            17 => Self::RowLimit,
            18 => Self::Migration,
            19 => Self::Cleanup,
            20 => Self::Identifier,
            21 => Self::Binding,
            22 => Self::Config,
            23 => Self::NativeMemoryUnacknowledged,
            24 => Self::PreparedRowNoSlot,
            25 => Self::PreparedRowCapacity,
            26 => Self::UnsupportedFeature,
            27 => Self::Cancelled,
            _ => Self::Defect,
        }
    }

    /// Classify a regional `effect::memory::MemoryError` into its paired C-ABI `SqlStatus`.
    #[must_use]
    pub const fn from_memory(error: MemoryError) -> Self {
        match error {
            MemoryError::NoSlot | MemoryError::CapacityExceeded { .. } => Self::MemoryNoSlot,
            MemoryError::ValueTooLarge { .. } | MemoryError::ArithmeticOverflow => {
                Self::MemoryTooLarge
            }
            MemoryError::BudgetExceeded { .. }
            | MemoryError::BackingAllocationFailed
            | MemoryError::BackingExceedsBudget { .. }
            | MemoryError::CollectionReservationFailed
            | MemoryError::Exhausted { .. } => Self::MemoryBudget,
            MemoryError::Closed
            | MemoryError::PreparedOnly
            | MemoryError::Sealed
            | MemoryError::NotSealed
            | MemoryError::OwnerLimit => Self::MemoryClosed,
            MemoryError::Busy => Self::MemoryBusy,
            MemoryError::InvalidLayout
            | MemoryError::InvalidUtf8Boundary
            | MemoryError::InvalidRange
            | MemoryError::UnsupportedAlignment { .. }
            | MemoryError::UnknownRegion(_)
            | MemoryError::DuplicateRegion(_)
            | MemoryError::UnsupportedRunContract
            | MemoryError::MissingRuntimeStorage
            | MemoryError::ConstructionAlreadyBound
            | MemoryError::ConstructionUnbound
            | MemoryError::ConstructionDuplicateKey(_)
            | MemoryError::ConstructionMissingKey(_)
            | MemoryError::ConstructionTypeMismatch(_)
            | MemoryError::ConstructionAlreadyClaimed(_)
            | MemoryError::ControlPoolAlias => Self::Invalid,
        }
    }

    /// Classify a `PreparedTursoRowMemoryError` into its paired C-ABI `SqlStatus`.
    #[must_use]
    pub const fn from_prepared_row_mem(
        error: effect_sql::sqlx::PreparedTursoRowMemoryError,
    ) -> Self {
        match error {
            effect_sql::sqlx::PreparedTursoRowMemoryError::NoSlot => Self::PreparedRowNoSlot,
            effect_sql::sqlx::PreparedTursoRowMemoryError::Capacity => Self::PreparedRowCapacity,
            effect_sql::sqlx::PreparedTursoRowMemoryError::ArithmeticOverflow => {
                Self::MemoryTooLarge
            }
            effect_sql::sqlx::PreparedTursoRowMemoryError::Allocation => Self::MemoryBudget,
        }
    }

    /// Classify a `PreparedSqlStatementError` into its paired C-ABI `SqlStatus`.
    #[must_use]
    pub const fn from_prepared_stmt_err(error: PreparedSqlStatementError) -> Self {
        match error {
            PreparedSqlStatementError::Memory(mem) => Self::from_memory(mem),
            PreparedSqlStatementError::InvalidIdentifier => Self::Identifier,
            PreparedSqlStatementError::InvalidSql => Self::Invalid,
        }
    }

    /// Classify a native `sqlx::Error` into `SqlStatus` while preserving constraint violations.
    #[must_use]
    pub fn from_sqlx(error: &effect_sql::sqlx::Error) -> Self {
        if let Some(db_err) = error.as_database_error()
            && matches!(
                db_err.kind(),
                SqlxErrorKind::UniqueViolation
                    | SqlxErrorKind::ForeignKeyViolation
                    | SqlxErrorKind::NotNullViolation
                    | SqlxErrorKind::CheckViolation
            )
        {
            return Self::Constraint;
        }
        match error {
            effect_sql::sqlx::Error::RowNotFound => Self::RowAbsent,
            effect_sql::sqlx::Error::Configuration(_) => Self::Config,
            effect_sql::sqlx::Error::ColumnDecode { .. }
            | effect_sql::sqlx::Error::ColumnIndexOutOfBounds { .. }
            | effect_sql::sqlx::Error::ColumnNotFound(_)
            | effect_sql::sqlx::Error::Decode(_)
            | effect_sql::sqlx::Error::TypeNotFound { .. } => Self::Decode,
            effect_sql::sqlx::Error::PoolClosed => Self::MemoryClosed,
            effect_sql::sqlx::Error::PoolTimedOut => Self::MemoryBusy,
            effect_sql::sqlx::Error::Database(_)
            | effect_sql::sqlx::Error::Io(_)
            | effect_sql::sqlx::Error::Tls(_)
            | effect_sql::sqlx::Error::Protocol(_)
            | effect_sql::sqlx::Error::Encode(_)
            | effect_sql::sqlx::Error::AnyDriverError(_)
            | effect_sql::sqlx::Error::WorkerCrashed
            | effect_sql::sqlx::Error::Migrate(_)
            | effect_sql::sqlx::Error::InvalidArgument(_)
            | effect_sql::sqlx::Error::BeginFailed
            | effect_sql::sqlx::Error::InvalidSavePointStatement
            | _ => Self::Provider,
        }
    }

    /// Map an untouched `MigrationPhase` into its stable C-ABI `SQL_PHASE_*` discriminant.
    #[must_use]
    pub const fn from_migration_phase(phase: MigrationPhase) -> u8 {
        match phase {
            MigrationPhase::Validate => SQL_PHASE_VALIDATE,
            MigrationPhase::Lock => SQL_PHASE_LOCK,
            MigrationPhase::History => SQL_PHASE_HISTORY,
            MigrationPhase::Recovery => SQL_PHASE_RECOVERY,
            MigrationPhase::Apply => SQL_PHASE_APPLY,
            MigrationPhase::Journal => SQL_PHASE_JOURNAL,
            MigrationPhase::Commit => SQL_PHASE_COMMIT,
            MigrationPhase::Cleanup => SQL_PHASE_CLEANUP,
        }
    }

    /// Classify an untouched `effect_sql::SqlError` into C-ABI `SqlErrorMeta`.
    #[must_use]
    pub fn classify_sql_error(error: &SqlError) -> SqlErrorMeta {
        let uncertain = u8::from(error.outcome_uncertain());
        let plain = |status: Self| SqlErrorMeta {
            status,
            migration_phase: SQL_PHASE_NONE,
            outcome_uncertain: uncertain,
            migration_version: None,
        };
        match error {
            SqlError::CommitOutcomeUnknown(_) => SqlErrorMeta {
                status: Self::CommitOutcomeUnknown,
                migration_phase: SQL_PHASE_NONE,
                outcome_uncertain: 1,
                migration_version: None,
            },
            SqlError::ReplicaNotAuthoritative => plain(Self::ReplicaNotAuthoritative),
            SqlError::MaintenanceRequired => plain(Self::MaintenanceRequired),
            SqlError::RowAbsent => plain(Self::RowAbsent),
            SqlError::InactiveSession => plain(Self::InactiveSession),
            SqlError::Consumed => plain(Self::Consumed),
            SqlError::RowLimit { .. } => plain(Self::RowLimit),
            SqlError::Identifier(_) => plain(Self::Identifier),
            SqlError::Binding(_) => plain(Self::Binding),
            SqlError::Configuration(_) => plain(Self::Config),
            SqlError::Memory(mem) => plain(Self::from_memory(*mem)),
            SqlError::PreparedRow(pr) => plain(Self::from_prepared_row_mem(*pr)),
            SqlError::PreparedStatement(ps) => plain(Self::from_prepared_stmt_err(*ps)),
            SqlError::Provider(sqlx_err) => plain(Self::from_sqlx(sqlx_err)),
            SqlError::Decode(row_err) => plain(match row_err {
                RowError::Memory(mem) => Self::from_memory(*mem),
                RowError::InvalidDecoder
                | RowError::MissingBorrowedDecoder
                | RowError::MissingColumn(_)
                | RowError::NullColumn(_)
                | RowError::Native { .. }
                | RowError::Schema { .. }
                | RowError::Validation(_) => Self::Decode,
            }),
            SqlError::Cleanup { .. }
            | SqlError::Migration { .. }
            | SqlError::NativeInvocation(_) => Self::classify_composite_sql_error(error, uncertain),
        }
    }

    /// Classify composite `SqlError` variants (`Cleanup`, `Migration`, `NativeInvocation`).
    #[must_use]
    fn classify_composite_sql_error(error: &SqlError, uncertain: u8) -> SqlErrorMeta {
        let plain = |status: Self| SqlErrorMeta {
            status,
            migration_phase: SQL_PHASE_NONE,
            outcome_uncertain: uncertain,
            migration_version: None,
        };
        match error {
            SqlError::Cleanup { .. } => plain(if uncertain != 0 {
                Self::CommitOutcomeUnknown
            } else {
                Self::Cleanup
            }),
            SqlError::Migration {
                phase,
                version,
                source,
                ..
            } => SqlErrorMeta {
                status: if uncertain != 0 {
                    Self::CommitOutcomeUnknown
                } else if matches!(source.as_ref(), SqlError::ReplicaNotAuthoritative) {
                    Self::ReplicaNotAuthoritative
                } else {
                    Self::Migration
                },
                migration_phase: Self::from_migration_phase(*phase),
                outcome_uncertain: uncertain,
                migration_version: *version,
            },
            SqlError::NativeInvocation(exit) => match exit.as_ref() {
                effect::Exit::Fail(inner) => Self::classify_sql_error(inner),
                effect::Exit::Interrupted => plain(Self::Cancelled),
                effect::Exit::FinalizationFailed(_) => plain(if uncertain != 0 {
                    Self::CommitOutcomeUnknown
                } else {
                    Self::Cleanup
                }),
                effect::Exit::Success(()) | effect::Exit::Die(_) => plain(Self::Defect),
            },
            SqlError::CommitOutcomeUnknown(_)
            | SqlError::ReplicaNotAuthoritative
            | SqlError::MaintenanceRequired
            | SqlError::RowAbsent
            | SqlError::InactiveSession
            | SqlError::Consumed
            | SqlError::RowLimit { .. }
            | SqlError::Identifier(_)
            | SqlError::Binding(_)
            | SqlError::Configuration(_)
            | SqlError::Memory(_)
            | SqlError::PreparedRow(_)
            | SqlError::PreparedStatement(_)
            | SqlError::Provider(_)
            | SqlError::Decode(_) => Self::classify_sql_error(error),
        }
    }

    /// Classify an untouched `effect_sql::SqlStartupError` into C-ABI `SqlErrorMeta`.
    #[must_use]
    pub fn classify_startup_error(error: &SqlStartupError) -> SqlErrorMeta {
        match error {
            SqlStartupError::MissingNativeMemoryEnvelope(_) => SqlErrorMeta {
                status: Self::NativeMemoryUnacknowledged,
                migration_phase: SQL_PHASE_NONE,
                outcome_uncertain: 0,
                migration_version: None,
            },
            SqlStartupError::Sql(sql_err) => Self::classify_sql_error(sql_err),
        }
    }
}

/// Structured error metadata projected across the C ABI.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct SqlErrorMeta {
    pub status: SqlStatus,
    pub migration_phase: u8,
    pub outcome_uncertain: u8,
    pub migration_version: Option<i64>,
}

/// Consumer-supplied explicit SQL capacities (ZERO hardcoded library defaults).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct SqlCapacities {
    pub max_connections: u32,
    pub sessions: u32,
    pub frames_per_session: u32,
    pub row_lanes: u32,
    pub rows_per_lane: u32,
    pub max_columns_per_row: u32,
    pub bytes_per_row: u32,
    pub column_name_bytes: u32,
    pub column_type_bytes: u32,
    pub prepared_statements: u32,
    pub statement_sql_bytes: u32,
    pub statement_bindings: u32,
    pub statement_binding_bytes: u32,
    pub prepared_batches: u32,
    pub statements_per_batch: u32,
    pub result_outputs: u32,
    pub rows_per_output: u32,
    pub cleanup_buffers: u32,
    pub cleanup_retained_entries: u32,
    pub panic_slots: u32,
    pub panic_bytes_per_message: u32,
    pub recipe_frames: u32,
}

/// Exact lower-bound byte floors for all 7 physically disjoint SQL partitions.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct SqlDemand {
    pub min_total_bytes: usize,
    pub required_alignment: usize,
    pub min_meta_bytes: usize,
    pub min_sessions_bytes: usize,
    pub min_row_lanes_bytes: usize,
    pub min_statements_bytes: usize,
    pub min_batches_bytes: usize,
    pub min_rows_bytes: usize,
    pub min_cleanup_bytes: usize,
}

/// Consumer-assigned fixed byte budget across the 7 SQL partitions in `Region[SqlSegment]`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct SqlSegmentBudget {
    pub total_segment_bytes: usize,
    pub alignment: usize,
    pub meta_bytes: usize,
    pub sessions_bytes: usize,
    pub row_lanes_bytes: usize,
    pub statements_bytes: usize,
    pub batches_bytes: usize,
    pub rows_bytes: usize,
    pub cleanup_bytes: usize,
}

impl SqlSegmentBudget {
    /// Checked sum of all 7 disjoint SQL sub-partition byte capacities.
    #[must_use]
    pub const fn sub_partition_sum(&self) -> Option<usize> {
        let Some(s1) = self.meta_bytes.checked_add(self.sessions_bytes) else {
            return None;
        };
        let Some(s2) = s1.checked_add(self.row_lanes_bytes) else {
            return None;
        };
        let Some(s3) = s2.checked_add(self.statements_bytes) else {
            return None;
        };
        let Some(s4) = s3.checked_add(self.batches_bytes) else {
            return None;
        };
        let Some(s5) = s4.checked_add(self.rows_bytes) else {
            return None;
        };
        s5.checked_add(self.cleanup_bytes)
    }
}

/// Per-partition active/peak/refusal telemetry across all 7 SQL partitions.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct SqlMemoryReport {
    pub committed_bytes: usize,
    pub root_control_bytes: usize,
    pub partition_storage_bytes: usize,
    pub meta: MojoRegionUsage,
    pub sessions: MojoRegionUsage,
    pub row_lanes: MojoRegionUsage,
    pub statements: MojoRegionUsage,
    pub batches: MojoRegionUsage,
    pub rows: MojoRegionUsage,
    pub cleanup: MojoRegionUsage,
}

/// Explicit SQL/Turso connection options enforcing `validate_native_memory` honesty.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct SqlConnectOptions {
    pub url_or_path: MojoSlice,
    pub sync_remote_url: MojoSlice,
    pub sync_auth_token: MojoSlice,
    pub statement_cache_capacity: u32,
    pub busy_timeout_ms: u32,
    pub foreign_keys: u8,
    pub create_if_missing: u8,
    pub read_only: u8,
    pub experimental_fts: u8,
    pub acknowledge_native_turso_memory: u8,
    pub in_memory: u8,
    pub pad: [u8; 2],
}

/// Typed positional SQL parameter passed across C ABI.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct SqlParam {
    pub kind: u8,
    pub pad: [u8; 7],
    pub i64_val: i64,
    pub f64_val: f64,
    pub bytes: MojoSlice,
}

impl SqlParam {
    /// Construct a SQL `NULL` parameter.
    #[must_use]
    pub const fn null() -> Self {
        Self {
            kind: SQL_PARAM_NULL,
            pad: [0; 7],
            i64_val: 0,
            f64_val: 0.0,
            bytes: MojoSlice::empty(),
        }
    }

    /// Construct a 64-bit signed integer (`INTEGER`) parameter.
    #[must_use]
    pub const fn int64(val: i64) -> Self {
        Self {
            kind: SQL_PARAM_INT64,
            pad: [0; 7],
            i64_val: val,
            f64_val: 0.0,
            bytes: MojoSlice::empty(),
        }
    }

    /// Construct a 64-bit floating-point (`REAL`) parameter.
    #[must_use]
    pub const fn float64(val: f64) -> Self {
        Self {
            kind: SQL_PARAM_FLOAT64,
            pad: [0; 7],
            i64_val: 0,
            f64_val: val,
            bytes: MojoSlice::empty(),
        }
    }

    /// Construct a borrowed UTF-8 `TEXT` parameter referencing `bytes`.
    #[must_use]
    pub const fn text(bytes: &[u8]) -> Self {
        Self {
            kind: SQL_PARAM_TEXT,
            pad: [0; 7],
            i64_val: 0,
            f64_val: 0.0,
            bytes: MojoSlice::from_bytes(bytes),
        }
    }

    /// Construct a borrowed `BLOB` parameter referencing `bytes`.
    #[must_use]
    pub const fn blob(bytes: &[u8]) -> Self {
        Self {
            kind: SQL_PARAM_BLOB,
            pad: [0; 7],
            i64_val: 0,
            f64_val: 0.0,
            bytes: MojoSlice::from_bytes(bytes),
        }
    }
}

/// Single statement entry inside a prepared SQL batch.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct SqlBatchStatement {
    pub sql: MojoSlice,
    pub params: *const SqlParam,
    pub param_count: usize,
}

/// Migration catalog step passed from Mojo to `SqlMigrator`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct SqlMigrationEntry {
    pub version: i64,
    pub no_tx: u8,
    pub pad: [u8; 7],
    pub name: MojoSlice,
    pub up_sql: MojoSlice,
    pub down_sql: MojoSlice,
}

/// Fixed byte capacity of `SqlDirtyMigrationInfo.name_buf` (matching `effect_sql_bridge.h`).
pub const DIRTY_MIGRATION_NAME_BUF_LEN: usize = 128;
/// Fixed byte capacity of `SqlDirtyMigrationInfo.checksum_buf` (matching `effect_sql_bridge.h`).
pub const DIRTY_MIGRATION_CHECKSUM_BUF_LEN: usize = 48;

/// Dirty migration inspection output (self-contained fixed-size C struct).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct SqlDirtyMigrationInfo {
    pub version: i64,
    pub present: u8,
    pub direction: u8,
    pub pad: [u8; 6],
    pub name_len: usize,
    pub checksum_len: usize,
    pub name_buf: [u8; DIRTY_MIGRATION_NAME_BUF_LEN],
    pub checksum_buf: [u8; DIRTY_MIGRATION_CHECKSUM_BUF_LEN],
}

impl Default for SqlDirtyMigrationInfo {
    fn default() -> Self {
        Self {
            version: 0,
            present: 0,
            direction: SQL_MIGRATION_DIR_NONE,
            pad: [0; 6],
            name_len: 0,
            checksum_len: 0,
            name_buf: [0; DIRTY_MIGRATION_NAME_BUF_LEN],
            checksum_buf: [0; DIRTY_MIGRATION_CHECKSUM_BUF_LEN],
        }
    }
}

/// Safe native Turso sync statistics (excludes revision strings, URLs, credentials).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct SqlSyncStats {
    pub cdc_operations: i64,
    pub main_wal_bytes: u64,
    pub revert_wal_bytes: u64,
    pub last_pull_unix_seconds: i64,
    pub last_push_unix_seconds: i64,
    pub network_sent_bytes: usize,
    pub network_received_bytes: usize,
    pub has_last_pull: u8,
    pub has_last_push: u8,
    pub pad: [u8; 6],
}

/// Settled result of a non-blocking `SqlAsyncOp` polled from Mojo `PendingOperation`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct SqlOpOutcome {
    pub status: i32,
    pub migration_phase: u8,
    pub outcome_uncertain: u8,
    pub bool_val: u8,
    pub has_migration_version: u8,
    pub u64_val: u64,
    pub i64_val: i64,
    pub handle: *mut c_void,
}

// SAFETY: `handle` in `SqlOpOutcome` represents unique ownership of a heap handle
// (`SqlRowSet`, `SqlSessionHandle`, `SqlCursorHandle`) transferred once from the
// Tokio worker task to the polling thread.
#[allow(clippy::non_send_fields_in_send_ty)]
unsafe impl Send for SqlOpOutcome {}

impl Default for SqlOpOutcome {
    fn default() -> Self {
        Self {
            status: SqlStatus::Pending.as_i32(),
            migration_phase: SQL_PHASE_NONE,
            outcome_uncertain: 0,
            bool_val: 0,
            has_migration_version: 0,
            u64_val: 0,
            i64_val: 0,
            handle: core::ptr::null_mut(),
        }
    }
}

impl SqlOpOutcome {
    /// Construct a successful `SqlOpOutcome` with zeroed payload fields.
    #[must_use]
    pub const fn ok() -> Self {
        Self {
            status: SqlStatus::Ok.as_i32(),
            migration_phase: SQL_PHASE_NONE,
            outcome_uncertain: 0,
            bool_val: 0,
            has_migration_version: 0,
            u64_val: 0,
            i64_val: 0,
            handle: core::ptr::null_mut(),
        }
    }

    /// Construct a terminal `SqlOpOutcome` from a plain `SqlStatus`.
    #[must_use]
    pub const fn from_status(status: SqlStatus) -> Self {
        Self {
            status: status.as_i32(),
            migration_phase: SQL_PHASE_NONE,
            outcome_uncertain: if matches!(status, SqlStatus::CommitOutcomeUnknown) {
                1
            } else {
                0
            },
            bool_val: 0,
            has_migration_version: 0,
            u64_val: 0,
            i64_val: 0,
            handle: core::ptr::null_mut(),
        }
    }

    /// Construct a terminal `SqlOpOutcome` preserving migration phase, version, and uncertainty.
    #[must_use]
    pub const fn from_meta(meta: SqlErrorMeta) -> Self {
        let (has_ver, ver) = match meta.migration_version {
            Some(v) => (1, v),
            None => (0, 0),
        };
        Self {
            status: meta.status.as_i32(),
            migration_phase: meta.migration_phase,
            outcome_uncertain: meta.outcome_uncertain,
            bool_val: 0,
            has_migration_version: has_ver,
            u64_val: 0,
            i64_val: ver,
            handle: core::ptr::null_mut(),
        }
    }
}

const _: () = {
    let ptr = size_of::<usize>();
    assert!(size_of::<SqlCapacities>() == 22 * 4);
    assert!(align_of::<SqlCapacities>() == 4);
    assert!(offset_of!(SqlCapacities, max_connections) == 0);
    assert!(offset_of!(SqlCapacities, recipe_frames) == 21 * 4);
    assert!(size_of::<SqlDemand>() == 9 * ptr);
    assert!(align_of::<SqlDemand>() == align_of::<usize>());
    assert!(offset_of!(SqlDemand, min_total_bytes) == 0);
    assert!(offset_of!(SqlDemand, min_cleanup_bytes) == 8 * ptr);
    assert!(size_of::<SqlSegmentBudget>() == 9 * ptr);
    assert!(align_of::<SqlSegmentBudget>() == align_of::<usize>());
    assert!(offset_of!(SqlSegmentBudget, total_segment_bytes) == 0);
    assert!(offset_of!(SqlSegmentBudget, cleanup_bytes) == 8 * ptr);
    assert!(size_of::<SqlMemoryReport>() == 31 * ptr);
    assert!(align_of::<SqlMemoryReport>() == align_of::<usize>());
    assert!(offset_of!(SqlMemoryReport, meta) == 3 * ptr);
    assert!(offset_of!(SqlMemoryReport, cleanup) == 27 * ptr);
    assert!(size_of::<SqlConnectOptions>() == 6 * ptr + 16);
    assert!(align_of::<SqlConnectOptions>() == align_of::<usize>());
    assert!(offset_of!(SqlConnectOptions, statement_cache_capacity) == 6 * ptr);
    assert!(offset_of!(SqlConnectOptions, pad) == 6 * ptr + 14);
    assert!(size_of::<SqlParam>() == 24 + 2 * ptr);
    assert!(align_of::<SqlParam>() == 8);
    assert!(offset_of!(SqlParam, i64_val) == 8);
    assert!(offset_of!(SqlParam, f64_val) == 16);
    assert!(offset_of!(SqlParam, bytes) == 24);
    assert!(size_of::<SqlBatchStatement>() == 4 * ptr);
    assert!(align_of::<SqlBatchStatement>() == align_of::<usize>());
    assert!(offset_of!(SqlBatchStatement, params) == 2 * ptr);
    assert!(offset_of!(SqlBatchStatement, param_count) == 3 * ptr);
    assert!(size_of::<SqlMigrationEntry>() == 16 + 6 * ptr);
    assert!(align_of::<SqlMigrationEntry>() == 8);
    assert!(offset_of!(SqlMigrationEntry, name) == 16);
    assert!(offset_of!(SqlMigrationEntry, up_sql) == 16 + 2 * ptr);
    assert!(offset_of!(SqlMigrationEntry, down_sql) == 16 + 4 * ptr);
    assert!(size_of::<SqlDirtyMigrationInfo>() == 192 + 2 * ptr);
    assert!(align_of::<SqlDirtyMigrationInfo>() == 8);
    assert!(offset_of!(SqlDirtyMigrationInfo, name_len) == 16);
    assert!(offset_of!(SqlDirtyMigrationInfo, checksum_len) == 16 + ptr);
    assert!(offset_of!(SqlDirtyMigrationInfo, name_buf) == 16 + 2 * ptr);
    assert!(offset_of!(SqlDirtyMigrationInfo, checksum_buf) == 144 + 2 * ptr);
    assert!(size_of::<SqlSyncStats>() == 48 + 2 * ptr);
    assert!(align_of::<SqlSyncStats>() == 8);
    assert!(offset_of!(SqlSyncStats, network_sent_bytes) == 40);
    assert!(offset_of!(SqlSyncStats, network_received_bytes) == 40 + ptr);
    assert!(offset_of!(SqlSyncStats, has_last_pull) == 40 + 2 * ptr);
    assert!(size_of::<SqlOpOutcome>() == 24 + ptr);
    assert!(align_of::<SqlOpOutcome>() == 8);
    assert!(offset_of!(SqlOpOutcome, u64_val) == 8);
    assert!(offset_of!(SqlOpOutcome, i64_val) == 16);
    assert!(offset_of!(SqlOpOutcome, handle) == 24);
};
