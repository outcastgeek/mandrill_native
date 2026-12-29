//! Full `TursoConnectOptions` + `TursoPoolOptions` validation (ACL2 Domain 20)
//! and strict `REGION_SQL` regional pool preparation (ZERO unbudgeted fallbacks).

use crate::abi::{
    MANDRILL_SQL_EXP_ATTACH, MANDRILL_SQL_EXP_CUSTOM_TYPES, MANDRILL_SQL_EXP_GENERATED_COLUMNS,
    MANDRILL_SQL_EXP_INDEX_METHOD, MANDRILL_SQL_EXP_MATERIALIZED_VIEWS,
    MANDRILL_SQL_EXP_MULTIPROCESS_WAL, MANDRILL_SQL_EXP_MVCC_PASSIVE_CHECKPOINT,
    MANDRILL_SQL_EXP_VACUUM, MANDRILL_SQL_EXP_VALID_MASK, MANDRILL_SQL_EXP_WITHOUT_ROWID,
    MANDRILL_SQL_FLAG_CREATE_IF_MISSING, MANDRILL_SQL_FLAG_FOREIGN_KEYS,
    MANDRILL_SQL_FLAG_IMMUTABLE, MANDRILL_SQL_FLAG_LOG_SLOW_STATEMENTS,
    MANDRILL_SQL_FLAG_LOG_STATEMENTS, MANDRILL_SQL_FLAG_MVCC, MANDRILL_SQL_FLAG_READ_ONLY,
    MANDRILL_SQL_FLAG_SHARED_CACHE, MANDRILL_SQL_FLAG_TEST_BEFORE_ACQUIRE,
    MANDRILL_SQL_FLAGS_VALID_MASK, MANDRILL_SQL_SYNC_FLAG_BOOTSTRAP_IF_EMPTY,
    MANDRILL_SQL_SYNC_FLAG_LOGICAL_MVCC_PULL, MANDRILL_SQL_SYNC_FLAG_PAGE_STREAM_PULL,
    MANDRILL_SQL_SYNC_FLAGS_VALID_MASK, MandrillSqlPoolOpenConfig, MandrillStatus,
};
use crate::ffi::{BridgeResult, map_memory_status, read_slice_utf8};
use crate::memory::{REGION_SQL, run_frames_work_layout};
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use crate::sql::{DynamicSqlScalar, SqlRowset};
use effect::memory::{
    Admission, Bytes, CapacityUnit, FramePool, MemoryError, ResourceCapacity, RunFrames,
};
use effect::{
    Effect, EffectConstruction, PanicMessageOverflow, PreparedPanicConfig, PreparedPanicPool,
    effect, effect_try_future,
};
use effect_server::partition_demand::layout_envelope;
use effect_sql::sqlx::{
    ConnectOptions as _, PreparedTursoRowsCapacity, PreparedTursoRowsPool, TursoConnectOptions,
    TursoEncryptionOptions, TursoExperimentalFeature, TursoPool, TursoPoolOptions,
    TursoSyncOptions,
};
use effect_sql::{
    OwnedStatement, PreparedNativeRowsError, PreparedSqlBatchCapacity, PreparedSqlBatchItem,
    PreparedSqlBatchPool, PreparedSqlRowLanes, PreparedSqlRowsCapacity, PreparedSqlRowsPool,
    PreparedSqlSessionCapacity, PreparedSqlSessionPool, PreparedSqlStatement,
    PreparedSqlStatementCapacity, PreparedSqlStatementPool, SqlClient, SqlError, SqlStatement, sql,
};
use std::alloc::Layout;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

const DEFAULT_BUSY_TIMEOUT_MS: u64 = 5_000;
const SQL_RECIPE_FRAME_COUNT: usize = 8;
const SQL_OBS_FRAME_COUNT: usize = 32;
const SQL_RECIPE_FRAME_BYTES: usize = 4096;
const SQL_OBS_FRAME_BYTES: usize = 1024;
const SQL_RECIPE_FRAME_ALIGN: usize = 64;
const SQL_OBS_FRAMES_PER_OP: usize = 24;
const SQL_OBS_CANCEL_LISTENERS: usize = 4;
const SQL_PANIC_SLOTS: usize = 12;
const SQL_PANIC_MSG_BYTES: usize = 256;
const DEFAULT_ROW_MAX_COLUMNS: usize = 32;
const DEFAULT_ROW_BYTES_PER_ROW: usize = 4096;
const DEFAULT_ROW_COL_NAME_BYTES: usize = 512;
const DEFAULT_ROW_COL_TYPE_BYTES: usize = 256;
const DEFAULT_SESSION_FRAMES: usize = 8;
const DEFAULT_PREPARED_BATCH_STATEMENTS: usize = 8;
const DEFAULT_PREPARED_STMT_SQL_BYTES: usize = 1024;
const DEFAULT_PREPARED_STMT_BINDINGS: usize = 16;
const DEFAULT_PREPARED_STMT_BINDING_BYTES: usize = 1024;

const POOL_FLAG_READ_ONLY: u8 = 1 << 0;
const POOL_FLAG_REPLICA: u8 = 1 << 1;
const POOL_FLAG_WAL: u8 = 1 << 2;
const POOL_FLAG_ENCRYPTED: u8 = 1 << 3;
const POOL_FLAG_TEST_BEFORE_ACQUIRE: u8 = 1 << 4;

