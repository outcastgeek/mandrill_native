//! Compile-time Turso migration and `SQLx` query verification engine.
//!
//! Parses little-endian framed migration catalogs and optional SQL queries from Mojo
//! `comptime`, delegates authoritative catalog/reversibility/query verification to
//! real `effect_sql::verifier::SqlVerifier`, and caches migrated `:memory:` `TursoPool`
//! instances solely to extract `DescribeMeta` (`param_count`, `col_count`, `non_null_mask_lo`)
//! for `mandrill_comptime_turso_verify_v1`.

use effect::memory::MetadataLock;
use effect_sql::sqlx::migrate::{Migration, MigrationType};
use effect_sql::sqlx::{AssertSqlSafe, Either, Executor, SqlSafeStr};
use effect_sql::{
    MaintenanceGuard, MaintenanceProvider, MigrationCatalog, MigrationStep, NativeFuture, Rollback,
    SQLX_JOURNAL, SqlError, SqlKernel, SqlVerificationQuery, SqlVerifier,
};
use sqlx_turso::{TursoConnectOptions, TursoPool, TursoPoolOptions};
use std::borrow::Cow;
use std::collections::HashMap;
use std::collections::hash_map::Entry;
use std::error::Error as _;
use std::future::Future;
use std::sync::{Arc, OnceLock};

/// Flag bit 0: prove every trailing reversible migration round-trips (`plan_down` -> `down` -> `up`).
pub const TURSO_FLAG_VERIFY_REVERSIBILITY: u32 = 1 << 0;
/// Flag bit 1: verify `expected_params` strictly matches Turso `describe().parameters`.
pub const TURSO_FLAG_CHECK_EXPECTED_PARAMS: u32 = 1 << 1;
/// Mask of all recognized verification flag bits.
const KNOWN_FLAGS_MASK: u32 = TURSO_FLAG_VERIFY_REVERSIBILITY | TURSO_FLAG_CHECK_EXPECTED_PARAMS;

/// Byte offset of `mig_count` inside the request frame header (`flags: u32`, `expected_params: u32`).
const MIGRATION_SECTION_START: usize = 8;

/// Metadata returned by `sqlx::Executor::describe` and written to `out_meta[0..3]`.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct DescribeMeta {
    /// Number of bound parameters reported by Turso `describe()`.
    pub param_count: u64,
    /// Number of result columns reported by Turso `describe()`.
    pub col_count: u64,
    /// Bitmask over columns `0..64` where Turso reported `nullable == Some(false)`.
    pub non_null_mask_lo: u64,
}

/// Decoded migration entry from the little-endian request frame.
struct MigrationInput {
    version: i64,
    reversible: bool,
    no_tx: bool,
    description: String,
    up_sql: String,
    down_sql: String,
}

/// Decoded verification request ready to execute on the shared Tokio runtime.
struct VerifyRequest {
    verify_reversibility: bool,
    check_expected_params: bool,
    expected_params: u32,
    migration_section_bytes: Vec<u8>,
    migrations: Vec<MigrationInput>,
    query_sql: Option<String>,
}

/// Checked little-endian byte reader (zero unchecked slicing).
struct ByteReader<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> ByteReader<'a> {
    const fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }

    const fn position(&self) -> usize {
        self.pos
    }

    const fn remaining(&self) -> usize {
        self.bytes.len().saturating_sub(self.pos)
    }

    fn read_exact(&mut self, len: usize, label: &str) -> Result<&'a [u8], String> {
        let end = self
            .pos
            .checked_add(len)
            .ok_or_else(|| format!("request frame length overflow while reading {label}"))?;
        let slice = self.bytes.get(self.pos..end).ok_or_else(|| {
            format!(
                "truncated request frame while reading {label} (need {len} bytes, {} remaining)",
                self.remaining()
            )
        })?;
        self.pos = end;
        Ok(slice)
    }

    fn read_u8(&mut self, label: &str) -> Result<u8, String> {
        self.read_exact(1, label)?
            .first()
            .copied()
            .ok_or_else(|| format!("missing byte for {label}"))
    }

    fn read_u16_le(&mut self, label: &str) -> Result<u16, String> {
        let raw = self.read_exact(2, label)?;
        let arr: [u8; 2] = raw
            .try_into()
            .map_err(|_| format!("invalid u16 slice for {label}"))?;
        Ok(u16::from_le_bytes(arr))
    }

    fn read_u32_le(&mut self, label: &str) -> Result<u32, String> {
        let raw = self.read_exact(4, label)?;
        let arr: [u8; 4] = raw
            .try_into()
            .map_err(|_| format!("invalid u32 slice for {label}"))?;
        Ok(u32::from_le_bytes(arr))
    }

    fn read_i64_le(&mut self, label: &str) -> Result<i64, String> {
        let raw = self.read_exact(8, label)?;
        let arr: [u8; 8] = raw
            .try_into()
            .map_err(|_| format!("invalid i64 slice for {label}"))?;
        Ok(i64::from_le_bytes(arr))
    }

    fn read_utf8(&mut self, len: u32, label: &str) -> Result<String, String> {
        let byte_len = usize::try_from(len)
            .map_err(|_| format!("length ({len}) for {label} overflows usize"))?;
        let raw = self.read_exact(byte_len, label)?;
        let text = core::str::from_utf8(raw)
            .map_err(|err| format!("invalid UTF-8 in {label}: {err}"))?;
        Ok(text.to_owned())
    }
}

