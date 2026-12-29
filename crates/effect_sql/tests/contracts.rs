//! Finite V03 SQL contracts; native driver/core tests retain their existing lower-level evidence.
#![cfg(feature = "turso")]
#![expect(
    clippy::result_large_err,
    reason = "integration tests retain unboxed native SqlError and RowError"
)]
#![expect(
    clippy::significant_drop_tightening,
    reason = "integration tests retain prepared memory, pools, and sessions until close"
)]

use effect::{effect, effect_die, effect_sync, effect_try_sync};
#[path = "support/database.rs"]
/// Shared native database policy for these finite contracts.
mod database;
#[path = "support/row_execution.rs"]
mod row_execution;
use database::Database;
use effect::{
    Cancellation, CleanupFailure, Defect, Effect, Exit, Finalization, HasCancellation,
    PrimaryOutcome,
};
use effect_sql::sqlx::{
    Row, SqlSafeStr,
    migrate::{Migration, MigrationType},
};
use effect_sql::{
    CellCodec, MigrationCatalog, MigrationStep, RecoveryDecision, Rollback, RowDecoder, RowError,
    SQLX_JOURNAL, SqlClient, SqlError, SqlPredicate, row, sql, sql_insert, sql_update, sql_with,
};
use std::{borrow::Cow, sync::Arc};

/// Drive an asynchronous SQL contract test on an explicit current-thread Tokio reactor.
fn run_async<T>(
    future: impl std::future::Future<Output = Result<T, SqlError>>,
) -> Result<T, SqlError> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| SqlError::Configuration(error.to_string()))?;
    runtime.block_on(future)
}

/// Move successful test values without requiring Clone or converting another exit channel.
fn success<A>(outcome: Exit<A, SqlError>) -> Result<A, SqlError> {
    match outcome {
        Exit::Success(value) => Ok(value),
        Exit::Fail(error) => Err(error),
        Exit::Die(defect) => Err(SqlError::NativeInvocation(Box::new(Exit::Die(defect)))),
        Exit::Interrupted => Err(SqlError::NativeInvocation(Box::new(Exit::Interrupted))),
        Exit::FinalizationFailed(details) => Err(SqlError::NativeInvocation(Box::new(
            Exit::FinalizationFailed(details),
        ))),
    }
}
/// One owned payload deliberately excludes Clone.
#[derive(Debug, PartialEq, Eq)]
struct Drink(#[doc = "Owned native text moved through SQL binding and decoding."] String);
/// A row program reads native values and refines under the same owned row.
fn decoder_memory() -> Result<effect::memory::PreparedMemory<'static>, SqlError> {
    decoder_memory_with_capacity(2 * 1024 * 1024)
}

fn decoder_memory_with_capacity(
    capacity: usize,
) -> Result<effect::memory::PreparedMemory<'static>, SqlError> {
    use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
    let bytes = Bytes::new(capacity);
    MemoryPlan::new(
        bytes,
        &[Partition {
            id: RegionId(0),
            capacity: bytes,
        }],
    )
    .and_then(|plan| plan.metadata(RegionId(0)))
    .and_then(|plan| plan.alignment(64))
    .and_then(MemoryPlan::prepare)
    .map_err(SqlError::Memory)
}
/// Runtime cells for the normal client execute endpoint, from this fixture's memory.
fn client_frames(
    memory: &effect::memory::PreparedMemory<'static>,
) -> Result<effect::memory::RunFrames, SqlError> {
    row_execution::client_frames(memory, 64).map_err(SqlError::Memory)
}

/// Fold scope controls use this contract's existing memory root and run frames.
fn fold_scope<R: Send + Sync + 'static>(
    memory: &effect::memory::PreparedMemory<'static>,
    frames: &effect::memory::RunFrames,
) -> Result<
    (
        effect::EffectConstruction<R, SqlError>,
        effect::PreparedScopedExecution<SqlError>,
    ),
    SqlError,
> {
    use effect::memory::{MemoryError, RegionId};
    let region = RegionId(0);
    let layout = std::alloc::Layout::from_size_align(4096, 64)
        .map_err(|_| SqlError::Memory(MemoryError::InvalidLayout))?;
    let recipes = memory
        .frames(region, 16, layout)
        .map_err(SqlError::Memory)?;
    let storage = effect! {construction;pool:&recipes,on_capacity:SqlError::Memory,}
        .map_err(SqlError::Memory)?;
    let cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::<SqlError>::prepare(memory, region, 8, 8)
            .map_err(SqlError::Memory)?,
        memory
            .frames(
                region,
                8,
                effect::PreparedCleanupPool::<SqlError>::frame_layout(),
            )
            .map_err(SqlError::Memory)?,
    );
    let panics = effect::PreparedPanicPool::prepare(
        memory,
        region,
        effect::PreparedPanicConfig {
            slots: 8,
            bytes_per_message: effect::memory::Bytes::new(128),
            overflow: effect::PanicMessageOverflow::Utf8Prefix,
        },
    )
    .map_err(SqlError::Memory)?;
    let scopes=effect::effect_scope!{prepare_pool;memory:memory,metadata:region,scopes:1,limits:effect::PreparedScopeLimits{finalizers:1,segments:0},callbacks:memory.frames(region,8,layout).map_err(SqlError::Memory)?,cleanup:cleanup,panic_diagnostics:panics,}.map_err(SqlError::Memory)?;
    let execution = effect::effect_scope! {prepare_execution;scopes:&scopes,frames:frames,}
        .map_err(SqlError::Memory)?;
    Ok((storage, execution))
}