/// Validated pool/connect configuration ready to open against Turso + `REGION_SQL`.
pub struct ValidatedPoolConfig {
    pub mode_flags: u8,
    pub max_connections: u32,
    pub min_connections: u32,
    pub acquire_timeout_ms: u64,
    pub idle_timeout_ms: u64,
    pub max_lifetime_ms: u64,
    pub connect_options: TursoConnectOptions,
    pub prepared_sessions: usize,
    pub prepared_row_lanes: usize,
    pub prepared_rows_per_lane: usize,
    pub max_rows_limit: usize,
}

impl ValidatedPoolConfig {
    #[must_use]
    pub const fn is_read_only(&self) -> bool {
        (self.mode_flags & POOL_FLAG_READ_ONLY) != 0
    }

    #[must_use]
    pub const fn is_replica(&self) -> bool {
        (self.mode_flags & POOL_FLAG_REPLICA) != 0
    }

    #[must_use]
    pub const fn is_wal(&self) -> bool {
        (self.mode_flags & POOL_FLAG_WAL) != 0
    }

    #[must_use]
    pub const fn is_encrypted(&self) -> bool {
        (self.mode_flags & POOL_FLAG_ENCRYPTED) != 0
    }

    #[must_use]
    pub const fn test_before_acquire(&self) -> bool {
        (self.mode_flags & POOL_FLAG_TEST_BEFORE_ACQUIRE) != 0
    }
}

/// Regional `REGION_SQL` pools prepared strictly from `rt.memory` for one open pool.
pub struct PreparedSqlRegionBundle {
    pub recipes: FramePool<'static>,
    pub obs_storage: EffectConstruction<MandrillRuntimeEnv, MandrillStatus>,
    pub obs_run_frames: RunFrames,
    pub panics: Arc<PreparedPanicPool>,
    pub pending_admission: Arc<Admission<'static, 1>>,
    pub session_pool: Option<Arc<PreparedSqlSessionPool>>,
    pub row_lanes: Option<Arc<PreparedSqlRowLanes>>,
    pub shared_rows: Option<Arc<PreparedTursoRowsPool>>,
    pub statement_pool: Option<Arc<PreparedSqlStatementPool>>,
    pub batch_pool: Option<Arc<PreparedSqlBatchPool>>,
    pub batch_rows_pool: Option<Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<()>>>>,
}

/// Assembled `SqlClient` paired with its regional observation storage, `RunFrames`, and
/// optional prepared statement/batch/rows pools in `REGION_SQL`.
pub struct AssembledSqlClient {
    pub client: SqlClient,
    pub obs_storage: EffectConstruction<MandrillRuntimeEnv, MandrillStatus>,
    pub obs_run_frames: RunFrames,
    pub statement_pool: Option<Arc<PreparedSqlStatementPool>>,
    pub batch_pool: Option<Arc<PreparedSqlBatchPool>>,
    pub batch_rows_pool: Option<Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<()>>>>,
}

struct DecodedPoolStrings<'a> {
    url: &'a str,
    vfs: &'a str,
    cipher: &'a str,
    hexkey: &'a str,
    sync_url: &'a str,
    sync_token: &'a str,
    sync_client: &'a str,
}

/// Construct a [`ValidatedPoolConfig`] for legacy `mandrill_sql_pool_open` defaults.
pub fn validate_legacy_pool_open(
    url: &str,
    max_connections: u32,
    enable_mvcc: bool,
) -> BridgeResult<ValidatedPoolConfig> {
    let trimmed = url.trim();
    if trimmed.is_empty() || max_connections == 0 {
        return Err((
            MandrillStatus::InvalidArg,
            "SQL pool URL must be non-empty and max_connections > 0",
        ));
    }
    let is_memory = is_memory_url(trimmed);
    let mut flags = MANDRILL_SQL_FLAG_FOREIGN_KEYS;
    if enable_mvcc {
        flags |= MANDRILL_SQL_FLAG_MVCC;
    }
    if !is_memory {
        flags |= MANDRILL_SQL_FLAG_CREATE_IF_MISSING;
    }
    let cfg = MandrillSqlPoolOpenConfig {
        max_connections,
        flags,
        busy_timeout_ms: DEFAULT_BUSY_TIMEOUT_MS,
        ..MandrillSqlPoolOpenConfig::defaults()
    };
    let strings = DecodedPoolStrings {
        url: trimmed,
        vfs: "",
        cipher: "",
        hexkey: "",
        sync_url: "",
        sync_token: "",
        sync_client: "",
    };
    validate_pool_config_parts(&cfg, &strings, &[])
}

/// Decode and validate a C-ABI `MandrillSqlPoolOpenConfig` fail-closed (ACL2 Domain 20).
///
/// # Safety
/// All `BorrowedSlice` and `pragmas_ptr..pragmas_len` references inside `cfg` must be valid.
pub unsafe fn parse_and_validate_pool_config(
    cfg: &MandrillSqlPoolOpenConfig,
) -> BridgeResult<ValidatedPoolConfig> {
    // SAFETY: caller guarantees all slices in `cfg` are valid for reads.
    let url = unsafe { read_slice_utf8(cfg.url) }.map_err(|st| (st, "invalid SQL URL"))?;
    // SAFETY: caller guarantees slice validity.
    let vfs = unsafe { read_slice_utf8(cfg.vfs) }.map_err(|st| (st, "invalid SQL vfs"))?;
    // SAFETY: caller guarantees slice validity.
    let cipher = unsafe { read_slice_utf8(cfg.encryption_cipher) }
        .map_err(|st| (st, "invalid SQL encryption_cipher"))?;
    // SAFETY: caller guarantees slice validity.
    let hexkey = unsafe { read_slice_utf8(cfg.encryption_hexkey) }
        .map_err(|st| (st, "invalid SQL encryption_hexkey"))?;
    // SAFETY: caller guarantees slice validity.
    let sync_url = unsafe { read_slice_utf8(cfg.sync_remote_url) }
        .map_err(|st| (st, "invalid SQL sync_remote_url"))?;
    // SAFETY: caller guarantees slice validity.
    let sync_token = unsafe { read_slice_utf8(cfg.sync_auth_token) }
        .map_err(|st| (st, "invalid SQL sync_auth_token"))?;
    // SAFETY: caller guarantees slice validity.
    let sync_client = unsafe { read_slice_utf8(cfg.sync_client_name) }
        .map_err(|st| (st, "invalid SQL sync_client_name"))?;
    // SAFETY: caller guarantees `pragmas_ptr..pragmas_len` validity.
    let pragmas = unsafe { read_pragmas(cfg)? };
    let strings = DecodedPoolStrings {
        url,
        vfs,
        cipher,
        hexkey,
        sync_url,
        sync_token,
        sync_client,
    };
    validate_pool_config_parts(cfg, &strings, &pragmas)
}