/// Exclusive maintenance guard for an unshared ephemeral `:memory:` describe-cache pool.
struct EphemeralDescribeGuard;

impl MaintenanceGuard for EphemeralDescribeGuard {
    fn release(self: Box<Self>) -> NativeFuture<'static, ()> {
        Box::pin(async { Ok(()) })
    }
}

/// Exclusive maintenance provider for populating the `:memory:` describe-cache pool
/// strictly after `effect_sql::SqlVerifier` has verified the catalog.
struct EphemeralDescribeMaintenance;

impl MaintenanceProvider for EphemeralDescribeMaintenance {
    fn acquire(&self, _kernel: SqlKernel) -> NativeFuture<'static, Box<dyn MaintenanceGuard>> {
        Box::pin(async {
            let guard: Box<dyn MaintenanceGuard> = Box::new(EphemeralDescribeGuard);
            Ok(guard)
        })
    }
}

/// Shared multi-threaded Tokio runtime driving ephemeral `:memory:` Turso verification.
fn shared_runtime() -> Result<&'static tokio::runtime::Runtime, String> {
    static RUNTIME: OnceLock<Result<tokio::runtime::Runtime, String>> = OnceLock::new();
    let initialized = RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_time()
            .build()
            .map_err(|err| format!("failed to initialize host Tokio runtime: {err}"))
    });
    initialized.as_ref().map_err(String::clone)
}

/// Execute an async verification future on the shared runtime safely even if invoked from
/// within an existing Tokio runtime context.
fn block_on_shared<F, T>(future: F) -> Result<T, String>
where
    F: Future<Output = T> + Send,
    T: Send,
{
    let rt = shared_runtime()?;
    if tokio::runtime::Handle::try_current().is_ok() {
        std::thread::scope(|scope| {
            scope
                .spawn(|| rt.block_on(future))
                .join()
                .map_err(|_| String::from("Turso verification worker thread panicked"))
        })
    } else {
        Ok(rt.block_on(future))
    }
}

/// Host-process cache of `SqlVerifier`-verified `:memory:` `TursoPool` instances keyed by
/// `[verify_reversibility_u8] || exact_migration_section_bytes`.
type PoolCache = MetadataLock<HashMap<Vec<u8>, Arc<TursoPool>>>;

fn pool_cache() -> &'static PoolCache {
    static CACHE: OnceLock<PoolCache> = OnceLock::new();
    CACHE.get_or_init(|| MetadataLock::new(HashMap::new()))
}

fn build_cache_key(verify_reversibility: bool, migration_section_bytes: &[u8]) -> Vec<u8> {
    let mut key = Vec::with_capacity(migration_section_bytes.len().saturating_add(1));
    key.push(u8::from(verify_reversibility));
    key.extend_from_slice(migration_section_bytes);
    key
}

fn lookup_cached_pool(
    verify_reversibility: bool,
    migration_section_bytes: &[u8],
) -> Option<Arc<TursoPool>> {
    let rev_key = build_cache_key(true, migration_section_bytes);
    let plain_key = (!verify_reversibility).then(|| build_cache_key(false, migration_section_bytes));
    pool_cache().with(|guard| {
        guard
            .get(&rev_key)
            .or_else(|| plain_key.as_deref().and_then(|key| guard.get(key)))
            .map(Arc::clone)
    })
}

fn store_cached_pool(key: Vec<u8>, pool: Arc<TursoPool>) -> Arc<TursoPool> {
    let existing = pool_cache().with(|guard| match guard.entry(key) {
        Entry::Occupied(entry) => Some(Arc::clone(entry.get())),
        Entry::Vacant(entry) => {
            entry.insert(Arc::clone(&pool));
            None
        }
    });
    existing.unwrap_or(pool)
}