/// This fixture returns at most one row; diagnostics and outputs share its
/// existing one-MiB authority, independently of decoder/runtime cell quotas.
fn query_memory<A: Send + 'static>(
    memory: &effect::memory::PreparedMemory<'static>,
    rows: usize,
) -> Result<effect_sql::PreparedSqlQueryMemory<A>, SqlError> {
    use effect::memory::{Bytes, RegionId};
    use effect::{
        PanicMessageOverflow, PreparedCleanupConfig, PreparedCleanupPool, PreparedPanicConfig,
        PreparedPanicPool,
    };
    let region = RegionId(0);
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<SqlError>::prepare(memory, region, 2, 4).map_err(SqlError::Memory)?,
        memory
            .frames(region, 4, PreparedCleanupPool::<SqlError>::frame_layout())
            .map_err(SqlError::Memory)?,
    );
    let panics = PreparedPanicPool::prepare(
        memory,
        region,
        PreparedPanicConfig {
            slots: 7,
            bytes_per_message: Bytes::new(128),
            overflow: PanicMessageOverflow::Utf8Prefix,
        },
    )
    .map_err(SqlError::Memory)?;
    effect_sql::PreparedSqlQueryMemory::prepare(
        memory,
        region,
        effect_sql::PreparedSqlQueryCapacity {
            runs: 1,
            native_rows: rows,
            decoded_rows: rows,
        },
        &panics,
        &cleanup,
    )
    .map_err(SqlError::Memory)
}

fn drink_row(
    memory: &effect::memory::PreparedMemory<'static>,
    execution: &effect::PreparedScopedExecution<RowError>,
) -> Result<RowDecoder<Drink, SqlClient>, SqlError> {
    row! { capacity(memory, effect::memory::RegionId(0), 1, execution); let text = native_column::<String, SqlClient>("drink")?; Drink(text) }.map_err(SqlError::Memory)
}

#[cfg(feature = "fts")]
#[test]
/// Verify that native full-text search respects the bound query text.
fn native_full_text_search_matches_bound_query() -> Result<(), SqlError> {
    run_async(async {
        use effect_sql::sqlx::{TursoConnectOptions, TursoExperimentalFeature, TursoPoolOptions};

        let memory = decoder_memory()?;
        let client_frames = client_frames(&memory)?;
        let execution = row_execution::empty(&memory).map_err(SqlError::Memory)?;

        let options = TursoConnectOptions::new()
            .experimental_feature(TursoExperimentalFeature::IndexMethod, true);
        let pool = TursoPoolOptions::new()
            .max_connections(1)
            .connect_with(options)
            .await?;
        let client = Arc::new(SqlClient::new(
            pool.clone(),
            memory
                .frames(
                    effect::memory::RegionId(0),
                    8,
                    std::alloc::Layout::from_size_align(4096, 8)
                        .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?,
                )
                .map_err(SqlError::Memory)?,
        ));
        for text in [
            "CREATE TABLE docs (id INTEGER PRIMARY KEY, body TEXT NOT NULL)",
            "CREATE INDEX docs_fts ON docs USING fts(body)",
            "INSERT INTO docs (id, body) VALUES (1, 'oat latte'), (2, 'black coffee')",
        ] {
            success(
                sql! { execute; client: client, statement: move || sql! { text: text, }, }
                    .run_with_frames(
                        client.clone(),
                        client_frames.try_clone().map_err(SqlError::Memory)?,
                    )
                    .await,
            )?;
        }

        let query_memory = query_memory::<i64>(&memory, 1)?;
        let search = sql! { query; memory:&query_memory, client: client, statement: || sql! {
            text("SELECT id FROM docs WHERE fts_match(body, ");
            param("latte");
            text(")");
        }, decoder: row! { capacity(memory, effect::memory::RegionId(0), 1, execution); native_column::<i64, SqlClient>("id")? }.map_err(SqlError::Memory)?, };
        assert_eq!(
            success(search.run_with_frames(client, client_frames).await)?.as_slice(),
            &[1]
        );
        pool.close().await;
        Ok(())
    })
}

