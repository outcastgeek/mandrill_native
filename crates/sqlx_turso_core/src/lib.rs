//! Core `SQLx` adapter types for the Rust Turso database engine
//!
//! This crate owns the [`Turso`] `SQLx` database marker, connection options, runtime trait
//! implementations, value/row/type metadata, transactions, pools, migrations, optional `Any`
//! support, and macro metadata hooks. Most applications should depend on the `sqlx-turso`
//! facade instead of this crate directly.

use sqlx_core::impl_acquire;
#[cfg(feature = "any")]
/// Runtime-generic `SQLx` Any dispatch for Turso.
mod any;
/// Ordered SQL binding storage and native value conversion.
mod arguments;
/// Result column names, ordinals, and declared types.
mod column;
/// Native handle ownership and deferred `SQLx` rollback state.
mod connection;
/// `SQLx` database marker and associated adapter types.
mod database;
/// Native database initialization from typed connection options.
mod driver;
/// Structured native causes and redacted `SQLx` errors.
mod error;
/// Native query streams, batches, and prepared cursor capture.
mod executor;
/// Integration contracts for optional native database features.
mod features;
#[cfg(feature = "migrate")]
/// Known database and sidecar paths for cleanup.
mod lifecycle;
/// Checked-query description and Rust type matching.
mod macros;
#[cfg(feature = "migrate")]
/// `SQLx` migration journal and lock implementation.
mod migrate;
/// Typed local, sync, IO, and encryption configuration.
mod options;
/// Turso pool aliases and executor bounds.
mod pool;
/// Prepared allocator-backed row and metadata storage.
mod prepared_rows;
/// Statement completion metadata and accumulation.
mod query_result;
/// Owned native/prepared cells and shared column snapshots.
mod row;
/// SQL and result metadata retaining native prepared statements.
mod statement;
#[cfg(feature = "migrate")]
/// Process-scoped databases for `SQLx` test contexts.
mod testing;
/// `SQLx` transaction and savepoint coordination.
mod transaction;
/// Type name ownership and decoder affinity matching.
mod type_info;
/// Native/prepared storage values and Rust codecs.
mod value;

#[cfg(feature = "any")]
pub use any::{TURSO_ANY_DRIVER, install_turso_any_driver};
pub use arguments::TursoArguments;
pub use column::TursoColumn;
pub use connection::{TursoConnection, TursoNativeTransaction};
pub use database::Turso;
pub use error::{TursoAdapterError, TursoDatabaseError};
pub use executor::{PreparedTursoCursorError, PreparedTursoCursorStream};
pub use macros::{TursoDescribeExt, TursoTypeChecking};
pub use options::{
    TursoConnectOptions, TursoDatabaseTarget, TursoEncryptionOptions, TursoExperimentalFeature,
    TursoExperimentalFeatures, TursoIo, TursoMemoryId, TursoSyncOptions,
};
pub use pool::{TursoExecutor, TursoPool, TursoPoolOptions};
pub use prepared_rows::{
    PreparedTursoCursorReservation, PreparedTursoRowError, PreparedTursoRowMemoryError,
    PreparedTursoRowReservation, PreparedTursoRowsCapacity, PreparedTursoRowsDemand,
    PreparedTursoRowsPool,
};
pub use query_result::TursoQueryResult;
pub use row::TursoRow;
pub use statement::TursoStatement;
pub use transaction::{TursoTransaction, TursoTransactionManager, TursoTransactionMode};
pub use type_info::TursoTypeInfo;
pub use value::{TursoValue, TursoValueRef};

#[cfg(feature = "migrate")]
pub use sqlx_core::migrate::{Migrate, MigrateDatabase, Migration, MigrationType};

impl_acquire!(Turso, TursoConnection);
