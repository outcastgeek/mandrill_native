//! Immutable result-column metadata and `SQLx` name/ordinal indexing.

#[cfg(feature = "any")]
use std::sync::Arc;

#[cfg(feature = "any")]
use sqlx_core::{HashMap, ext::ustr::UStr};
use sqlx_core::{column::Column, impl_column_index_for_statement};

use crate::{Turso, TursoTypeInfo};

/// Column metadata for a Turso result set
#[derive(Clone, Debug)]
#[cfg_attr(feature = "offline", derive(serde::Deserialize, serde::Serialize))]
pub struct TursoColumn {
    /// Zero-based native result position of this column.
    ordinal: usize,
    /// Immutable owned or prepared-backed column name.
    name: crate::prepared_rows::metadata::ColumnName,
    /// Declared type metadata used to validate Rust decoding compatibility.
    type_info: TursoTypeInfo,
}

impl TursoColumn {
    /// Creates column metadata
    pub fn new(ordinal: usize, name: impl Into<String>, type_info: TursoTypeInfo) -> Self {
        Self {
            ordinal,
            name: crate::prepared_rows::metadata::ColumnName::ordinary(name.into()),
            type_info,
        }
    }

    /// Copy SDK column names and map absent declared types to `NULL` metadata.
    pub(crate) fn from_turso(ordinal: usize, column: &turso::Column) -> Self {
        let type_info = column
            .decl_type()
            .map_or(TursoTypeInfo::NULL, TursoTypeInfo::from_borrowed_name);

        Self::new(ordinal, column.name().to_owned(), type_info)
    }
    /// Install already captured name/type owners without allocating a second metadata representation.
    pub(crate) const fn from_prepared(
        ordinal: usize,
        _column: &turso::Column,
        name: crate::prepared_rows::metadata::ColumnName,
        type_info: TursoTypeInfo,
    ) -> Self {
        Self {
            ordinal,
            name,
            type_info,
        }
    }
}

impl Column for TursoColumn {
    type Database = Turso;

    fn ordinal(&self) -> usize {
        self.ordinal
    }

    fn name(&self) -> &str {
        self.name.as_str()
    }

    fn type_info(&self) -> &TursoTypeInfo {
        &self.type_info
    }
}

#[cfg(feature = "any")]
/// Build a shared name map for `SQLx` Any; the last duplicate name determines its ordinal.
pub fn collect_column_names(columns: &[TursoColumn]) -> Arc<HashMap<UStr, usize>> {
    let mut column_names = HashMap::with_capacity(columns.len());

    for column in columns {
        let name = column.name();
        if let Some(ordinal) = column_names.get_mut(name) {
            *ordinal = column.ordinal();
        } else {
            column_names.insert(UStr::Shared(Arc::from(name)), column.ordinal());
        }
    }

    Arc::new(column_names)
}

impl_column_index_for_statement!(TursoStatement);

use crate::statement::TursoStatement;