unsafe fn read_pragmas(cfg: &MandrillSqlPoolOpenConfig) -> BridgeResult<Vec<(String, String)>> {
    if cfg.pragmas_len == 0 {
        return Ok(Vec::new());
    }
    if cfg.pragmas_ptr.is_null() {
        return Err((MandrillStatus::InvalidArg, "null pragmas_ptr with non-zero len"));
    }
    // SAFETY: caller guarantees `pragmas_ptr..pragmas_len` is readable.
    let pairs = unsafe { core::slice::from_raw_parts(cfg.pragmas_ptr, cfg.pragmas_len) };
    let mut out = Vec::with_capacity(pairs.len());
    for pair in pairs {
        // SAFETY: caller guarantees slice validity.
        let name = unsafe { read_slice_utf8(pair.name) }
            .map_err(|st| (st, "invalid SQL pragma name"))?;
        // SAFETY: caller guarantees slice validity.
        let value = unsafe { read_slice_utf8(pair.value) }
            .map_err(|st| (st, "invalid SQL pragma value"))?;
        if !is_valid_pragma_name(name) || value.bytes().any(|b| b == 0) {
            return Err((MandrillStatus::InvalidConfig, "invalid SQL pragma name or value"));
        }
        out.push((name.to_owned(), value.to_owned()));
    }
    Ok(out)
}

fn is_valid_pragma_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn is_memory_url(trimmed: &str) -> bool {
    trimmed == ":memory:" || trimmed == "turso::memory:"
}

fn validate_pool_config_parts(
    cfg: &MandrillSqlPoolOpenConfig,
    strings: &DecodedPoolStrings<'_>,
    pragmas: &[(String, String)],
) -> BridgeResult<ValidatedPoolConfig> {
    let trimmed = strings.url.trim();
    if trimmed.is_empty() {
        return Err((MandrillStatus::InvalidArg, "SQL pool URL must be non-empty"));
    }
    validate_pool_bounds(cfg)?;
    let is_memory = is_memory_url(trimmed);
    let is_read_only = (cfg.flags & MANDRILL_SQL_FLAG_READ_ONLY) != 0;
    let create_if_missing = (cfg.flags & MANDRILL_SQL_FLAG_CREATE_IF_MISSING) != 0;
    if is_read_only && create_if_missing {
        return Err((
            MandrillStatus::InvalidConfig,
            "SQL read_only is incompatible with create_if_missing",
        ));
    }
    let encryption = validate_encryption(strings.cipher, strings.hexkey)?;
    let is_encrypted = encryption.is_some();
    let is_wal = !is_memory
        && ((cfg.flags & MANDRILL_SQL_FLAG_MVCC) != 0
            || (cfg.experimental_features_mask & MANDRILL_SQL_EXP_MULTIPROCESS_WAL) != 0
            || pragmas.iter().any(|(k, v)| {
                k.eq_ignore_ascii_case("journal_mode") && v.eq_ignore_ascii_case("wal")
            }));
    let sync = validate_sync(
        cfg,
        strings.sync_url,
        strings.sync_token,
        strings.sync_client,
        is_memory,
        is_read_only,
    )?;
    let is_replica = sync.is_some();
    let connect_options = build_connect_options(
        cfg,
        trimmed,
        is_memory,
        strings.vfs,
        encryption,
        sync,
        pragmas,
    );
    let mut mode_flags = 0_u8;
    if is_read_only {
        mode_flags |= POOL_FLAG_READ_ONLY;
    }
    if is_replica {
        mode_flags |= POOL_FLAG_REPLICA;
    }
    if is_wal {
        mode_flags |= POOL_FLAG_WAL;
    }
    if is_encrypted {
        mode_flags |= POOL_FLAG_ENCRYPTED;
    }
    if (cfg.flags & MANDRILL_SQL_FLAG_TEST_BEFORE_ACQUIRE) != 0 {
        mode_flags |= POOL_FLAG_TEST_BEFORE_ACQUIRE;
    }
    Ok(ValidatedPoolConfig {
        mode_flags,
        max_connections: cfg.max_connections,
        min_connections: cfg.min_connections,
        acquire_timeout_ms: cfg.acquire_timeout_ms,
        idle_timeout_ms: cfg.idle_timeout_ms,
        max_lifetime_ms: cfg.max_lifetime_ms,
        connect_options,
        prepared_sessions: usize::try_from(cfg.prepared_sessions)
            .map_err(|_| (MandrillStatus::InvalidConfig, "prepared_sessions overflow"))?,
        prepared_row_lanes: usize::try_from(cfg.prepared_row_lanes)
            .map_err(|_| (MandrillStatus::InvalidConfig, "prepared_row_lanes overflow"))?,
        prepared_rows_per_lane: usize::try_from(cfg.prepared_rows_per_lane)
            .map_err(|_| (MandrillStatus::InvalidConfig, "prepared_rows_per_lane overflow"))?,
        max_rows_limit: usize::try_from(cfg.max_rows_limit)
            .map_err(|_| (MandrillStatus::InvalidConfig, "max_rows_limit overflow"))?,
    })
}

