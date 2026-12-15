//! Bridge over untouched `effect_sql::SqlMigrator`.
//!
//! Covers `_sqlx_migrations`, checksums, up/down, dirty inspection, and explicit recovery,
//! driven through `SqlMigrator::*_effect` on the client's regional `RunFrames` and
//! `EffectConstruction` recipe storage.

use crate::abi::{
    DIRTY_MIGRATION_CHECKSUM_BUF_LEN, DIRTY_MIGRATION_NAME_BUF_LEN, SQL_MIGRATION_DIR_DOWN,
    SQL_MIGRATION_DIR_UP, SQL_RECOVERY_STEP_APPLIED, SQL_RECOVERY_STEP_NOT_APPLIED,
    SqlDirtyMigrationInfo, SqlErrorMeta, SqlMigrationEntry, SqlStatus,
};
use crate::client::{SqlBridgeInner, SqlEffectEnv};
use core::mem::MaybeUninit;
use core::sync::atomic::AtomicBool;
use effect::memory::{Bytes, MemoryError};
use effect::{Effect, EffectConstruction, effect, effect_fail, effect_from_result, effect_sync};
use effect_sql::sqlx::migrate::{Migration, MigrationType};
use effect_sql::sqlx::{AssertSqlSafe, SqlSafeStr};
use effect_sql::{
    DirtyMigration, DownPlan, MigrationCatalog, MigrationDirection, MigrationStep,
    PreparedSqlOperationDemand, PreparedSqlRecipeDemand, RecoveryDecision, Rollback, SQLX_JOURNAL,
    SqlError, SqlMigrator, SqlTransaction, sql,
};
use std::alloc::Layout;
use std::borrow::Cow;
use std::sync::Arc;

/// Owned handle wrapping untouched `effect_sql::SqlMigrator`.
pub struct SqlMigratorHandle {
    /// Underlying `effect_sql::SqlMigrator` instance.
    pub migrator: SqlMigrator,
    /// Shared SQL bridge inner state retaining regional pools and `RunFrames`.
    pub client: Arc<SqlBridgeInner>,
}

/// Decode one C-ABI `SqlMigrationEntry` into a validated `MigrationStep`.
///
/// # Safety
/// Caller guarantees `entry.name`, `entry.up_sql`, and `entry.down_sql` slices remain
/// readable for the duration of this call.
unsafe fn parse_migration_entry(entry: &SqlMigrationEntry) -> Result<MigrationStep, SqlErrorMeta> {
    let invalid = || SqlErrorMeta {
        status: SqlStatus::Invalid,
        migration_phase: 0,
        outcome_uncertain: 0,
        migration_version: Some(entry.version),
    };
    // SAFETY: caller guarantees slices are readable for the duration of `parse_migration_entry`.
    let name_bytes = unsafe { entry.name.as_bytes() }.ok_or_else(invalid)?;
    let name_str = core::str::from_utf8(name_bytes)
        .map_err(|_| invalid())?
        .to_owned();
    // SAFETY: caller guarantees slices are readable for the duration of `parse_migration_entry`.
    let up_bytes = unsafe { entry.up_sql.as_bytes() }.ok_or_else(invalid)?;
    let up_str = core::str::from_utf8(up_bytes)
        .map_err(|_| invalid())?
        .to_owned();
    // SAFETY: caller guarantees slices are readable for the duration of `parse_migration_entry`.
    let down_bytes = unsafe { entry.down_sql.as_bytes() }.ok_or_else(invalid)?;
    let down_str = core::str::from_utf8(down_bytes)
        .map_err(|_| invalid())?
        .to_owned();

    let no_tx = entry.no_tx != 0;
    let rollback = if down_str.is_empty() {
        Rollback::Irreversible
    } else {
        Rollback::Reversible(Migration::new(
            entry.version,
            Cow::Owned(name_str.clone()),
            MigrationType::ReversibleDown,
            AssertSqlSafe(down_str).into_sql_str(),
            no_tx,
        ))
    };
    let up_type = if matches!(rollback, Rollback::Reversible(_)) {
        MigrationType::ReversibleUp
    } else {
        MigrationType::Simple
    };
    let up = Migration::new(
        entry.version,
        Cow::Owned(name_str),
        up_type,
        AssertSqlSafe(up_str).into_sql_str(),
        no_tx,
    );
    Ok(MigrationStep::new(up, rollback))
}