/// Format an `effect_sql::SqlError` preserving underlying native Turso diagnostics,
/// migration phase, and version for build-time compiler output.
fn format_sql_error(err: &SqlError) -> String {
    match err {
        SqlError::Configuration(msg) => format!("configuration error: {msg}"),
        SqlError::Identifier(msg) => format!("invalid SQL identifier: {msg}"),
        SqlError::Binding(source) => format!("binding error: {source}"),
        SqlError::Provider(source) => source.to_string(),
        SqlError::CommitOutcomeUnknown(source) => format!("commit outcome unknown: {source}"),
        SqlError::RowAbsent => String::from("required SQL row is absent"),
        SqlError::Decode(row_err) => row_err.source().map_or_else(
            || row_err.to_string(),
            |src| format!("{row_err}: {src}"),
        ),
        SqlError::Memory(mem) => format!("memory error: {mem:?}"),
        SqlError::PreparedRow(pr) => format!("prepared row error: {pr:?}"),
        SqlError::RowLimit { limit } => format!("row limit ({limit}) exceeded"),
        SqlError::PreparedStatement(ps) => format!("prepared statement error: {ps:?}"),
        SqlError::InactiveSession => String::from("inactive SQL session"),
        SqlError::Cleanup { primary, cleanup } => primary.as_deref().map_or_else(
            || format!("cleanup error: {}", format_sql_error(cleanup)),
            |prim| {
                format!(
                    "{} (cleanup: {})",
                    format_sql_error(prim),
                    format_sql_error(cleanup)
                )
            },
        ),
        SqlError::Migration {
            phase,
            version,
            uncertain,
            source,
        } => {
            let suffix = if *uncertain {
                " (outcome uncertain)"
            } else {
                ""
            };
            version.map_or_else(
                || format!("migration ({phase:?}{suffix}): {}", format_sql_error(source)),
                |ver| {
                    format!(
                        "migration v{ver} ({phase:?}{suffix}): {}",
                        format_sql_error(source)
                    )
                },
            )
        }
        SqlError::MaintenanceRequired => String::from("exclusive maintenance authority required"),
        SqlError::ReplicaNotAuthoritative => String::from("replica lacks authoritative write access"),
        SqlError::NativeInvocation(exit) => format!("native SQL invocation failed: {exit:?}"),
        SqlError::Consumed => String::from("SQL payload already consumed"),
    }
}

/// Parse one migration entry from `reader`.
fn parse_migration_entry(reader: &mut ByteReader<'_>, index: u32) -> Result<MigrationInput, String> {
    let version = reader.read_i64_le("migration.version")?;
    let reversible_byte = reader.read_u8("migration.reversible")?;
    let reversible = match reversible_byte {
        0 => false,
        1 => true,
        other => {
            return Err(format!(
                "migration[{index}] (v{version}) has invalid reversible flag {other} (expected 0 or 1)"
            ));
        }
    };
    let no_tx_byte = reader.read_u8("migration.no_tx")?;
    let no_tx = match no_tx_byte {
        0 => false,
        1 => true,
        other => {
            return Err(format!(
                "migration[{index}] (v{version}) has invalid no_tx flag {other} (expected 0 or 1)"
            ));
        }
    };
    let reserved = reader.read_u16_le("migration.reserved")?;
    if reserved != 0 {
        return Err(format!(
            "migration[{index}] (v{version}) has non-zero reserved field {reserved}"
        ));
    }
    let desc_len = reader.read_u32_le("migration.desc_len")?;
    let up_len = reader.read_u32_le("migration.up_len")?;
    let down_len = reader.read_u32_le("migration.down_len")?;
    let description = reader.read_utf8(desc_len, "migration.desc_bytes")?;
    let up_sql = reader.read_utf8(up_len, "migration.up_bytes")?;
    let down_sql = reader.read_utf8(down_len, "migration.down_bytes")?;

    if !reversible && !down_sql.is_empty() {
        return Err(format!(
            "migration v{version} is marked irreversible (reversible=0) but supplied non-empty down_sql"
        ));
    }
    if reversible && down_sql.trim().is_empty() {
        return Err(format!(
            "migration v{version} is marked reversible (reversible=1) but supplied empty down_sql"
        ));
    }

    Ok(MigrationInput {
        version,
        reversible,
        no_tx,
        description,
        up_sql,
        down_sql,
    })
}

