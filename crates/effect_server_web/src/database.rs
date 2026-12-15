//! Optional safe diagnostics over the existing SQLx/Turso capability.
//!
//! No database, replica worker or sampler is acquired here. Native SQL sessions own
//! leases and cleanup. Only fields supported by this workspace's native sync provider
//! are projected; revision strings, URLs, credentials and failure details are excluded.

use crate::{effect_fail, effect_future, effect_map};
use effect::{Effect, EffectConstruction, Exit, effect};
use effect_sql::sql;
use effect_sql::{SqlClient, SqlError};
use std::sync::Arc;

/// Immutable supported native sync counters and explicit Unix-second timestamps.
/// Missing timestamps remain absent; unsupported replica-attempt metadata is not invented.
#[derive(Clone, Copy, Debug)]
#[must_use]
pub struct SyncObservation {
    /// Native signed change-data-capture count, retaining provider sentinel values.
    pub cdc_operations: i64,
    /// Native main write-ahead-log size in bytes.
    pub main_wal_bytes: u64,
    /// Native revert write-ahead-log size in bytes.
    pub revert_wal_bytes: u64,
    /// Native total network bytes sent.
    pub network_sent_bytes: usize,
    /// Native total network bytes received.
    pub network_received_bytes: usize,
    /// Native last pull acknowledgment in Unix seconds, when reported.
    pub last_pull_unix_seconds: Option<i64>,
    /// Native last push acknowledgment in Unix seconds, when reported.
    pub last_push_unix_seconds: Option<i64>,
}
/// Execute the named native SQL readiness query through the supplied existing
/// client. Backend/decode/cleanup failures retain their typed SQL outcome channels.
#[expect(
    clippy::result_large_err,
    reason = "the statement factory retains the owned native SQL error"
)]
pub fn readiness<R: Send + Sync + 'static>(client: &SqlClient) -> Effect<bool, SqlError, R> {
    let storage = match client.construction::<R>() {
        Ok(storage) => storage,
        Err(error) => return effect_fail! { error: SqlError::Memory(error), },
    };
    effect_map! {
        storage: &storage,
        program: sql! { scalar; client: client, statement: || sql! { text: "SELECT 1", }, },
        map: |value: i64| value == 1,
    }
}
/// Execute the fixed readiness statement with the selected session and row backing.
#[expect(
    clippy::result_large_err,
    reason = "prepared statement and row projection retain the owned SQL and row errors"
)]
pub fn readiness_prepared<R: Send + Sync + 'static>(
    client: &SqlClient,
) -> Effect<bool, SqlError, R> {
    let storage = match client.construction::<R>() {
        Ok(storage) => storage,
        Err(error) => return effect_fail! { error: SqlError::Memory(error), },
    };
    let inner_storage = match storage.try_clone() {
        Ok(storage) => storage,
        Err(error) => return Effect::construction_refused(&storage, error),
    };
    let decoder = effect_sql::row! {
        project: |row| effect_sql::native_column_ref::<i64>(row, "ready"),
    };
    effect! {
        bind;
        storage: &storage,
        program: sql! { first_prepared; client: client,
            statement: || sql! { text: "SELECT 1 AS ready", }, decoder: decoder,
        },
        body: move |row| {
            row.map_or_else(
                || effect_fail! { storage: &inner_storage, error: SqlError::RowAbsent, },
                |value| effect::effect_sync! { storage: &inner_storage, body: move || value == 1, },
            )
        },
    }
}
/// Borrow sync statistics under one existing SQL session and release its native lease.
///
/// Non-sync configurations return the actual provider's typed unsupported error
/// rather than fabricated zero stats.
pub fn sync<R: Send + Sync + 'static>(client: &SqlClient) -> Effect<SyncObservation, SqlError, R> {
    let storage = match client.construction::<R>() {
        Ok(storage) => storage,
        Err(error) => return effect_fail! { error: SqlError::Memory(error), },
    };
    sql! {
        session;
        client: client,
        body: move |session| {
            sql! {
                native;
                client: session,
                storage: &storage,
                body: |connection| {
                    Box::pin(async move {
                        let stats = connection.sync_stats().await.map_err(SqlError::Provider)?;
                        Ok(SyncObservation {
                            cdc_operations: stats.cdc_operations,
                            main_wal_bytes: stats.main_wal_size,
                            revert_wal_bytes: stats.revert_wal_size,
                            network_sent_bytes: stats.network_sent_bytes,
                            network_received_bytes: stats.network_received_bytes,
                            last_pull_unix_seconds: stats.last_pull_unix_time,
                            last_push_unix_seconds: stats.last_push_unix_time,
                        })
                    })
                },
            }
        },
    }
}
/// Collect a selected native observation and invoke application-owned Effect
/// presentation. Labels/locale/errors remain application policy; no request is retained.
pub fn sync_panel<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    storage: &EffectConstruction<R, E>,
    client: &SqlClient,
    inject: impl Fn(SqlError) -> E + Send + Sync + 'static,
    present: impl Fn(SyncObservation) -> Effect<A, E, R> + Send + Sync + 'static,
) -> Effect<A, E, R> {
    let observation = sync(client);
    let callbacks = match storage.capture((inject, present)) {
        Ok(callbacks) => callbacks,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let on_storage = match storage.try_clone() {
        Ok(storage) => storage,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    effect_future! {
        exit_with_context;
        storage: storage,
        body: move |environment, context| {
            let observation = observation.try_clone_recipe();
            let callbacks = callbacks.try_clone();
            let on_storage = on_storage.try_clone();
            async move {
                let on_storage = match on_storage {
                    Ok(storage) => storage,
                    Err(error) => return Exit::Die(effect::Defect::from(error)),
                };
                let observation = match observation {
                    Ok(observation) => observation,
                    Err(error) => return Exit::Fail(on_storage.capacity_error(error)),
                };
                let callbacks = match callbacks {
                    Ok(callbacks) => callbacks,
                    Err(error) => return Exit::Fail(on_storage.capacity_error(error)),
                };
                let (inject, present) = callbacks.value();
                match effect! {
                    run_in_context;
                    context: context,
                    program: observation,
                    environment: Arc::clone(&environment),
                }
                .await
                .map_error(inject)
                {
                    Exit::Success(stats) => {
                        effect! {
                            run_in_context;
                            context: context,
                            program: present(stats),
                            environment: environment,
                        }
                        .await
                    }
                    Exit::Fail(error) => Exit::Fail(error),
                    Exit::Die(defect) => Exit::Die(defect),
                    Exit::Interrupted => Exit::Interrupted,
                    Exit::FinalizationFailed(failure) => Exit::FinalizationFailed(failure),
                }
            }
        },
    }
}
