//! Fixed, move-only batches of prepared SQL statements.
use crate::{
    PreparedSqlRows, PreparedSqlRowsBuilder, PreparedSqlRowsCapacity, PreparedSqlRowsPool,
    PreparedSqlStatement, SqlError, SqlStatement, statement::MaterializationCharge,
};
use effect::memory::{Admission, Bytes, MemoryError, PreparedMemory, RegionId};

/// Explicit batch concurrency and retained statements per batch.
#[derive(Clone, Copy, Debug)]
pub struct PreparedSqlBatchCapacity {
    /// Simultaneously retained builders and batches.
    pub batches: usize,
    /// Maximum statements in each batch.
    pub statements_per_batch: usize,
}
impl PreparedSqlBatchCapacity {
    /// Actual region vector demand; statement backing, caller `Arc` and allocator
    /// overhead/rounding are separately owned.
    ///
    /// # Errors
    /// Returns a memory error if the requested batch storage layout or byte count overflows.
    pub fn demand(self) -> Result<Bytes, MemoryError> {
        PreparedSqlRowsCapacity {
            outputs: self.batches,
            rows_per_output: self.statements_per_batch,
        }
        .demand::<BatchEntry>()
    }

    /// Exact worst-case partition bytes (including allocator headers and alignment slack)
    /// for preparing this batch pool in one shared region.
    ///
    /// # Errors
    /// Returns a memory error if the batch storage layout or combined partition byte count overflows.
    pub fn partition_demand(self) -> Result<Bytes, MemoryError> {
        PreparedSqlRowsCapacity {
            outputs: self.batches,
            rows_per_output: self.statements_per_batch,
        }
        .partition_demand::<BatchEntry>()
    }
}
/// Startup-prepared batch vectors, distinct from statement storage.
pub struct PreparedSqlBatchPool {
    /// Exclusive fixed vector retaining batch entries or their builder state.
    rows: PreparedSqlRowsPool<BatchEntry>,
}
/// Exclusive batch builder.
pub struct PreparedSqlBatchBuilder {
    /// Exclusive fixed vector retaining batch entries or their builder state.
    rows: PreparedSqlRowsBuilder<BatchEntry>,
}
/// Ordered owned batch retaining each actual prepared statement.
pub struct PreparedSqlBatch {
    /// Exclusive fixed vector retaining batch entries or their builder state.
    rows: PreparedSqlRows<BatchEntry>,
    /// Whether retained entries have been reversed so `pop` removes them in FIFO order.
    reversed: bool,
}
/// Track each input's prepared source, materialization charge, and eventual native statement.
enum BatchEntry {
    Prepared {
        /// Prepared statement owner kept live through materialized native execution.
        source: PreparedSqlStatement,
        /// Optional preadmitted materialization charge awaiting transfer to native retention.
        charge: Option<MaterializationCharge>,
    },
    Materialized(SqlStatement),
}
/// One output item, retaining the producing statement's position.
pub struct PreparedSqlBatchItem<A> {
    /// Zero-based input statement index.
    pub statement_index: usize,
    /// Native statement result metadata or a decoded row.
    pub value: either::Either<sqlx::TursoQueryResult, A>,
}
impl PreparedSqlBatchPool {
    /// Requested region vector bytes for `capacity` (excluding allocator overhead).
    ///
    /// # Errors
    /// Returns a memory error if the batch storage layout or combined byte count overflows.
    pub fn storage_bytes(capacity: PreparedSqlBatchCapacity) -> Result<Bytes, MemoryError> {
        capacity.demand()
    }

    /// Exact worst-case partition bytes (including allocator headers and alignment slack)
    /// for preparing `capacity` in one shared region.
    ///
    /// # Errors
    /// Returns a memory error if the batch storage layout or combined partition byte count overflows.
    pub fn partition_demand(capacity: PreparedSqlBatchCapacity) -> Result<Bytes, MemoryError> {
        capacity.partition_demand()
    }

