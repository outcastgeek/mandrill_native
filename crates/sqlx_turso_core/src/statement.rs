//! Prepared statement metadata retaining SQL text, shared result columns, and optional native handles.

#[cfg(feature = "any")]
use sqlx_core::{HashMap, ext::ustr::UStr};
#[cfg(feature = "any")]
use std::sync::Arc;
use std::{fmt, sync::OnceLock};

use either::Either;
use sqlx_core::{
    column::ColumnIndex,
    impl_statement_query,
    sql_str::{AssertSqlSafe, SqlSafeStr, SqlStr},
    statement::Statement,
};

use crate::{
    Turso, TursoArguments, TursoColumn, TursoTypeInfo, prepared_rows::metadata::ColumnStorage,
};

/// Prepared Turso statement metadata
#[derive(Clone)]
pub struct TursoStatement {
    /// Owned SQL retained for execution and statement-cache identity.
    sql: SqlStr,
    /// Lazily computed native parameter slot count when created from native preparation.
    parameters: Option<OnceLock<Option<usize>>>,
    /// Immutable shared result metadata captured during preparation.
    columns: ColumnStorage,
    /// Optional native prepared handle retained for statement reuse.
    raw: Option<turso::Statement>,
}

impl TursoStatement {
    /// Creates statement metadata for a SQL string
    pub fn new(sql: impl Into<String>) -> Self {
        let columns = ColumnStorage::default();

        Self {
            sql: AssertSqlSafe(sql.into()).into_sql_str(),
            parameters: None,
            columns,
            raw: None,
        }
    }

    /// Retain a prepared native handle together with its SQL and shared result metadata.
    pub(crate) const fn with_raw(
        sql: SqlStr,
        columns: ColumnStorage,
        raw: turso::Statement,
    ) -> Self {
        Self {
            sql,
            parameters: Some(OnceLock::new()),
            columns,
            raw: Some(raw),
        }
    }

    /// Clone the retained native statement handle when this metadata represents native preparation.
    pub(crate) fn raw(&self) -> Option<turso::Statement> {
        self.raw.clone()
    }

    /// Clone both the retained native statement handle and shared column metadata on cache hit.
    pub(crate) fn raw_and_columns(&self) -> Option<(turso::Statement, ColumnStorage)> {
        self.raw.clone().map(|raw| (raw, self.columns.clone()))
    }

    /// Resolve and memoize the native parameter count only when metadata consumers request it.
    fn parameter_count(&self) -> Option<usize> {
        let lock = self.parameters.as_ref()?;
        *lock.get_or_init(|| crate::executor::parameter_count(self.sql.as_str()).ok())
    }

    #[cfg(feature = "any")]
    /// Retain the name map required by `SQLx` Any, constructing it lazily through column storage.
    pub(crate) fn column_names(&self) -> Arc<HashMap<UStr, usize>> {
        self.columns.column_names()
    }
}

impl fmt::Debug for TursoStatement {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TursoStatement")
            .field("sql", &self.sql)
            .field("parameters", &self.parameter_count())
            .field("columns", &self.columns)
            .finish_non_exhaustive()
    }
}

impl Statement for TursoStatement {
    type Database = Turso;

    fn into_sql(self) -> SqlStr {
        self.sql
    }

    fn sql(&self) -> &SqlStr {
        &self.sql
    }

    fn parameters(&self) -> Option<Either<&[TursoTypeInfo], usize>> {
        self.parameter_count().map(Either::Right)
    }

    fn columns(&self) -> &[TursoColumn] {
        &self.columns
    }

    impl_statement_query!(TursoArguments);
}

impl ColumnIndex<TursoStatement> for str {
    fn index(&self, statement: &TursoStatement) -> Result<usize, sqlx_core::error::Error> {
        statement
            .columns
            .index(self)
            .ok_or_else(|| sqlx_core::error::Error::ColumnNotFound(self.to_owned()))
    }
}