/// Binding order, quoting, SQL `NULL`/native mismatch, optional absence, scalar/fold and batch results.
#[test]
#[expect(
    clippy::too_many_lines,
    reason = "sequential contract verifies statements, rows, scalars, folds, batches, and predicates"
)]
fn statements_rows_and_result_modes() -> Result<(), SqlError> {
    run_async(async {
    let memory = decoder_memory_with_capacity(2 * 1024 * 1024)?;
    let client_frames = client_frames(&memory)?;
    let execution = row_execution::empty(&memory).map_err(SqlError::Memory)?;
    let recipes = memory
        .frames(
            effect::memory::RegionId(0),
            8,
            std::alloc::Layout::from_size_align(4096, 8)
                .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?,
        )
        .map_err(SqlError::Memory)?;
    let observed_recipes = recipes.try_clone().map_err(SqlError::Memory)?;
    let database = Database::open(recipes).await?;
    let env = Arc::new(database.client.clone());
    success(sql! { execute; client: database.client, statement: || sql! { text: "CREATE TABLE orders(id INTEGER PRIMARY KEY, drink TEXT, amount INTEGER, ready INTEGER)", }, }.run_with_frames(env.clone(),client_frames.try_clone().map_err(SqlError::Memory)?).await)?;
    let moved = Drink(String::from("oat latte"));
    let insert = sql_insert! { table: "orders", value("id", 1_i64); value("drink", moved.0); value("amount", 425_i64); value("ready", 1_i64); };
    assert_eq!(
        success(
            sql! { execute; client: database.client, statement: insert, }
                .run_with_frames(
                    env.clone(),
                    client_frames.try_clone().map_err(SqlError::Memory)?
                )
                .await
        )?,
        1
    );
    let update = sql_update! { table: "orders", set("amount", 450_i64); where(SqlPredicate::equal("id", 1_i64)?); };
    assert_eq!(
        success(
            sql! { execute; client: database.client, statement: update, }
                .run_with_frames(
                    env.clone(),
                    client_frames.try_clone().map_err(SqlError::Memory)?
                )
                .await
        )?,
        1
    );
    let read_decoder = drink_row(&memory, &execution)?;
    let read = sql_with! { handle: database.client.clone(), run |client| { let decoder = effect::effect_from_result! { once; result: read_decoder.try_clone().map_err(SqlError::Memory), }?; sql! { first; client: client, statement: sql! { text("SELECT drink FROM "); identifier("orders"); text(" WHERE id="); param(1_i64); }, decoder: decoder, }? } };
    assert_eq!(
        success(
            read.run_with_frames(
                env.clone(),
                client_frames.try_clone().map_err(SqlError::Memory)?
            )
            .await
        )?,
        Some(Drink(String::from("oat latte")))
    );
    drop(read);
    let absent = sql! { first; client: database.client, statement: || sql! { text: "SELECT drink FROM orders WHERE id=99", }, decoder: drink_row(&memory, &execution)?, };
    assert_eq!(
        success(
            absent
                .run_with_frames(
                    env.clone(),
                    client_frames.try_clone().map_err(SqlError::Memory)?
                )
                .await
        )?,
        None
    );
    drop(absent);
    let query_memory = query_memory::<Drink>(&memory, 1)?;
    let buffered = sql! { query; memory:&query_memory, client: database.client, statement: || sql! { text: "SELECT drink FROM orders", }, decoder: drink_row(&memory, &execution)?, };
    assert_eq!(
        success(
            buffered
                .run_with_frames(
                    env.clone(),
                    client_frames.try_clone().map_err(SqlError::Memory)?
                )
                .await
        )?
        .len(),
        1
    );
    drop(buffered);
    let before_scalar_recipes = observed_recipes.usage();
    let before_scalar_frames = client_frames.usage();
    let absent_scalar: Effect<i64, SqlError, SqlClient> = sql! { scalar; client: database
    .client, statement: || sql! { text: "SELECT amount FROM orders WHERE id=99", }, };
    let constructed_scalar_recipes = observed_recipes.usage();
    let scalar_construction = absent_scalar.try_clone_recipe().map(|_| ());
    let absent_scalar_outcome = absent_scalar
        .run_with_frames(
            env.clone(),
            client_frames.try_clone().map_err(SqlError::Memory)?,
        )
        .await;
    assert!(
        matches!(&absent_scalar_outcome, Exit::Fail(SqlError::RowAbsent)),
        "unexpected absent scalar: {absent_scalar_outcome:?}; recipes before={before_scalar_recipes:?} constructed={constructed_scalar_recipes:?} after={:?}; frames before={before_scalar_frames:?} after={:?}; construction={scalar_construction:?}",
        observed_recipes.usage(),
        client_frames.usage()
    );
    drop(absent_scalar);
    assert!(matches!(
        sql! { first; client: database
            .client, statement: || sql! { text: "SELECT 'x' AS other", }, decoder: drink_row(&memory, &execution)?, }
            .run_with_frames(env.clone(),client_frames.try_clone().map_err(SqlError::Memory)?)
            .await,
        Exit::Fail(SqlError::Decode(RowError::MissingColumn(_)))
    ));
    let scalar: Effect<i64, SqlError, SqlClient> = sql! { scalar; client: database
    .client, statement: || sql! { text: "SELECT amount FROM orders", }, };
    assert_eq!(
        success(
            scalar
                .run_with_frames(
                    env.clone(),
                    client_frames.try_clone().map_err(SqlError::Memory)?
                )
                .await
        )?,
        450
    );
    drop(scalar);
    let (fold_storage, fold_execution) = fold_scope::<SqlClient>(&memory, &client_frames)?;
    let fold = sql! { fold; storage:&fold_storage,execution:&fold_execution,client: database.client, statement: || sql! { text: "SELECT drink FROM orders", }, decoder: drink_row(&memory, &execution)?, initial: String::new, step: |mut all: String, Drink(value): Drink| {
        all.push_str(&value);
        Ok(all)
    }, };
    let folded_sum = fold
        .run_with_frames(
            env.clone(),
            client_frames.try_clone().map_err(SqlError::Memory)?,
        )
        .await;
    assert_eq!(success(folded_sum)?, "oat latte");
    let folded = sql! { fold_effect; storage:&fold_storage,execution:&fold_execution,client: database.client, statement: || sql! { text: "SELECT drink FROM orders", }, decoder: drink_row(&memory, &execution)?, initial: || 0_usize, step: |count: usize, _: Drink| effect_sync! { once; body: move || count + 1, }, };
    assert_eq!(
        success(
            folded
                .run_with_frames(
                    env.clone(),
                    client_frames.try_clone().map_err(SqlError::Memory)?
                )
                .await
        )?,
        1
    );
    let batch = sql! { batch; client: database.client, statements: || {
        Ok(vec![
            sql! { text: "SELECT drink FROM orders; SELECT amount FROM orders", }?,
        ])
    }, };
    let batch = success(
        batch
            .run_with_frames(
                env.clone(),
                client_frames.try_clone().map_err(SqlError::Memory)?,
            )
            .await,
    )?;
    assert_eq!(
        batch
            .into_iter()
            .flat_map(|result| result.items)
            .filter(|item| matches!(item, either::Either::Left(_)))
            .count(),
        2
    );
    let nullable: RowDecoder<Option<String>, SqlClient> =
        row! { capacity(memory, effect::memory::RegionId(0), 1, execution); optional_column("drink", CellCodec::<String, String, SqlClient>::identity())? }.map_err(SqlError::Memory)?;
    assert_eq!(
        success(
            sql! { first; client: database
            .client, statement: || sql! { text: "SELECT NULL AS drink", }, decoder: nullable, }
            .run_with_frames(
                env.clone(),
                client_frames.try_clone().map_err(SqlError::Memory)?
            )
            .await
        )?,
        Some(None)
    );
    assert!(matches!(
        sql! { first; client: database
            .client, statement: || sql! { text: "SELECT NULL AS drink", }, decoder: drink_row(&memory, &execution)?, }
            .run_with_frames(env.clone(),client_frames.try_clone().map_err(SqlError::Memory)?)
            .await,
        Exit::Fail(SqlError::Decode(RowError::NullColumn(_)))
    ));
    assert!(matches!(
        sql! { first; client: database
        .client, statement: || sql! { text: "SELECT 'wrong' AS ready", }, decoder: {
            let __dsl_program: RowDecoder<bool, SqlClient> = row! {
            project: |row| row
                                .try_get::<i64, _>("ready")
                                .map(|value| value == 1)
                                .map_err(|source| RowError::Native {
                                    column: "ready".into(),
                                    source
                                }),
            };
            __dsl_program
        }, }
        .run_with_frames(
            env.clone(),
            client_frames.try_clone().map_err(SqlError::Memory)?
        )
        .await,
        Exit::Fail(SqlError::Decode(RowError::Native { .. }))
    ));
    let quoted = effect_sql::Identifier::new("odd\"name")?;
    assert_eq!(quoted.quoted(), "\"odd\"\"name\"");
    let null = SqlPredicate::equal("drink", Option::<String>::None)?;
    assert!(
        sql! {
            text("SELECT id FROM orders");
            where(null);
        }?
        .sql()
        .ends_with("IS NULL")
    );
    database.close().await
    })
}

