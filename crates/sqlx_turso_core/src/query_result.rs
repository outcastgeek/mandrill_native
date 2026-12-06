//! Native statement completion metadata and `SQLx` batch-result accumulation.

/// Result metadata for a Turso query execution
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct TursoQueryResult {
    /// Native affected-row count accumulated for completed statements.
    rows_affected: u64,
    /// Native row identifier reported by the most recently completed statement.
    last_insert_rowid: i64,
}

impl TursoQueryResult {
    /// Creates query result metadata
    #[must_use]
    pub const fn new(rows_affected: u64, last_insert_rowid: i64) -> Self {
        Self {
            rows_affected,
            last_insert_rowid,
        }
    }

    /// Returns the number of rows affected by the query
    #[must_use]
    pub const fn rows_affected(&self) -> u64 {
        self.rows_affected
    }

    /// Returns the rowid produced by the most recent insert on the connection
    #[must_use]
    pub const fn last_insert_rowid(&self) -> i64 {
        self.last_insert_rowid
    }
}

impl Extend<Self> for TursoQueryResult {
    fn extend<T>(&mut self, iter: T)
    where
        T: IntoIterator<Item = Self>,
    {
        for result in iter {
            self.rows_affected += result.rows_affected;
            self.last_insert_rowid = result.last_insert_rowid;
        }
    }
}