const fn validate_pool_bounds(cfg: &MandrillSqlPoolOpenConfig) -> BridgeResult<()> {
    if cfg.max_connections == 0 {
        return Err((MandrillStatus::InvalidConfig, "SQL max_connections must be >= 1"));
    }
    if cfg.min_connections > cfg.max_connections {
        return Err((
            MandrillStatus::InvalidConfig,
            "SQL min_connections must be <= max_connections",
        ));
    }
    if cfg.idle_timeout_ms > 0
        && cfg.max_lifetime_ms > 0
        && cfg.idle_timeout_ms > cfg.max_lifetime_ms
    {
        return Err((
            MandrillStatus::InvalidConfig,
            "SQL idle_timeout_ms must be <= max_lifetime_ms",
        ));
    }
    if cfg.flags > MANDRILL_SQL_FLAGS_VALID_MASK {
        return Err((
            MandrillStatus::InvalidConfig,
            "SQL flags contain unknown bits (valid mask 0..=511)",
        ));
    }
    if cfg.experimental_features_mask > MANDRILL_SQL_EXP_VALID_MASK {
        return Err((
            MandrillStatus::InvalidConfig,
            "SQL experimental_features_mask exceeds valid mask 0..=511",
        ));
    }
    if cfg.sync_flags > MANDRILL_SQL_SYNC_FLAGS_VALID_MASK {
        return Err((
            MandrillStatus::InvalidConfig,
            "SQL sync_flags exceed valid mask 0..=15",
        ));
    }
    Ok(())
}

fn validate_encryption(cipher: &str, hexkey: &str) -> BridgeResult<Option<TursoEncryptionOptions>> {
    let has_cipher = !cipher.is_empty();
    let has_key = !hexkey.is_empty();
    if !has_cipher && !has_key {
        return Ok(None);
    }
    if has_cipher != has_key {
        return Err((
            MandrillStatus::InvalidConfig,
            "SQL encryption requires both cipher and hexkey",
        ));
    }
    let valid_hex = hexkey.bytes().all(|b| b.is_ascii_hexdigit());
    let valid_len = hexkey.len() == 32 || hexkey.len() == 64;
    if !valid_hex || !valid_len {
        return Err((
            MandrillStatus::InvalidConfig,
            "SQL encryption hexkey must be 32 or 64 ASCII hex chars",
        ));
    }
    TursoEncryptionOptions::new(cipher, hexkey)
        .map(Some)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid TursoEncryptionOptions"))
}

fn validate_sync(
    cfg: &MandrillSqlPoolOpenConfig,
    sync_url: &str,
    sync_token: &str,
    sync_client: &str,
    is_memory: bool,
    is_read_only: bool,
) -> BridgeResult<Option<TursoSyncOptions>> {
    let has_url = !sync_url.trim().is_empty();
    if !has_url {
        if !sync_token.is_empty()
            || !sync_client.is_empty()
            || cfg.sync_flags != 0
            || cfg.sync_long_poll_timeout_ms != 0
        {
            return Err((
                MandrillStatus::InvalidConfig,
                "SQL sync options require non-empty sync_remote_url",
            ));
        }
        return Ok(None);
    }
    if is_memory || is_read_only {
        return Err((
            MandrillStatus::InvalidConfig,
            "SQL sync is incompatible with :memory: and read_only pools",
        ));
    }
    let pull_bits =
        MANDRILL_SQL_SYNC_FLAG_LOGICAL_MVCC_PULL | MANDRILL_SQL_SYNC_FLAG_PAGE_STREAM_PULL;
    if (cfg.sync_flags & pull_bits) == pull_bits {
        return Err((
            MandrillStatus::InvalidConfig,
            "SQL sync logical_mvcc_pull and page_stream_pull are mutually exclusive",
        ));
    }
    let mut sync = TursoSyncOptions::new(sync_url.trim())
        .with_bootstrap_if_empty((cfg.sync_flags & MANDRILL_SQL_SYNC_FLAG_BOOTSTRAP_IF_EMPTY) != 0);
    if !sync_token.is_empty() {
        sync = sync.with_auth_token(sync_token);
    }
    if !sync_client.is_empty() {
        sync = sync.with_client_name(sync_client);
    }
    if cfg.sync_long_poll_timeout_ms > 0 {
        sync = sync.with_long_poll_timeout(Duration::from_millis(cfg.sync_long_poll_timeout_ms));
    }
    if (cfg.sync_flags & MANDRILL_SQL_SYNC_FLAG_LOGICAL_MVCC_PULL) != 0 {
        sync = sync.with_logical_mvcc_pull(true);
    } else if (cfg.sync_flags & MANDRILL_SQL_SYNC_FLAG_PAGE_STREAM_PULL) != 0 {
        sync = sync.with_logical_mvcc_pull(false);
    }
    Ok(Some(sync))
}