impl SqlMigratorHandle {
    /// Validate journal name and migration entries via untouched `MigrationCatalog::new`
    /// and construct `SqlMigrator::new` (rejecting synced replicas with `ReplicaNotAuthoritative`).
    ///
    /// # Errors
    /// Returns `SqlErrorMeta` preserving `ReplicaNotAuthoritative`, validation phases, or invalid UTF-8.
    pub fn create(
        client: Arc<SqlBridgeInner>,
        journal: &str,
        entries: &[SqlMigrationEntry],
    ) -> Result<Self, SqlErrorMeta> {
        let journal_name = if journal.is_empty() {
            SQLX_JOURNAL.to_owned()
        } else {
            journal.to_owned()
        };

        let mut steps = Vec::new();
        steps
            .try_reserve_exact(entries.len())
            .map_err(|_| SqlErrorMeta {
                status: SqlStatus::from_memory(MemoryError::CollectionReservationFailed),
                migration_phase: 0,
                outcome_uncertain: 0,
                migration_version: None,
            })?;
        for entry in entries {
            // SAFETY: caller guarantees entry slices are readable for the duration of `create`.
            steps.push(unsafe { parse_migration_entry(entry) }?);
        }

        let catalog = MigrationCatalog::new(journal_name, steps)
            .map_err(|err| SqlStatus::classify_sql_error(&err))?;
        let kernel = client.client.kernel().clone();
        let migrator = sql! {
            migrator;
            kernel: kernel,
            catalog: catalog,
        }
        .map_err(|err| SqlStatus::classify_sql_error(&err))?;

        Ok(Self { migrator, client })
    }

    /// Run `SqlMigrator::up_effect()` on regional `RunFrames` and return applied migration count.
    ///
    /// # Errors
    /// Propagates untouched `SqlError`.
    #[allow(clippy::result_large_err)]
    pub async fn up(&self) -> Result<usize, SqlError> {
        run_migrator_up(&self.client, &self.migrator).await
    }

    /// Preflight `plan_down_effect(count)` and execute `down_effect(plan)` on regional `RunFrames`.
    ///
    /// # Errors
    /// Propagates untouched `SqlError`.
    #[allow(clippy::result_large_err)]
    pub async fn down(&self, count: usize) -> Result<usize, SqlError> {
        run_migrator_down(&self.client, &self.migrator, count).await
    }

    /// Inspect dirty migration marker via `SqlMigrator::inspect_dirty_effect()` on regional `RunFrames`.
    ///
    /// # Errors
    /// Propagates untouched `SqlError`.
    #[allow(clippy::result_large_err)]
    pub async fn inspect_dirty(&self) -> Result<SqlDirtyMigrationInfo, SqlError> {
        run_migrator_inspect_dirty(&self.client, &self.migrator).await
    }

    /// Resolve a dirty migration via `SqlMigrator::recover_effect()` on regional `RunFrames`
    /// using an explicit operator decision code (`1` = `Applied`, `2` = `NotApplied`).
    ///
    /// # Errors
    /// Returns `SqlError::Configuration` on invalid decision code, or untouched `SqlError`.
    #[allow(clippy::result_large_err)]
    pub async fn recover(&self, decision_code: u8) -> Result<(), SqlError> {
        run_migrator_recover(&self.client, &self.migrator, decision_code).await
    }
}

/// Shared recovery assessment callback builder used by both `migrator_recover_effect` and
/// upfront zero-allocation `SqlMigrator::recover_effect_demand`.
fn build_recover_assess(
    state: Option<(EffectConstruction<SqlEffectEnv, SqlError>, bool)>,
) -> impl Fn(DirtyMigration, SqlTransaction) -> Effect<RecoveryDecision, SqlError, SqlEffectEnv>
+ Send
+ Sync
+ 'static {
    move |_dirty: DirtyMigration, _tx: SqlTransaction| {
        if let Some((storage, applied)) = &state {
            let decision = if *applied {
                RecoveryDecision::StepApplied
            } else {
                RecoveryDecision::StepNotApplied
            };
            effect_sync! {
                once;
                storage: storage,
                body: move || decision,
            }
        } else {
            effect_fail! {
                error: SqlError::Memory(MemoryError::MissingRuntimeStorage),
            }
        }
    }
}

/// Extract exact Stage 3C `SqlMigrator::recover_effect_demand` for the concrete closure type `F`.
fn recover_demand_for<F>(_assess: &F) -> Result<PreparedSqlOperationDemand, MemoryError>
where
    F: Fn(DirtyMigration, SqlTransaction) -> Effect<RecoveryDecision, SqlError, SqlEffectEnv>
        + Send
        + Sync
        + 'static,
{
    SqlMigrator::recover_effect_demand::<F, SqlEffectEnv>()
}