/// Decode the complete little-endian verification request frame.
fn parse_verify_request(req_bytes: &[u8]) -> Result<VerifyRequest, String> {
    let mut reader = ByteReader::new(req_bytes);
    let flags = reader.read_u32_le("header.flags")?;
    if (flags & !KNOWN_FLAGS_MASK) != 0 {
        return Err(format!("unknown verification flags: 0x{flags:x}"));
    }
    let expected_params = reader.read_u32_le("header.expected_params")?;
    let mig_count = reader.read_u32_le("header.mig_count")?;
    let mig_count_usize = usize::try_from(mig_count)
        .map_err(|_| format!("mig_count ({mig_count}) overflows usize"))?;

    let mut migrations = Vec::new();
    migrations
        .try_reserve_exact(mig_count_usize)
        .map_err(|_| format!("unable to allocate migration list of length {mig_count}"))?;

    for idx in 0..mig_count {
        migrations.push(parse_migration_entry(&mut reader, idx)?);
    }
    let mig_section_end = reader.position();
    let migration_section_bytes = req_bytes
        .get(MIGRATION_SECTION_START..mig_section_end)
        .ok_or_else(|| String::from("internal framing error extracting migration section bytes"))?
        .to_vec();

    let query_len = reader.read_u32_le("query.query_len")?;
    let query_sql = if query_len == 0 {
        None
    } else {
        Some(reader.read_utf8(query_len, "query.query_bytes")?)
    };

    if reader.remaining() != 0 {
        return Err(format!(
            "request frame contains {} trailing unread byte(s)",
            reader.remaining()
        ));
    }

    Ok(VerifyRequest {
        verify_reversibility: (flags & TURSO_FLAG_VERIFY_REVERSIBILITY) != 0,
        check_expected_params: (flags & TURSO_FLAG_CHECK_EXPECTED_PARAMS) != 0,
        expected_params,
        migration_section_bytes,
        migrations,
        query_sql,
    })
}

/// Build an ordered `effect_sql::MigrationCatalog` after checking strict version monotonicity.
fn build_migration_catalog(migrations: &[MigrationInput]) -> Result<MigrationCatalog, String> {
    let mut prev_version: Option<i64> = None;
    let mut steps = Vec::with_capacity(migrations.len());

    for entry in migrations {
        if let Some(prev) = prev_version
            && entry.version <= prev
        {
            return Err(format!(
                "migration versions must be strictly increasing (v{} follows v{prev})",
                entry.version
            ));
        }
        prev_version = Some(entry.version);

        let rollback = if entry.reversible {
            Rollback::Reversible(Migration::new(
                entry.version,
                Cow::Owned(entry.description.clone()),
                MigrationType::ReversibleDown,
                AssertSqlSafe(entry.down_sql.clone()).into_sql_str(),
                entry.no_tx,
            ))
        } else {
            Rollback::Irreversible
        };
        let up_type = if entry.reversible {
            MigrationType::ReversibleUp
        } else {
            MigrationType::Simple
        };
        let up = Migration::new(
            entry.version,
            Cow::Owned(entry.description.clone()),
            up_type,
            AssertSqlSafe(entry.up_sql.clone()).into_sql_str(),
            entry.no_tx,
        );
        steps.push(MigrationStep::new(up, rollback));
    }

    MigrationCatalog::new(SQLX_JOURNAL, steps).map_err(|err| format_sql_error(&err))
}

/// Populate a cached `:memory:` `TursoPool` with an already `SqlVerifier`-verified catalog
/// for `DescribeMeta` column/nullability extraction.
async fn open_verified_describe_pool(catalog: MigrationCatalog) -> Result<Arc<TursoPool>, String> {
    let options = TursoConnectOptions::new()
        .in_memory(true)
        .pragma("foreign_keys", Some(String::from("ON")));
    let pool = TursoPoolOptions::new()
        .max_connections(1)
        .connect_with(options)
        .await
        .map_err(|err| format!("failed to open ephemeral :memory: Turso pool: {err}"))?;

    let kernel = SqlKernel::new(pool.clone());
    let migrator = effect_sql::sql! {
        migrator;
        kernel: kernel,
        catalog: catalog,
    }
    .map_err(|err| format_sql_error(&err))?
    .with_maintenance(Arc::new(EphemeralDescribeMaintenance));

    effect_sql::sql! {
        migrate_initialize;
        migrator: migrator,
    }
    .await
    .map_err(|err| format_sql_error(&err))?;
    let _ = effect_sql::sql! {
        migrate_up;
        migrator: migrator,
    }
    .await
    .map_err(|err| format_sql_error(&err))?;

    Ok(Arc::new(pool))
}