fn build_connect_options(
    cfg: &MandrillSqlPoolOpenConfig,
    trimmed_url: &str,
    is_memory: bool,
    vfs: &str,
    encryption: Option<TursoEncryptionOptions>,
    sync: Option<TursoSyncOptions>,
    pragmas: &[(String, String)],
) -> TursoConnectOptions {
    let mut opts = if is_memory {
        TursoConnectOptions::new().in_memory(true)
    } else {
        let path_str = trimmed_url
            .strip_prefix("turso://")
            .or_else(|| trimmed_url.strip_prefix("file:"))
            .unwrap_or(trimmed_url);
        TursoConnectOptions::new().filename(PathBuf::from(path_str))
    };
    opts = apply_connect_flags(opts, cfg.flags, cfg.busy_timeout_ms, cfg.statement_cache_capacity);
    opts = apply_experimental_features(opts, cfg.experimental_features_mask);
    if !vfs.is_empty() {
        opts = opts.vfs(vfs);
    }
    if let Some(enc) = encryption {
        opts = opts.encryption_options(enc);
    }
    if let Some(s) = sync {
        opts = opts.with_sync_options(s);
    }
    for (name, value) in pragmas {
        let val_opt = if value.is_empty() {
            None
        } else {
            Some(value.clone())
        };
        opts = opts.pragma(name.clone(), val_opt);
    }
    opts
}

fn apply_connect_flags(
    mut opts: TursoConnectOptions,
    flags: u32,
    busy_timeout_ms: u64,
    stmt_cache: u32,
) -> TursoConnectOptions {
    let read_only = (flags & MANDRILL_SQL_FLAG_READ_ONLY) != 0;
    let create_if_missing = (flags & MANDRILL_SQL_FLAG_CREATE_IF_MISSING) != 0;
    let shared_cache = (flags & MANDRILL_SQL_FLAG_SHARED_CACHE) != 0;
    let immutable = (flags & MANDRILL_SQL_FLAG_IMMUTABLE) != 0;
    let mvcc = (flags & MANDRILL_SQL_FLAG_MVCC) != 0;
    let foreign_keys = (flags & MANDRILL_SQL_FLAG_FOREIGN_KEYS) != 0;
    let log_stmts = (flags & MANDRILL_SQL_FLAG_LOG_STATEMENTS) != 0;
    let log_slow = (flags & MANDRILL_SQL_FLAG_LOG_SLOW_STATEMENTS) != 0;

    if read_only {
        opts = opts.read_only(true);
    } else if create_if_missing {
        opts = opts.create_if_missing(true);
    }
    if shared_cache {
        opts = opts.shared_cache(true);
    }
    if immutable {
        opts = opts.immutable(true);
    }
    opts = opts.mvcc(mvcc);
    opts = opts.pragma(
        "foreign_keys",
        Some(String::from(if foreign_keys { "ON" } else { "OFF" })),
    );
    opts = opts.busy_timeout(Duration::from_millis(busy_timeout_ms));
    if stmt_cache > 0
        && let Ok(cap) = usize::try_from(stmt_cache)
    {
        opts = opts.statement_cache_capacity(cap);
    }
    if !log_stmts && !log_slow {
        opts = opts.disable_statement_logging();
    }
    opts
}

fn apply_experimental_features(
    mut opts: TursoConnectOptions,
    mask: u32,
) -> TursoConnectOptions {
    let mapping = [
        (MANDRILL_SQL_EXP_ATTACH, TursoExperimentalFeature::Attach),
        (MANDRILL_SQL_EXP_CUSTOM_TYPES, TursoExperimentalFeature::CustomTypes),
        (
            MANDRILL_SQL_EXP_GENERATED_COLUMNS,
            TursoExperimentalFeature::GeneratedColumns,
        ),
        (MANDRILL_SQL_EXP_INDEX_METHOD, TursoExperimentalFeature::IndexMethod),
        (
            MANDRILL_SQL_EXP_MATERIALIZED_VIEWS,
            TursoExperimentalFeature::MaterializedViews,
        ),
        (
            MANDRILL_SQL_EXP_MULTIPROCESS_WAL,
            TursoExperimentalFeature::MultiprocessWal,
        ),
        (
            MANDRILL_SQL_EXP_MVCC_PASSIVE_CHECKPOINT,
            TursoExperimentalFeature::MvccPassiveCheckpoint,
        ),
        (MANDRILL_SQL_EXP_VACUUM, TursoExperimentalFeature::Vacuum),
        (MANDRILL_SQL_EXP_WITHOUT_ROWID, TursoExperimentalFeature::WithoutRowid),
    ];
    for (bit, feature) in mapping {
        if (mask & bit) != 0 {
            opts = opts.experimental_feature(feature, true);
        }
    }
    opts
}

/// Build configured `TursoPoolOptions` honoring all validated connection pool parameters.
#[must_use]
pub fn build_pool_options(cfg: &ValidatedPoolConfig) -> TursoPoolOptions {
    let mut pool_opts = TursoPoolOptions::new()
        .max_connections(cfg.max_connections)
        .min_connections(cfg.min_connections)
        .test_before_acquire(cfg.test_before_acquire());
    if cfg.acquire_timeout_ms > 0 {
        pool_opts = pool_opts.acquire_timeout(Duration::from_millis(cfg.acquire_timeout_ms));
    }
    if cfg.idle_timeout_ms > 0 {
        pool_opts = pool_opts.idle_timeout(Some(Duration::from_millis(cfg.idle_timeout_ms)));
    }
    if cfg.max_lifetime_ms > 0 {
        pool_opts = pool_opts.max_lifetime(Some(Duration::from_millis(cfg.max_lifetime_ms)));
    }
    pool_opts
}