/// Savepoint rollback leaves outer writes intact; outer errors/defects settle before handle reuse.
#[test]
#[expect(
    clippy::too_many_lines,
    reason = "sequential contract exercises savepoints, stale handles, errors, and defects"
)]
fn transaction_savepoint_and_stale_handles() -> Result<(), SqlError> {
    run_async(async {
    let memory = decoder_memory()?;
    let tx_demand = SqlClient::transaction_demand::<
        fn(effect_sql::SqlTransaction) -> Effect<(), SqlError, SqlClient>,
        (),
        SqlClient,
    >()
    .map_err(SqlError::Memory)?;
    let scalar_demand = SqlClient::scalar_demand::<
        _,
        fn() -> Result<effect_sql::SqlStatement, SqlError>,
        i64,
        SqlClient,
    >()
    .map_err(SqlError::Memory)?;
    let combined_demand = tx_demand.union(scalar_demand).map_err(SqlError::Memory)?;
    let recipe_layout = std::alloc::Layout::from_size_align(
        combined_demand.recipe.frame_layout.size().max(4096),
        combined_demand.recipe.frame_layout.align().max(64),
    )
    .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?;
    let database = Database::open(
        memory
            .frames(effect::memory::RegionId(0), 8, recipe_layout)
            .map_err(SqlError::Memory)?,
    )
    .await?;
    let root = database.client.kernel().session().await?;
    root.execute(sql! { text: "CREATE TABLE writes(id INTEGER PRIMARY KEY)", }?)
        .await?;
    let tx = root.begin().await?;
    sql! { execute; client: tx, statement: sql! { text: "INSERT INTO writes VALUES(1)", }?, }
        .await?;
    let nested = tx.begin_savepoint().await?;
    nested
        .execute(sql! { text: "INSERT INTO writes VALUES(2)", }?)
        .await?;
    nested.rollback().await?;
    let next = tx.begin_savepoint().await?;
    assert!(matches!(
        nested.execute(sql! { text: "SELECT 1", }?).await,
        Err(SqlError::InactiveSession)
    ));
    next.commit().await?;
    let cursor = tx.cursor(sql! { text: "SELECT id FROM writes", }?).await?;
    assert!(matches!(
        sql! { execute; client: tx, statement: sql! { text: "SELECT 1", }?, }.await,
        Err(SqlError::InactiveSession)
    ));
    cursor.close().await?;
    tx.commit().await?;
    let next_tx = root.begin().await?;
    assert!(matches!(
        sql! { execute; client: tx, statement: sql! { text: "SELECT 1", }?, }.await,
        Err(SqlError::InactiveSession)
    ));
    next_tx.rollback().await?;
    root.close().await?;
    assert!(matches!(
        root.execute(sql! { text: "SELECT 1", }?).await,
        Err(SqlError::InactiveSession)
    ));
    let env = Arc::new(database.client.clone());
    let layout = std::alloc::Layout::from_size_align(4096, 64)
        .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?;
    let recipes = memory
        .frames(effect::memory::RegionId(0), 8, layout)
        .map_err(SqlError::Memory)?;
    let work_layout = combined_demand
        .maximum_work_layout()
        .map_err(SqlError::Memory)?;
    let frames = effect::memory::RunFrames::new(
        memory
            .frames(effect::memory::RegionId(0), 64, work_layout)
            .map_err(SqlError::Memory)?,
        memory
            .frames(effect::memory::RegionId(0), 32, work_layout)
            .map_err(SqlError::Memory)?,
    )
    .map_err(SqlError::Memory)?
    .with_cancellation(&memory, effect::memory::RegionId(0), 4, 4)
    .map_err(SqlError::Memory)?;
    let storage = effect! {construction;pool:&recipes,on_capacity:SqlError::Memory,}
        .map_err(SqlError::Memory)?;
    let failure_storage = storage.try_clone().map_err(SqlError::Memory)?;
    let _memory = memory.seal();
    let failed: Effect<(), SqlError, SqlClient> = sql! { transaction; client: database.client, body: { move |tx| {
           let storage=effect! {retain_construction;storage:&failure_storage,};
           effect! {
    let tx=tx.clone();
    let storage=storage.clone();
    let storage=storage?;
    sql! { execute; client: tx, storage:&storage, statement: || sql! { text: "INSERT INTO writes VALUES(3)", }, }?;
                   effect_try_sync! { storage:&storage, body: { let __dsl_error = || SqlError::Configuration("deliberate rollback".into()); move || Err::<(),SqlError>(__dsl_error()) }, on_error: ::core::convert::identity, }?;
    }
       } }, };
    assert!(matches!(
        failed
            .run_with_frames(env.clone(), frames.try_clone().map_err(SqlError::Memory)?)
            .await,
        Exit::Fail(SqlError::Configuration(_))
    ));
    let defected: Effect<(), SqlError, SqlClient> = sql! { transaction; client: database.client, body: { move |tx| {
        let storage=effect! {retain_construction;storage:&storage,};
        effect! {
        let tx=tx.clone();
        let storage=storage.clone();
        let storage=storage?;
        sql! { execute; client: tx, storage:&storage, statement: || sql! { text: "INSERT INTO writes VALUES(4)", }, }?;
        let failed:Effect<(),SqlError,SqlClient>=effect_die! { storage:&storage, defect: Defect::new("deliberate body defect"), };
        failed?;
        }
    } }, };
    assert!(matches!(
        defected
            .run_with_frames(env.clone(), frames.try_clone().map_err(SqlError::Memory)?)
            .await,
        Exit::Die(_)
    ));
    let count: Effect<i64, SqlError, SqlClient> = sql! { scalar; client: database
    .client, statement: || sql! { text: "SELECT COUNT(*) FROM writes", }, };
    assert_eq!(
        success(
            count
                .run_with_frames(env, frames.try_clone().map_err(SqlError::Memory)?)
                .await
        )?,
        1
    );
    database.close().await
    })
}

