//! Prepared statement metadata retaining SQL text, shared result columns, and optional native handles.

#[cfg(feature = "any")]
use sqlx_core::{HashMap, ext::ustr::UStr};
use std::fmt;
#[cfg(feature = "any")]
use std::sync::Arc;

use either::Either;
use sqlx_core::{
    column::ColumnIndex,
    impl_statement_query,
    sql_str::{AssertSqlSafe, SqlSafeStr, SqlStr},
    statement::Statement,
};

use crate::{Turso, TursoArguments, TursoColumn, TursoTypeInfo};

/// Prepared Turso statement metadata
#[derive(Clone)]
pub struct TursoStatement {
    /// Owned SQL retained for execution and statement-cache identity.
    sql: SqlStr,
    /// Native parameter slot count when preparation supplied it.
    parameters: Option<usize>,
    /// Immutable shared result metadata captured during preparation.
    columns: crate::prepared_rows::metadata::ColumnStorage,
    /// Optional native prepared handle retained for statement reuse.
    raw: Option<turso::Statement>,
}

impl TursoStatement {
    /// Creates statement metadata for a SQL string
    pub fn new(sql: impl Into<String>) -> Self {
        let columns = crate::prepared_rows::metadata::ColumnStorage::default();

        Self {
            sql: AssertSqlSafe(sql.into()).into_sql_str(),
            parameters: None,
            columns,
            raw: None,
        }
    }

    /// Retain a prepared native handle together with its SQL and shared result metadata.
    pub(crate) fn with_raw(
        sql: SqlStr,
        columns: Vec<TursoColumn>,
        parameters: Option<usize>,
        raw: turso::Statement,
    ) -> Self {
        let columns = crate::prepared_rows::metadata::ColumnStorage::ordinary(columns);

        Self {
            sql,
            parameters,
            columns,
            raw: Some(raw),
        }
    }

    /// Clone the retained native statement handle when this metadata represents native preparation.
    pub(crate) fn raw(&self) -> Option<turso::Statement> {
        self.raw.clone()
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
            .field("parameters", &self.parameters)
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
        self.parameters.map(Either::Right)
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