fn observe_layouts_for<A: Send + 'static>() -> Result<(Layout, Layout), MemoryError> {
    type ObsSelect = fn(&MandrillRuntimeEnv) -> Arc<dyn effect_sql::SqlObservation>;
    let layouts: [Layout; 2] =
        effect_sql::observe_frame_demand::<A, MandrillStatus, MandrillRuntimeEnv>().into();
    let work = layout_envelope(&layouts)?;
    let recipe = effect_sql::observe_recipe_demand::<
        A,
        MandrillStatus,
        MandrillRuntimeEnv,
        ObsSelect,
        fn(&A) -> Option<u64>,
    >()?
    .frame_layout;
    Ok((recipe, work))
}

fn sql_observe_layouts() -> Result<(Layout, Layout), MemoryError> {
    let obs_min = Layout::from_size_align(SQL_OBS_FRAME_BYTES, SQL_RECIPE_FRAME_ALIGN)
        .map_err(|_| MemoryError::InvalidLayout)?;
    let (r_usize, w_usize) = observe_layouts_for::<usize>()?;
    let (r_u64, w_u64) = observe_layouts_for::<u64>()?;
    let (r_unit, w_unit) = observe_layouts_for::<()>()?;
    let (r_exec, w_exec) = observe_layouts_for::<crate::sql::SqlExecSummary>()?;
    let (r_opt, w_opt) = observe_layouts_for::<Option<u64>>()?;
    let recipe_layout = layout_envelope(&[obs_min, r_usize, r_u64, r_unit, r_exec, r_opt])?;
    let work_layout = layout_envelope(&[
        run_frames_work_layout()?,
        w_usize,
        w_u64,
        w_unit,
        w_exec,
        w_opt,
    ])?;
    Ok((recipe_layout, work_layout))
}

fn prepare_sql_obs_run_frames(
    rt: &MandrillRuntimeInner,
    max_connections: u32,
    work_layout: Layout,
) -> BridgeResult<RunFrames> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "REGION_SQL obs RunFrames underbudget");
    let raw_ops = usize::try_from(max_connections).unwrap_or(4);
    let ops = match raw_ops {
        0..=4 => 4,
        5..=7 => raw_ops,
        8.. => 8,
    };
    let work_count = ops.saturating_mul(SQL_OBS_FRAMES_PER_OP);
    let cleanup_count = ops.saturating_mul(4);
    let cancel_slots = ops.saturating_mul(4);
    RunFrames::new(
        rt.memory
            .frames(REGION_SQL, work_count, work_layout)
            .map_err(map_mem)?,
        rt.memory
            .frames(REGION_SQL, cleanup_count, work_layout)
            .map_err(map_mem)?,
    )
    .and_then(|rf| {
        rf.with_cancellation(
            &rt.memory,
            REGION_SQL,
            cancel_slots,
            SQL_OBS_CANCEL_LISTENERS,
        )
    })
    .map_err(map_mem)
}

fn sql_client_op_layouts(include_atomic_batch: bool) -> Result<(Layout, Layout), MemoryError> {
    let base_recipe = Layout::from_size_align(SQL_RECIPE_FRAME_BYTES, SQL_RECIPE_FRAME_ALIGN)
        .map_err(|_| MemoryError::InvalidLayout)?;
    let first_owned =
        SqlClient::first_demand::<OwnedStatement, SqlStatement, SqlRowset, MandrillRuntimeEnv>()?;
    let first_prepared = SqlClient::first_demand::<
        OwnedStatement,
        PreparedSqlStatement,
        SqlRowset,
        MandrillRuntimeEnv,
    >()?;
    let scalar_owned = SqlClient::scalar_demand::<
        OwnedStatement,
        SqlStatement,
        Option<DynamicSqlScalar>,
        MandrillRuntimeEnv,
    >()?;
    let scalar_prepared = SqlClient::scalar_demand::<
        OwnedStatement,
        PreparedSqlStatement,
        Option<DynamicSqlScalar>,
        MandrillRuntimeEnv,
    >()?;
    let batch_op = SqlClient::batch_demand::<
        fn() -> Result<Vec<SqlStatement>, SqlError>,
        MandrillRuntimeEnv,
    >()?;
    let mut recipe = layout_envelope(&[
        base_recipe,
        first_owned.recipe.frame_layout,
        first_prepared.recipe.frame_layout,
        scalar_owned.recipe.frame_layout,
        scalar_prepared.recipe.frame_layout,
        batch_op.recipe.frame_layout,
    ])?;
    let mut work = layout_envelope(&[
        first_owned.maximum_work_layout()?,
        first_prepared.maximum_work_layout()?,
        scalar_owned.maximum_work_layout()?,
        scalar_prepared.maximum_work_layout()?,
        batch_op.maximum_work_layout()?,
    ])?;
    if include_atomic_batch {
        let atomic_batch = SqlClient::batch_into_rows_atomic_demand::<(), MandrillRuntimeEnv>()?;
        recipe = layout_envelope(&[recipe, atomic_batch.recipe.frame_layout])?;
        work = layout_envelope(&[work, atomic_batch.maximum_work_layout()?])?;
    }
    Ok((recipe, work))
}