/// External cancellation is requested at a deterministic row boundary; the lease closes afterward.
struct CancelEnv {
    /// Host-owned cancellation source requested at the row boundary.
    cancel: Cancellation,
}
impl HasCancellation for CancelEnv {
    /// Select this fixture's cancellation source without creating another token.
    fn cancellation(&self) -> &Cancellation {
        &self.cancel
    }
}
/// Verify that unacknowledged manual commits report uncertain outcomes and recover session health.
async fn verify_uncertain_commit_cleanup(database: &Database) -> Result<(), SqlError> {
    let session = database.client.kernel().session().await?;
    session.execute(sql! { text: "BEGIN", }?).await?;
    session.close().await?;
    let unknown = sql! { kernel_transaction; kernel: database
    .client
    .kernel(), body: |connection| {
        Box::pin(async move {
            connection.native_execute("COMMIT", ()).await?;
            Ok(())
        })
    }, }
    .await;
    match unknown {
        Err(error) => assert!(error.outcome_uncertain()),
        Ok(()) => {
            return Err(SqlError::Configuration(
                "unacknowledged transaction must not report success".into(),
            ));
        }
    }
    let fresh = database.client.kernel().session().await?;
    fresh.execute(sql! { text: "SELECT 1", }?).await?;
    fresh.close().await
}

/// Retain interruption and ordered native cleanup, including uncertain commit acknowledgment.
#[test]
fn cancellation_and_native_cleanup_channels() -> Result<(), SqlError> {
    run_async(async {
        let memory = decoder_memory_with_capacity(2 * 1024 * 1024)?;
        let execution = row_execution::empty(&memory).map_err(SqlError::Memory)?;
        let database = Database::open(
            memory
                .frames(
                    effect::memory::RegionId(0),
                    8,
                    std::alloc::Layout::from_size_align(4096, 64)
                        .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?,
                )
                .map_err(SqlError::Memory)?,
        )
        .await?;
        let env = Arc::new(CancelEnv {
            cancel: Cancellation::try_new().map_err(SqlError::Memory)?,
        });
        let (entered, waiting) = tokio::sync::oneshot::channel();
        let entered = Arc::new(std::sync::Mutex::new(Some(entered)));
        let (release, released) = tokio::sync::oneshot::channel();
        let released = Arc::new(tokio::sync::Mutex::new(Some(released)));
        let decoder = row! {
            capacity(memory, effect::memory::RegionId(0), 1, execution);
            let entered = entered.clone();
            let released = released.clone();
            let pending_entered = entered
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            if let Some(entered) = pending_entered {
                let _sent = entered.send(());
            }
            let pending_released = released.lock().await.take();
            if let Some(released) = pending_released {
                let _released = released.await;
            }
            1_i64
        }
        .map_err(SqlError::Memory)?;
        let fold_frames = client_frames(&memory)?;
        let (fold_storage, fold_execution) = fold_scope::<CancelEnv>(&memory, &fold_frames)?;
        let fold = sql! { fold; storage:&fold_storage,execution:&fold_execution,client: database.client, statement: || sql! { text: "SELECT 1 AS value UNION ALL SELECT 2", }, decoder: decoder, initial: || 0_i64, step: |sum: i64, value: i64| Ok(sum + value), };
        let observed_frames = fold_frames.try_clone().map_err(SqlError::Memory)?;
        let mut run = tokio::spawn(fold.run_cancellable_with_frames(env.clone(), fold_frames));
        tokio::select! {
            completed = &mut run => {
                success(completed.map_err(|error| SqlError::Configuration(error.to_string()))?)?;
                return Err(SqlError::Configuration(format!(
                    "fold completed before decoder entry: {:?}",
                    observed_frames.usage()
                )));
            }
            entered = waiting => entered.map_err(|error| SqlError::Configuration(error.to_string()))?,
        }
        let _requested = env.cancel.request();
        let _released = release.send(());
        assert!(matches!(
            run.await
                .map_err(|error| SqlError::Configuration(error.to_string()))?,
            Exit::Interrupted
        ));
        let carrier = SqlError::NativeInvocation(Box::new(Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Defected(Defect::new("body")),
            first: CleanupFailure::ReleaseFailure(SqlError::CommitOutcomeUnknown(
                effect_sql::sqlx::Error::Protocol("acknowledgment unavailable".into()),
            )),
            rest: vec![CleanupFailure::ReleaseInterrupted].into(),
        })));
        assert!(carrier.outcome_uncertain());
        assert!(matches!(
            carrier.into_exit::<()>(),
            Exit::FinalizationFailed(Finalization {
                primary: PrimaryOutcome::Defected(_),
                ..
            })
        ));
        verify_uncertain_commit_cleanup(&database).await?;
        database.close().await
    })
}