/// Exact upfront work-frame and recipe-frame demand across all bridge `SqlMigrator` operations
/// (ZERO probing, ZERO heap allocations).
///
/// # Errors
/// Propagates `MemoryError` if any combined layout overflows.
pub(crate) fn migrator_operations_demand() -> Result<PreparedSqlOperationDemand, MemoryError> {
    let assess = build_recover_assess(None);
    let mut demand = SqlMigrator::up_effect_demand::<SqlEffectEnv>()
        .union(SqlMigrator::plan_down_effect_demand::<SqlEffectEnv>())?
        .union(SqlMigrator::down_effect_demand::<SqlEffectEnv>()?)?
        .union(SqlMigrator::inspect_dirty_effect_demand::<SqlEffectEnv>())?
        .union(recover_demand_for(&assess)?)?;

    // Include exact recipe layouts for bridge `storage:` combinators wrapping `SqlMigrator`:
    // - `migrator_down_effect` `effect! { bind; storage, ... }`
    // - `migrator_inspect_dirty_effect` `effect! { bind; storage, ... }` + `effect_from_result!`
    // - `migrator_recover_effect` `effect_sync!` / `effect_fail!`
    let down_bind_layout = Layout::new::<(
        Effect<DownPlan, SqlError, SqlEffectEnv>,
        (SqlMigrator, EffectConstruction<SqlEffectEnv, SqlError>),
        fn(MemoryError) -> SqlError,
    )>();
    let inspect_bind_layout = Layout::new::<(
        Effect<Option<DirtyMigration>, SqlError, SqlEffectEnv>,
        EffectConstruction<SqlEffectEnv, SqlError>,
        fn(MemoryError) -> SqlError,
    )>();
    let inspect_result_layout = Layout::new::<(
        (
            AtomicBool,
            MaybeUninit<Result<SqlDirtyMigrationInfo, SqlError>>,
        ),
        fn(MemoryError) -> SqlError,
    )>();
    let recover_sync_layout = Layout::new::<RecoveryDecision>();
    let recover_fail_layout = Layout::new::<((), fn(MemoryError) -> SqlError)>();

    demand.recipe = demand
        .recipe
        .union(PreparedSqlRecipeDemand::new(4, down_bind_layout))?
        .union(PreparedSqlRecipeDemand::new(3, inspect_bind_layout))?
        .union(PreparedSqlRecipeDemand::new(3, inspect_result_layout))?
        .union(PreparedSqlRecipeDemand::new(3, recover_sync_layout))?
        .union(PreparedSqlRecipeDemand::new(1, recover_fail_layout))?;
    Ok(demand)
}

/// Construct the lazy `Effect` for `SqlMigrator::up_effect()`.
pub fn migrator_up_effect(
    migrator: &SqlMigrator,
    storage: &EffectConstruction<SqlEffectEnv, SqlError>,
) -> Effect<usize, SqlError, SqlEffectEnv> {
    migrator.up_effect(storage)
}

/// Construct ONE composed lazy `Effect` binding `plan_down_effect(count)` directly into
/// `down_effect(plan)` via `effect! { bind; storage: ..., ... }` (single interpreter execution).
pub fn migrator_down_effect(
    migrator: &SqlMigrator,
    storage: &EffectConstruction<SqlEffectEnv, SqlError>,
    count: usize,
) -> Effect<usize, SqlError, SqlEffectEnv> {
    let body_storage = match storage.try_clone() {
        Ok(cloned) => cloned,
        Err(err) => return Effect::construction_refused(storage, err),
    };
    let mig = migrator.clone();
    effect! {
        bind;
        storage: storage,
        program: migrator.plan_down_effect(storage, count),
        body: move |plan| mig.down_effect(&body_storage, plan),
    }
}

/// Construct the lazy `Effect` inspecting dirty migration state and projecting to C-ABI metadata.
#[allow(clippy::result_large_err)]
pub fn migrator_inspect_dirty_effect(
    migrator: &SqlMigrator,
    storage: &EffectConstruction<SqlEffectEnv, SqlError>,
) -> Effect<SqlDirtyMigrationInfo, SqlError, SqlEffectEnv> {
    let body_storage = match storage.try_clone() {
        Ok(cloned) => cloned,
        Err(err) => return Effect::construction_refused(storage, err),
    };
    effect! {
        bind;
        storage: storage,
        program: migrator.inspect_dirty_effect(storage),
        body: move |dirty: Option<DirtyMigration>| {
            let projected = dirty.map_or_else(
                || Ok(SqlDirtyMigrationInfo::default()),
                |d| project_dirty(&d),
            );
            effect_from_result! {
                once;
                storage: &body_storage,
                result: projected,
            }
        },
    }
}