/// Prepare ALL SQL recipe frames, observation frames, observation `RunFrames`, panic diagnostics,
/// checkout admission, session pool, statement/batch/rows pools, and native row pools strictly
/// from `rt.memory` (`REGION_SQL`).
/// Fails closed with `MandrillStatus::MemoryUnderbudget` when `REGION_SQL` is disabled
/// or underbudgeted — ZERO unbudgeted fallback `MemoryPlan`s!
pub fn prepare_sql_region_bundle(
    rt: &MandrillRuntimeInner,
    cfg: &ValidatedPoolConfig,
) -> BridgeResult<PreparedSqlRegionBundle> {
    if rt.config.sql_bytes == 0 || rt.memory.allocator(REGION_SQL).is_err() {
        return Err((
            MandrillStatus::MemoryUnderbudget,
            "REGION_SQL is disabled or underbudgeted",
        ));
    }
    let map_mem = |e: MemoryError| (map_memory_status(e), "REGION_SQL memory underbudget");
    let (recipe_layout, client_work_layout) =
        sql_client_op_layouts(cfg.prepared_sessions > 0).map_err(map_mem)?;
    let (obs_layout, obs_base_work_layout) = sql_observe_layouts().map_err(map_mem)?;
    let obs_work_layout =
        layout_envelope(&[obs_base_work_layout, client_work_layout]).map_err(map_mem)?;
    let recipes = rt
        .memory
        .frames(REGION_SQL, SQL_RECIPE_FRAME_COUNT, recipe_layout)
        .map_err(map_mem)?;
    let obs_frames = rt
        .memory
        .frames(REGION_SQL, SQL_OBS_FRAME_COUNT, obs_layout)
        .map_err(map_mem)?;
    let obs_storage = effect! {
        construction;
        pool: &obs_frames,
        on_capacity: map_memory_status,
    }
    .map_err(map_mem)?;
    let obs_run_frames = prepare_sql_obs_run_frames(rt, cfg.max_connections, obs_work_layout)?;
    let panic_cfg = PreparedPanicConfig {
        slots: SQL_PANIC_SLOTS,
        bytes_per_message: Bytes::new(SQL_PANIC_MSG_BYTES),
        overflow: PanicMessageOverflow::Utf8Prefix,
    };
    let panics =
        Arc::new(PreparedPanicPool::prepare(&rt.memory, REGION_SQL, panic_cfg).map_err(map_mem)?);
    let pending_slots = usize::try_from(cfg.max_connections).unwrap_or(1).max(1);
    let pending_admission = Arc::new(
        Admission::prepare(
            &rt.memory,
            REGION_SQL,
            [ResourceCapacity {
                unit: CapacityUnit::Slots,
                work: pending_slots,
                control: 0,
            }],
        )
        .map_err(map_mem)?,
    );
    let session_pool = prepare_optional_session_pool(rt, cfg.prepared_sessions)?;
    let (row_lanes, shared_rows) =
        prepare_optional_row_pools(rt, cfg.prepared_row_lanes, cfg.prepared_rows_per_lane)?;
    let (statement_pool, batch_pool, batch_rows_pool) =
        prepare_optional_batch_pools(rt, cfg.prepared_sessions)?;
    Ok(PreparedSqlRegionBundle {
        recipes,
        obs_storage,
        obs_run_frames,
        panics,
        pending_admission,
        session_pool,
        row_lanes,
        shared_rows,
        statement_pool,
        batch_pool,
        batch_rows_pool,
    })
}

type OptionalBatchPools = (
    Option<Arc<PreparedSqlStatementPool>>,
    Option<Arc<PreparedSqlBatchPool>>,
    Option<Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<()>>>>,
);

fn prepare_optional_batch_pools(
    rt: &MandrillRuntimeInner,
    sessions: usize,
) -> BridgeResult<OptionalBatchPools> {
    if sessions == 0 {
        return Ok((None, None, None));
    }
    let stmt_count = sessions
        .checked_mul(DEFAULT_PREPARED_BATCH_STATEMENTS)
        .ok_or((MandrillStatus::InvalidConfig, "prepared statement count overflow"))?;
    let stmt_cap = PreparedSqlStatementCapacity {
        statements: stmt_count,
        sql_bytes: DEFAULT_PREPARED_STMT_SQL_BYTES,
        bindings: DEFAULT_PREPARED_STMT_BINDINGS,
        binding_bytes: DEFAULT_PREPARED_STMT_BINDING_BYTES,
    };
    let statement_pool = sql! {
        prepared_statement_pool;
        memory: rt.memory,
        region: REGION_SQL,
        capacity: stmt_cap,
    }
    .map_err(|e| (map_memory_status(e), "REGION_SQL PreparedSqlStatementPool underbudget"))?;
    let batch_cap = PreparedSqlBatchCapacity {
        batches: sessions,
        statements_per_batch: DEFAULT_PREPARED_BATCH_STATEMENTS,
    };
    let batch_pool = sql! {
        prepared_batch_pool;
        memory: rt.memory,
        region: REGION_SQL,
        capacity: batch_cap,
    }
    .map_err(|e| (map_memory_status(e), "REGION_SQL PreparedSqlBatchPool underbudget"))?;
    let rows_cap = PreparedSqlRowsCapacity {
        outputs: sessions,
        rows_per_output: DEFAULT_PREPARED_BATCH_STATEMENTS,
    };
    let batch_rows_pool: PreparedSqlRowsPool<PreparedSqlBatchItem<()>> = sql! {
        prepared_rows;
        memory: rt.memory,
        region: REGION_SQL,
        capacity: rows_cap,
    }
    .map_err(|e| (map_memory_status(e), "REGION_SQL PreparedSqlRowsPool underbudget"))?;
    Ok((
        Some(Arc::new(statement_pool)),
        Some(Arc::new(batch_pool)),
        Some(Arc::new(batch_rows_pool)),
    ))
}