/// Stable catalog with an explicit rollback declaration; fixtures never build a second journal.
fn catalog() -> Result<MigrationCatalog, SqlError> {
    let down = Migration::new(
        1,
        Cow::Borrowed("fixture"),
        MigrationType::ReversibleDown,
        "DROP TABLE ledger".into_sql_str(),
        false,
    );
    MigrationCatalog::new(
        SQLX_JOURNAL,
        vec![MigrationStep::transactional(
            1,
            "fixture",
            "CREATE TABLE ledger(id INTEGER PRIMARY KEY)",
            Rollback::Reversible(down),
        )],
    )
}
/// Locked history rejects stale down plans and dirty recovery inspects actual schema deliberately.
#[test]
fn migration_plan_dirty_recovery_and_write_authority() -> Result<(), SqlError> {
    run_async(async {
        let memory = decoder_memory()?;
        let database = Database::open(
            memory
                .frames(
                    effect::memory::RegionId(0),
                    8,
                    std::alloc::Layout::from_size_align(4096, 64)
                        .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?,
                )
                .map_err(SqlError::Memory)?,
        )
        .await?;
        let migrator =
            sql! { migrator; kernel: database.client.kernel().clone(), catalog: catalog()?, }?;
        assert_eq!(sql! { migrate_up; migrator: migrator, }.await?, 1);
        let stale = migrator.plan_down(1).await?;
        let current = migrator.plan_down(1).await?;
        assert_eq!(migrator.down(current).await?, 1);
        assert!(migrator.down(stale).await.is_err());
        let root = database.client.kernel().session().await?;
        let owner = root.begin().await?;
        assert!(sql! { migrate_up; migrator: migrator, }.await.is_err());
        owner.rollback().await?;
        root.close().await?;
        assert_eq!(sql! { migrate_up; migrator: migrator, }.await?, 1);
        sql! { kernel_connection; kernel: database
        .client
        .kernel(), body: |connection| {
            Box::pin(async move {
                effect_sql::sqlx::query(
                    "UPDATE _sqlx_migrations SET success=FALSE WHERE version=1",
                )
                .execute(connection)
                .await?;
                Ok(())
            })
        }, }
        .await?;
        assert!(migrator.inspect_dirty().await?.is_some());
        assert!(migrator.plan_up().await.is_err());
        migrator
            .recover(|_dirty, connection| {
                Box::pin(async move {
                    let present: i64 = effect_sql::sqlx::query_scalar(
                        "SELECT COUNT(*) FROM sqlite_schema WHERE type='table' AND name='ledger'",
                    )
                    .fetch_one(connection)
                    .await?;
                    if present == 1 {
                        Ok(RecoveryDecision::StepApplied)
                    } else {
                        Ok(RecoveryDecision::StepNotApplied)
                    }
                })
            })
            .await?;
        assert!(migrator.inspect_dirty().await?.is_none());
        assert_eq!(migrator.plan_up().await?, [] as [i64; 0]);
        database.close().await
    })
}