/// Construct the lazy `Effect` resolving a dirty migration using an explicit operator decision code.
pub fn migrator_recover_effect(
    migrator: &SqlMigrator,
    storage: &EffectConstruction<SqlEffectEnv, SqlError>,
    decision_code: u8,
) -> Effect<(), SqlError, SqlEffectEnv> {
    let applied = match decision_code {
        SQL_RECOVERY_STEP_APPLIED => true,
        SQL_RECOVERY_STEP_NOT_APPLIED => false,
        _ => {
            return effect_fail! {
                storage: storage,
                error: SqlError::Configuration(
                    "invalid migration recovery decision code".into(),
                ),
            };
        }
    };
    let assess_storage = match storage.try_clone() {
        Ok(cloned) => cloned,
        Err(err) => return Effect::construction_refused(storage, err),
    };
    migrator.recover_effect(
        storage,
        build_recover_assess(Some((assess_storage, applied))),
    )
}

/// Run `SqlMigrator::up_effect()` on `client`'s regional `RunFrames`.
///
/// # Errors
/// Propagates untouched `SqlError`.
#[allow(clippy::result_large_err)]
pub async fn run_migrator_up(
    client: &SqlBridgeInner,
    migrator: &SqlMigrator,
) -> Result<usize, SqlError> {
    let storage = client.construction().map_err(SqlError::Memory)?;
    client
        .run_sql_effect(migrator_up_effect(migrator, &storage))
        .await
}

/// Run `SqlMigrator::plan_down_effect(count)` + `down_effect(plan)` as one composed `Effect`
/// on `client`'s regional `RunFrames`.
///
/// # Errors
/// Propagates untouched `SqlError`.
#[allow(clippy::result_large_err)]
pub async fn run_migrator_down(
    client: &SqlBridgeInner,
    migrator: &SqlMigrator,
    count: usize,
) -> Result<usize, SqlError> {
    let storage = client.construction().map_err(SqlError::Memory)?;
    client
        .run_sql_effect(migrator_down_effect(migrator, &storage, count))
        .await
}

/// Run `SqlMigrator::inspect_dirty_effect()` on `client`'s regional `RunFrames`.
///
/// # Errors
/// Propagates untouched `SqlError`.
#[allow(clippy::result_large_err)]
pub async fn run_migrator_inspect_dirty(
    client: &SqlBridgeInner,
    migrator: &SqlMigrator,
) -> Result<SqlDirtyMigrationInfo, SqlError> {
    let storage = client.construction().map_err(SqlError::Memory)?;
    client
        .run_sql_effect(migrator_inspect_dirty_effect(migrator, &storage))
        .await
}

/// Run `SqlMigrator::recover_effect(...)` on `client`'s regional `RunFrames`.
///
/// # Errors
/// Returns `SqlError::Configuration` on invalid decision code, or untouched `SqlError`.
#[allow(clippy::result_large_err)]
pub async fn run_migrator_recover(
    client: &SqlBridgeInner,
    migrator: &SqlMigrator,
    decision_code: u8,
) -> Result<(), SqlError> {
    let storage = client.construction().map_err(SqlError::Memory)?;
    client
        .run_sql_effect(migrator_recover_effect(migrator, &storage, decision_code))
        .await
}

/// Project an untouched `DirtyMigration` record into fixed-size C-ABI `SqlDirtyMigrationInfo`.
#[allow(clippy::result_large_err)]
fn project_dirty(dirty: &DirtyMigration) -> Result<SqlDirtyMigrationInfo, SqlError> {
    let name_bytes = dirty.name().as_bytes();
    if name_bytes.len() > DIRTY_MIGRATION_NAME_BUF_LEN {
        return Err(SqlError::Memory(MemoryError::ValueTooLarge {
            requested: Bytes::new(name_bytes.len()),
            capacity: Bytes::new(DIRTY_MIGRATION_NAME_BUF_LEN),
        }));
    }
    let checksum = dirty.checksum();
    if checksum.len() > DIRTY_MIGRATION_CHECKSUM_BUF_LEN {
        return Err(SqlError::Memory(MemoryError::ValueTooLarge {
            requested: Bytes::new(checksum.len()),
            capacity: Bytes::new(DIRTY_MIGRATION_CHECKSUM_BUF_LEN),
        }));
    }
    let mut info = SqlDirtyMigrationInfo {
        version: dirty.version(),
        present: 1,
        direction: match dirty.direction() {
            MigrationDirection::Up => SQL_MIGRATION_DIR_UP,
            MigrationDirection::Down => SQL_MIGRATION_DIR_DOWN,
        },
        pad: [0; 6],
        name_len: name_bytes.len(),
        checksum_len: checksum.len(),
        name_buf: [0; DIRTY_MIGRATION_NAME_BUF_LEN],
        checksum_buf: [0; DIRTY_MIGRATION_CHECKSUM_BUF_LEN],
    };
    if let Some(dst) = info.name_buf.get_mut(..name_bytes.len()) {
        dst.copy_from_slice(name_bytes);
    }
    if let Some(dst) = info.checksum_buf.get_mut(..checksum.len()) {
        dst.copy_from_slice(checksum);
    }
    Ok(info)
}