/// Run real `sqlx::Executor::describe` against the cached `SqlVerifier`-verified `:memory:` pool.
async fn describe_query_on_pool(
    pool: &TursoPool,
    query_sql: &str,
    check_expected_params: bool,
    expected_params: u32,
) -> Result<DescribeMeta, String> {
    if query_sql.trim().is_empty() {
        return Err(String::from("query SQL must not be empty or whitespace-only"));
    }

    let mut conn = pool
        .acquire()
        .await
        .map_err(|err| format!("failed to acquire Turso connection: {err}"))?;
    let safe_sql = AssertSqlSafe(query_sql.to_owned()).into_sql_str();
    let described = (&mut *conn)
        .describe(safe_sql)
        .await
        .map_err(|err| format!("SQL describe failed: {err}"))?;

    let param_count = match &described.parameters {
        Some(Either::Left(types)) => types.len(),
        Some(Either::Right(count)) => *count,
        None => 0,
    };

    if check_expected_params {
        let expected = usize::try_from(expected_params)
            .map_err(|_| format!("expected_params ({expected_params}) overflows usize"))?;
        if param_count != expected {
            return Err(format!(
                "parameter count mismatch: expected {expected}, Turso described {param_count}"
            ));
        }
    }

    let col_count = described.columns.len();
    let mut non_null_mask_lo = 0_u64;
    for (idx, nullable) in described.nullable.iter().take(64).enumerate() {
        if *nullable == Some(false) {
            non_null_mask_lo |= 1_u64 << idx;
        }
    }

    let param_count_u64 = u64::try_from(param_count)
        .map_err(|_| format!("described param_count ({param_count}) overflows u64"))?;
    let col_count_u64 = u64::try_from(col_count)
        .map_err(|_| format!("described col_count ({col_count}) overflows u64"))?;

    Ok(DescribeMeta {
        param_count: param_count_u64,
        col_count: col_count_u64,
        non_null_mask_lo,
    })
}

/// Format an error returned by `SqlVerifier::verify_catalog_and_queries`, preserving the
/// `"SQL describe failed: ..."` diagnostic prefix when query verification fails.
fn format_verifier_error(err: &SqlError, has_query: bool) -> String {
    if let SqlError::Provider(source) = err
        && has_query
    {
        format!("SQL describe failed: {source}")
    } else {
        format_sql_error(err)
    }
}

/// Async orchestrator: delegate catalog + reversibility + query verification to
/// `effect_sql::verifier::SqlVerifier` on cache miss, and extract `DescribeMeta`.
async fn run_verify_async(req: &VerifyRequest) -> Result<DescribeMeta, String> {
    if let Some(cached) = lookup_cached_pool(req.verify_reversibility, &req.migration_section_bytes)
    {
        let Some(sql) = req.query_sql.as_deref() else {
            return Ok(DescribeMeta::default());
        };
        return describe_query_on_pool(&cached, sql, req.check_expected_params, req.expected_params)
            .await;
    }

    let catalog = build_migration_catalog(&req.migrations)?;
    let queries: Vec<SqlVerificationQuery> = if let Some(sql) = req.query_sql.as_deref() {
        let expected = if req.check_expected_params {
            Some(
                usize::try_from(req.expected_params)
                    .map_err(|_| format!("expected_params ({}) overflows usize", req.expected_params))?,
            )
        } else {
            None
        };
        vec![SqlVerificationQuery::owned(
            String::from("comptime_query"),
            sql.to_owned(),
            expected,
        )]
    } else {
        Vec::new()
    };

    let _report = SqlVerifier::verify_catalog_and_queries(
        catalog.clone(),
        &queries,
        req.verify_reversibility,
    )
    .await
    .map_err(|err| format_verifier_error(&err, !queries.is_empty()))?;

    let Some(sql) = req.query_sql.as_deref() else {
        return Ok(DescribeMeta::default());
    };
    let key = build_cache_key(req.verify_reversibility, &req.migration_section_bytes);
    let pool = store_cached_pool(key, open_verified_describe_pool(catalog).await?);
    describe_query_on_pool(&pool, sql, req.check_expected_params, req.expected_params).await
}

/// Verify a framed Turso migration + optional SQL query request end-to-end.
pub fn verify_turso_bytes(req_bytes: &[u8]) -> Result<DescribeMeta, String> {
    let result = parse_verify_request(req_bytes)
        .and_then(|req| block_on_shared(run_verify_async(&req))?);
    result.map_err(|detail| format!("Turso migration/SQL verification failed: {detail}"))
}