#[test]
#[expect(
    clippy::too_many_lines,
    reason = "verifies retry-after-refusal for both atomic batch and atomic query operations"
)]
/// Verify that refusing checkout leaves atomic SQL operations available for another attempt.
fn atomic_sql_operations_retry_after_checkout_refusal() -> Result<(), SqlError> {
    run_async(async {
    use effect::memory::{Admission, Bytes, CapacityUnit, RegionId, ResourceCapacity, RunFrames};
    use effect_sql::{
        PreparedSqlBatchCapacity, PreparedSqlBytesKind, PreparedSqlRowsCapacity,
        PreparedSqlStatementCapacity,
    };

    let memory = decoder_memory()?;
    let region = RegionId(0);
    let layout = std::alloc::Layout::from_size_align(4096, 8)
        .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?;
    let recipes = memory.frames(region, 8, layout).map_err(SqlError::Memory)?;
    let database = Database::open(recipes).await?;
    let checkout = Arc::new(
        Admission::prepare(
            &memory,
            region,
            [ResourceCapacity {
                unit: CapacityUnit::Slots,
                work: 1,
                control: 0,
            }],
        )
        .map_err(SqlError::Memory)?,
    );
    let client = database
        .client
        .clone()
        .with_pending_checkout_admission(Arc::clone(&checkout))
        .map_err(SqlError::Memory)?;
    let statement_pool = sql! {
        prepared_statement_pool;
        memory: memory,
        region: region,
        capacity: PreparedSqlStatementCapacity {
            statements: 1, sql_bytes: 64, bindings: 0, binding_bytes: 0,
        },
    }
    .map_err(SqlError::Memory)?;
    let batch_pool = sql! {
        prepared_batch_pool;
        memory: memory,
        region: region,
        capacity: PreparedSqlBatchCapacity { batches: 1, statements_per_batch: 1 },
    }
    .map_err(SqlError::Memory)?;
    let rows = Arc::new(
        sql! {
            prepared_rows;
            memory: memory,
            region: region,
            capacity: PreparedSqlRowsCapacity { outputs: 1, rows_per_output: 3 },
        }
        .map_err(SqlError::Memory)?,
    );
    let buffers = Arc::new(
        memory
            .buffers(region, 3, Bytes::new(32))
            .map_err(SqlError::Memory)?,
    );
    let statement =
        sql! { prepared_statement; pool: statement_pool, text("SELECT 'coffee' AS drink"); }
            .map_err(SqlError::PreparedStatement)?;
    let batch = sql! { prepared_batch; pool: batch_pool, statement(statement); }
        .map_err(SqlError::PreparedStatement)?;
    let program = sql! {
        atomic_batch;
        client: client,
        batch: batch,
        column: "drink".into(),
        kind: PreparedSqlBytesKind::Text,
        rows: Arc::clone(&rows),
        buffers: Arc::clone(&buffers),
    };
    let fixture_frames = client_frames(&memory)?;
    let retained_frames = || fixture_frames.try_clone().map_err(SqlError::Memory);
    let held = checkout.reserve([1], [0]).map_err(SqlError::Memory)?;
    let environment = Arc::new(());
    assert!(matches!(
        program
            .run_with_frames(Arc::clone(&environment), retained_frames()?)
            .await,
        Exit::Fail(SqlError::Memory(
            effect::memory::MemoryError::CapacityExceeded {
                resource: 0,
                requested: 1,
                available: 0,
                control: false
            }
        ))
    ));
    drop(held);
    let result = success(
        program
            .run_with_frames(Arc::clone(&environment), retained_frames()?)
            .await,
    )?;
    assert!(result.iter().any(|item| {
        item.value
            .as_ref()
            .right()
            .is_some_and(|row| row.as_slice() == b"coffee")
    }));
    assert!(matches!(
        program
            .run_with_frames(Arc::clone(&environment), retained_frames()?)
            .await,
        Exit::Fail(SqlError::Consumed)
    ));
    drop(result);
    drop(program);
    let statement =
        sql! { prepared_statement; pool: statement_pool, text("SELECT 'tea' AS drink"); }
            .map_err(SqlError::PreparedStatement)?;
    let batch = sql! { prepared_batch; pool: batch_pool, statement(statement); }
        .map_err(SqlError::PreparedStatement)?;
    let (program, demand) = client.batch_bytes_into_rows_atomic_with_frames(
        batch,
        "drink".into(),
        PreparedSqlBytesKind::Text,
        rows,
        Arc::clone(&buffers),
    );
    let frame_layout = demand.maximum_layout().map_err(SqlError::Memory)?;
    // Root origin/output/store and ordinary entry/restore/invoke are outside SQL demand.
    let frames = (|| {
        RunFrames::new(
            memory.frames(region, demand.work_frames() + 6, frame_layout)?,
            memory.frames(region, 8, frame_layout)?,
        )?
        .with_cancellation(&memory, region, 1, 0)
    })()
    .map_err(SqlError::Memory)?;
    let held = checkout.reserve([1], [0]).map_err(SqlError::Memory)?;
    let execution = frames.try_clone().map_err(SqlError::Memory)?;
    assert!(matches!(
        program
            .run_with_frames(Arc::clone(&environment), execution)
            .await,
        Exit::Fail(SqlError::Memory(
            effect::memory::MemoryError::CapacityExceeded {
                resource: 0,
                requested: 1,
                available: 0,
                control: false
            }
        ))
    ));
    drop(held);
    let execution = frames.try_clone().map_err(SqlError::Memory)?;
    let result = success(
        program
            .run_with_frames(Arc::clone(&environment), execution)
            .await,
    )?;
    assert!(result.iter().any(|item| {
        item.value
            .as_ref()
            .right()
            .is_some_and(|row| row.as_slice() == b"tea")
    }));
    drop(result);
    drop(program);
    assert_eq!(frames.usage().work.active, 0);
    assert!(sql! { prepared_batch; pool: batch_pool, }.is_ok());
    let query_rows = Arc::new(
        sql! {
            prepared_rows;
            memory: memory,
            region: region,
            capacity: PreparedSqlRowsCapacity { outputs: 1, rows_per_output: 1 },
        }
        .map_err(SqlError::Memory)?,
    );
    let query = sql! {
        atomic_query;
        client: client,
        statement: sql! { text: "SELECT 'water' AS drink", }?,
        column: "drink".into(),
        kind: PreparedSqlBytesKind::Text,
        rows: Arc::clone(&query_rows),
        buffers: Arc::clone(&buffers),
    };
    let held = checkout.reserve([1], [0]).map_err(SqlError::Memory)?;
    assert!(matches!(
        query
            .run_with_frames(Arc::clone(&environment), retained_frames()?)
            .await,
        Exit::Fail(SqlError::Memory(
            effect::memory::MemoryError::CapacityExceeded {
                resource: 0,
                requested: 1,
                available: 0,
                control: false
            }
        ))
    ));
    drop(held);
    let result = success(
        query
            .run_with_frames(Arc::clone(&environment), retained_frames()?)
            .await,
    )?;
    assert_eq!(
        result.as_slice().first().map(|lease| lease.as_slice()),
        Some(b"water".as_slice())
    );
    assert!(matches!(
        query
            .run_with_frames(Arc::clone(&environment), retained_frames()?)
            .await,
        Exit::Fail(SqlError::Memory(_))
    ));
    drop(result);
    assert!(matches!(
        query
            .run_with_frames(Arc::clone(&environment), retained_frames()?)
            .await,
        Exit::Fail(SqlError::Consumed)
    ));
    let (query, demand) = client.query_bytes_into_rows_atomic_with_frames(
        sql! { text: "SELECT 'juice' AS drink", }?,
        "drink".into(),
        PreparedSqlBytesKind::Text,
        query_rows,
        buffers,
    );
    let frame_layout = demand.maximum_layout().map_err(SqlError::Memory)?;
    // Root origin/output/store and ordinary entry/restore/invoke are outside SQL demand.
    let frames = (|| {
        RunFrames::new(
            memory.frames(region, demand.work_frames() + 6, frame_layout)?,
            memory.frames(region, 8, frame_layout)?,
        )?
        .with_cancellation(&memory, region, 1, 4)
    })()
    .map_err(SqlError::Memory)?;
    let _memory = memory.seal();
    let held = checkout.reserve([1], [0]).map_err(SqlError::Memory)?;
    let execution = frames.try_clone().map_err(SqlError::Memory)?;
    assert!(matches!(
        query
            .run_with_frames(Arc::clone(&environment), execution)
            .await,
        Exit::Fail(SqlError::Memory(
            effect::memory::MemoryError::CapacityExceeded {
                resource: 0,
                requested: 1,
                available: 0,
                control: false
            }
        ))
    ));
    drop(held);
    let execution = frames.try_clone().map_err(SqlError::Memory)?;
    let result = success(query.run_with_frames(environment, execution).await)?;
    assert_eq!(
        result.as_slice().first().map(|lease| lease.as_slice()),
        Some(b"juice".as_slice())
    );
    assert_eq!(frames.usage().work.active, 0);
    database.close().await
    })
}