    /// Prepare every batch vector at startup.
    ///
    /// # Errors
    /// Returns a memory error if the batch layout is invalid or the selected region cannot prepare every vector.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedSqlBatchCapacity,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            rows: crate::sql! { prepared_rows; memory: memory, region: region, capacity: PreparedSqlRowsCapacity { outputs: capacity.batches, rows_per_output: capacity.statements_per_batch }, }?,
        })
    }
    /// Couple each batch vector slot to one Slots work unit. Contained
    /// statements may independently select their own admission.
    ///
    /// # Errors
    /// Returns `MemoryError::UnsupportedRunContract` unless the admission resource uses slot units.
    pub fn with_admission(mut self, admission: Admission<'static, 1>) -> Result<Self, MemoryError> {
        self.rows = self.rows.with_admission(admission)?;
        Ok(self)
    }
    /// Claim one actual empty batch vector.
    ///
    /// # Errors
    /// Returns a memory error if vector checkout or the selected work admission refuses capacity.
    pub fn reserve(&self) -> Result<PreparedSqlBatchBuilder, MemoryError> {
        Ok(PreparedSqlBatchBuilder {
            rows: self.rows.reserve()?,
        })
    }
}
impl PreparedSqlBatchBuilder {
    /// Retain one statement or return the original when full.
    ///
    /// # Errors
    /// Returns the original statement unchanged when the batch vector has no remaining capacity.
    pub fn try_push(
        &mut self,
        statement: PreparedSqlStatement,
    ) -> Result<(), PreparedSqlStatement> {
        self.rows
            .try_push_mapped(statement, |source| BatchEntry::Prepared {
                source,
                charge: None,
            })
    }
    /// Number of retained statements.
    #[must_use]
    pub fn len(&self) -> usize {
        self.rows.len()
    }
    /// Whether the batch is empty.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.rows.is_empty()
    }
    /// Maximum statements in this actual vector.
    #[must_use]
    pub fn capacity(&self) -> usize {
        self.rows.capacity()
    }
    /// Transfer the same actual vector and statement owners.
    #[must_use]
    pub fn finish(self) -> PreparedSqlBatch {
        PreparedSqlBatch {
            rows: self.rows.finish(),
            reversed: false,
        }
    }
}
impl PreparedSqlBatch {
    /// Number of retained statements.
    #[must_use]
    pub fn len(&self) -> usize {
        self.rows.len()
    }
    /// Whether the batch is empty.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.rows.is_empty()
    }
    /// Restore insertion order if entries were previously reversed for FIFO consumption.
    fn restore_order(&mut self) {
        if self.reversed {
            self.rows.reverse();
            self.reversed = false;
        }
    }
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Reserve every unclaimed charge; on refusal release all charges so retry is coherent.
    pub(crate) fn reserve_materializations(&mut self) -> Result<(), SqlError> {
        self.restore_order();
        let result = self.reserve_unclaimed_materializations();
        if result.is_err() {
            for index in 0..self.rows.len() {
                if let Some(BatchEntry::Prepared { charge, .. }) = self.rows.get_mut(index) {
                    *charge = None;
                }
            }
        }
        result
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Acquire only missing materialization charges in input order.
    fn reserve_unclaimed_materializations(&mut self) -> Result<(), SqlError> {
        for index in 0..self.rows.len() {
            let entry = self
                .rows
                .get_mut(index)
                .ok_or(SqlError::Memory(MemoryError::InvalidLayout))?;
            if let BatchEntry::Prepared { source, charge } = entry
                && charge.is_none()
            {
                *charge = source.reserve_materialization()?;
            }
        }
        Ok(())
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Admit materialization for the whole batch before converting any statement.
    pub(crate) fn materialize_all(&mut self) -> Result<(), SqlError> {
        self.reserve_materializations()?;
        self.materialize_reserved_all()
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    /// Convert admitted entries in order, moving source ownership into native statement retention.
    pub(crate) fn materialize_reserved_all(&mut self) -> Result<(), SqlError> {
        self.restore_order();
        for index in 0..self.rows.len() {
            let entry = self
                .rows
                .get_mut(index)
                .ok_or(SqlError::Memory(MemoryError::InvalidLayout))?;
            if let BatchEntry::Prepared { source, charge } = entry {
                let native = source.materialize_reserved(charge.take())?;
                let old = std::mem::replace(entry, BatchEntry::Materialized(native));
                match (old, entry) {
                    (BatchEntry::Prepared { source, .. }, BatchEntry::Materialized(native)) => {
                        native.retention.prepared_source = Some(source);
                    }
                    _ => return Err(SqlError::Memory(MemoryError::UnsupportedRunContract)),
                }
            }
        }
        Ok(())
    }
    /// Move out the first materialized statement in O(1) amortized time; an unmaterialized entry produces no statement.
    pub(crate) fn take_first(&mut self) -> Option<SqlStatement> {
        if !self.reversed {
            self.rows.reverse();
            self.reversed = true;
        }
        match self.rows.pop()? {
            BatchEntry::Materialized(native) => Some(native),
            BatchEntry::Prepared { .. } => None,
        }
    }
}
impl Drop for PreparedSqlBatch {
    /// Restore insertion order before the underlying vector drains from the back.
    fn drop(&mut self) {
        if self.reversed {
            self.rows.reverse();
        }
    }
}
