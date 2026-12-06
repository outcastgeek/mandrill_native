//! Owned query rows sharing immutable column snapshots and retaining their value backing.
//!
//! Borrowed values cannot outlive the row reference, while cloned owned cells
//! retain any prepared byte allocations needed by their text or blob projections.

use crate::prepared_rows::metadata::ColumnStorage;
#[cfg(feature = "any")]
use sqlx_core::{HashMap, ext::ustr::UStr};
#[cfg(feature = "any")]
use std::sync::Arc;

use sqlx_core::{column::ColumnIndex, error::Error, impl_column_index_for_row, row::Row};

use crate::{
    Turso, TursoColumn, TursoValue, TursoValueRef,
    prepared_rows::{RowValues, metadata::Owner},
};

#[derive(Clone)]
/// Own row cells either as a native heap vector or a retained prepared row slot.
enum Values {
    Native(Vec<TursoValue>),
    Prepared(Owner<RowValues>),
}
impl std::fmt::Debug for Values {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(&**self, f)
    }
}
impl Default for Values {
    fn default() -> Self {
        Self::Native(Vec::new())
    }
}
impl std::ops::Deref for Values {
    type Target = [TursoValue];
    fn deref(&self) -> &[TursoValue] {
        match self {
            Self::Native(v) => v,
            Self::Prepared(v) => &v.values,
        }
    }
}

/// Row returned from a Turso query
#[derive(Clone, Debug, Default)]
pub struct TursoRow {
    /// Immutable shared column snapshot used for name and ordinal lookup.
    columns: ColumnStorage,
    /// Owned cell backing kept live for every borrowed value reference.
    values: Values,
}

impl TursoRow {
    /// Borrowed name lookup with the same case/duplicate/external-map semantics
    /// as `SQLx` `ColumnIndex`, without allocating an error when the name is absent.
    #[must_use]
    pub fn column_index(&self, name: &str) -> Option<usize> {
        self.columns.index(name)
    }

    /// Creates a row from column metadata and values
    #[must_use]
    pub fn new(columns: Vec<TursoColumn>, values: Vec<TursoValue>) -> Self {
        let columns = ColumnStorage::ordinary(columns);

        Self {
            columns,
            values: Values::Native(values),
        }
    }

    /// Attach native-owned cells to a previously captured immutable column snapshot.
    pub(crate) const fn with_shared_columns(
        columns: ColumnStorage,
        values: Vec<TursoValue>,
    ) -> Self {
        Self {
            columns,
            values: Values::Native(values),
        }
    }

    /// Publish a prepared row while retaining both metadata and cell backing owners.
    pub(crate) const fn prepared(columns: ColumnStorage, values: Owner<RowValues>) -> Self {
        Self {
            columns,
            values: Values::Prepared(values),
        }
    }

    #[cfg(feature = "any")]
    /// Retain the `SQLx` Any name map for this row's immutable metadata.
    pub(crate) fn column_names(&self) -> Arc<HashMap<UStr, usize>> {
        self.columns.column_names()
    }
}

impl Row for TursoRow {
    type Database = Turso;

    fn columns(&self) -> &[TursoColumn] {
        &self.columns
    }

    fn try_get_raw<I>(&self, index: I) -> Result<TursoValueRef<'_>, Error>
    where
        I: ColumnIndex<Self>,
    {
        let index = index.index(self)?;
        self.values
            .get(index)
            .map(TursoValueRef::new)
            .ok_or(Error::ColumnIndexOutOfBounds {
                len: self.values.len(),
                index,
            })
    }
}

impl_column_index_for_row!(TursoRow);

impl ColumnIndex<TursoRow> for str {
    fn index(&self, row: &TursoRow) -> Result<usize, Error> {
        row.columns
            .index(self)
            .ok_or_else(|| Error::ColumnNotFound(self.to_owned()))
    }
}