/// Normal buffered queries preserve multi-result ordering and non-atomic SQL
/// effects even when bounded staging or the first asynchronous decoder fails.
#[test]
#[expect(
    clippy::too_many_lines,
    reason = "verifies staging, escaped output authority, failure, overflow, and late error contracts"
)]
fn normal_query_stages_before_decoding_and_retains_output_authority() -> Result<(), SqlError> {
    run_async(async {
    use effect::memory::{MemoryError, RegionId};
    use std::sync::atomic::{AtomicUsize, Ordering};
    let memory = decoder_memory()?;
    // Stage/decode needs 7920 bytes, rounded up to the fixture frame alignment.
    let query_layout = std::alloc::Layout::from_size_align(7920, std::mem::align_of::<u128>())
        .map_err(|_| SqlError::Memory(MemoryError::InvalidLayout))?;
    let frames = effect::memory::RunFrames::new(
        memory
            .frames(RegionId(0), 15 + 2 + 4, query_layout)
            .map_err(SqlError::Memory)?,
        memory
            .frames(RegionId(0), 8, query_layout)
            .map_err(SqlError::Memory)?,
    )
    .and_then(|frames| frames.with_cancellation(&memory, RegionId(0), 4, 4))
    .map_err(SqlError::Memory)?;
    let execution = row_execution::empty(&memory).map_err(SqlError::Memory)?;
    let recipes = memory
        .frames(
            RegionId(0),
            8,
            std::alloc::Layout::from_size_align(4096, 8)
                .map_err(|_| SqlError::Memory(MemoryError::InvalidLayout))?,
        )
        .map_err(SqlError::Memory)?;
    let database = Database::open(recipes).await?;
    effect_sql::sqlx::query("CREATE TABLE staged (value INTEGER)")
        .execute(&database.pool)
        .await?;
    let env = Arc::new(database.client.clone());
    let query_memory = query_memory::<i64>(&memory, 2)?;
    let decode = || {
        row! {capacity(memory,RegionId(0),1,execution);native_column::<i64,SqlClient>(0)?}
            .map_err(SqlError::Memory)
    };
    let calls = Arc::new(AtomicUsize::new(0));
    let selected = calls.clone();
    let read = sql! {query;client:database.client,memory:&query_memory,
        statement:move||{selected.fetch_add(1,Ordering::SeqCst);sql!{text:"SELECT 1 AS value; SELECT 2 AS value",}},decoder:decode()?,
    };
    let rows = success(
        read.run_with_frames(env.clone(), frames.try_clone().map_err(SqlError::Memory)?)
            .await,
    )?;
    assert_eq!(rows.as_slice(), &[1, 2]);
    let refused = read
        .run_with_frames(env.clone(), frames.try_clone().map_err(SqlError::Memory)?)
        .await;
    assert!(matches!(
        refused,
        Exit::Fail(SqlError::Memory(MemoryError::NoSlot))
    ));
    assert_eq!(
        calls.load(Ordering::SeqCst),
        1,
        "escaped output blocks admission before factory/provider work"
    );
    drop(rows);
    let rows = success(
        read.run_with_frames(env.clone(), frames.try_clone().map_err(SqlError::Memory)?)
            .await,
    )?;
    assert_eq!(rows.into_iter().collect::<Vec<_>>(), vec![1, 2]);
    drop(read);
    let fail:RowDecoder<i64,SqlClient>=row!{capacity(memory,RegionId(0),1,execution);
        effect::effect_try_future!{body:|_|async{tokio::task::yield_now().await;Err::<(),RowError>(RowError::InvalidDecoder)},on_error:core::convert::identity,}?;
        0_i64
    }.map_err(SqlError::Memory)?;
    let failing = sql! {query;client:database.client,memory:&query_memory,
        statement:||sql!{text:"SELECT 1 AS value; INSERT INTO staged VALUES (7)",},decoder:fail,
    };
    let outcome = failing
        .run_with_frames(env.clone(), frames.try_clone().map_err(SqlError::Memory)?)
        .await;
    assert!(matches!(
        outcome,
        Exit::Fail(SqlError::Decode(RowError::InvalidDecoder))
    ));
    drop(failing);
    let (count,): (i64,) = effect_sql::sqlx::query_as("SELECT count(*) FROM staged")
        .fetch_one(&database.pool)
        .await?;
    assert_eq!(
        count, 1,
        "later SQL executes before the first decoder is called"
    );
    let overflow = sql! {query;client:database.client,memory:&query_memory,
        statement:||sql!{text:"SELECT 1; SELECT 2; SELECT 3; INSERT INTO staged VALUES (8)",},decoder:decode()?,
    };
    assert!(matches!(
        overflow
            .run_with_frames(env.clone(), frames.try_clone().map_err(SqlError::Memory)?)
            .await,
        Exit::Fail(SqlError::RowLimit { limit: 2 })
    ));
    drop(overflow);
    let (count,): (i64,) = effect_sql::sqlx::query_as("SELECT count(*) FROM staged")
        .fetch_one(&database.pool)
        .await?;
    assert_eq!(count, 2, "staging overflow still drains later statements");
    let late_error = sql! {query;client:database.client,memory:&query_memory,
        statement:||sql!{text:"SELECT 1; SELECT 2; SELECT 3; INSERT INTO missing_table VALUES (9)",},decoder:decode()?,
    };
    assert!(
        matches!(
            late_error.run_with_frames(env, frames).await,
            Exit::Fail(SqlError::Provider(_))
        ),
        "late native failure must remain primary after staging overflow"
    );
    drop(late_error);
    database.close().await
    })
}