fn prepare_optional_session_pool(
    rt: &MandrillRuntimeInner,
    sessions: usize,
) -> BridgeResult<Option<Arc<PreparedSqlSessionPool>>> {
    if sessions == 0 {
        return Ok(None);
    }
    let cap = PreparedSqlSessionCapacity {
        sessions,
        frames_per_session: DEFAULT_SESSION_FRAMES,
    };
    let pool = sql! {
        prepared_session_pool;
        memory: rt.memory,
        region: REGION_SQL,
        capacity: cap,
    }
    .map_err(|e| (map_memory_status(e), "REGION_SQL PreparedSqlSessionPool underbudget"))?;
    Ok(Some(Arc::new(pool)))
}

const fn map_native_rows_err(err: &PreparedNativeRowsError) -> (MandrillStatus, &'static str) {
    match err {
        PreparedNativeRowsError::Region(mem) => {
            (map_memory_status(*mem), "REGION_SQL native rows region underbudget")
        }
        PreparedNativeRowsError::Rows(row_err) => match row_err {
            effect_sql::sqlx::PreparedTursoRowMemoryError::NoSlot => {
                (MandrillStatus::NoSlot, "SQL prepared rows pool no slot")
            }
            effect_sql::sqlx::PreparedTursoRowMemoryError::Capacity
            | effect_sql::sqlx::PreparedTursoRowMemoryError::Allocation => (
                MandrillStatus::MemoryUnderbudget,
                "REGION_SQL native rows allocation underbudget",
            ),
            effect_sql::sqlx::PreparedTursoRowMemoryError::ArithmeticOverflow => (
                MandrillStatus::InvalidConfig,
                "SQL prepared rows capacity overflow",
            ),
        },
    }
}

type OptionalRowPools = (
    Option<Arc<PreparedSqlRowLanes>>,
    Option<Arc<PreparedTursoRowsPool>>,
);

fn prepare_optional_row_pools(
    rt: &MandrillRuntimeInner,
    lanes: usize,
    rows_per_lane: usize,
) -> BridgeResult<OptionalRowPools> {
    if lanes == 0 && rows_per_lane == 0 {
        return Ok((None, None));
    }
    let row_count = if rows_per_lane == 0 { 16 } else { rows_per_lane };
    let cap = PreparedTursoRowsCapacity {
        rows: row_count,
        max_columns: DEFAULT_ROW_MAX_COLUMNS,
        bytes_per_row: DEFAULT_ROW_BYTES_PER_ROW,
        column_name_bytes: DEFAULT_ROW_COL_NAME_BYTES,
        column_type_bytes: DEFAULT_ROW_COL_TYPE_BYTES,
    };
    if lanes > 0 {
        let prepared = sql! {
            prepared_native_rows;
            memory: rt.memory,
            region: REGION_SQL,
            capacity: cap,
            lanes: lanes,
        }
        .map_err(|e| map_native_rows_err(&e))?;
        Ok((Some(Arc::new(prepared)), None))
    } else {
        let shared = sql! {
            prepared_native_rows;
            memory: rt.memory,
            region: REGION_SQL,
            capacity: cap,
        }
        .map_err(|e| map_native_rows_err(&e))?;
        Ok((None, Some(Arc::new(shared))))
    }
}

/// Assemble a configured `effect_sql::SqlClient` strictly via `sql! { client; ... }`
/// wired with regional `recipes`, `session_pool`, `row_lanes`/`rows_pool`,
/// `pending_checkout_admission`, and `prepared_panic_diagnostics`.
pub fn assemble_sql_client(
    pool: TursoPool,
    bundle: PreparedSqlRegionBundle,
) -> Result<AssembledSqlClient, MandrillStatus> {
    SqlClient::validate_native_memory(None).map_err(|_| MandrillStatus::InvalidConfig)?;
    let PreparedSqlRegionBundle {
        recipes,
        obs_storage,
        obs_run_frames,
        panics,
        pending_admission,
        session_pool,
        row_lanes,
        shared_rows,
        statement_pool,
        batch_pool,
        batch_rows_pool,
    } = bundle;
    let client = {
        let built = match (session_pool, row_lanes) {
            (Some(sessions), Some(lanes)) => sql! {
                client;
                pool: pool,
                recipes: recipes,
                row_lanes: lanes,
                pending_checkout_admission: pending_admission,
                session_pool: sessions,
            },
            (Some(sessions), None) => sql! {
                client;
                pool: pool,
                recipes: recipes,
                pending_checkout_admission: pending_admission,
                session_pool: sessions,
            },
            (None, Some(lanes)) => sql! {
                client;
                pool: pool,
                recipes: recipes,
                row_lanes: lanes,
                pending_checkout_admission: pending_admission,
            },
            (None, None) => sql! {
                client;
                pool: pool,
                recipes: recipes,
                pending_checkout_admission: pending_admission,
            },
        }
        .map_err(map_memory_status)?;
        match shared_rows {
            Some(rows) => built.with_rows_pool(rows),
            None => built,
        }
        .with_prepared_panic_diagnostics(panics)
    };
    Ok(AssembledSqlClient {
        client,
        obs_storage,
        obs_run_frames,
        statement_pool,
        batch_pool,
        batch_rows_pool,
    })
}

/// Build a lazy `Effect` connecting a Turso pool using validated connect and pool options.
pub fn connect_turso_pool_effect(
    pool_options: TursoPoolOptions,
    connect_options: TursoConnectOptions,
) -> Effect<TursoPool, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            pool_options
                .connect_with(connect_options)
                .await
                .map_err(|e| crate::sql::map_sql_error(&SqlError::Provider(e)))
        },
        on_error: core::convert::identity,
    }
}
