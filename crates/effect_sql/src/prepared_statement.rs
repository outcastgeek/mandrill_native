//! Region-backed SQL text and explicitly typed binding descriptions.
use crate::{
    SqlError, SqlStatement,
    prepared_rows::{SqlPreparedSlot, validate_slot_admission},
    statement::MaterializationCharge,
};
use effect::memory::{
    Admission, Buffer, Bytes, CapacityUnit, FixedVector, MemoryError, PreparedMemory, RegionId,
    SlotPool, Text,
};
use sqlx::Arguments;
use std::ops::Range;
use std::sync::Arc;

/// Explicit concurrent statements and per-statement storage.
#[derive(Clone, Copy, Debug)]
pub struct PreparedSqlStatementCapacity {
    /// Simultaneous builders or retained statements.
    pub statements: usize,
    /// Maximum UTF-8 SQL bytes per statement.
    pub sql_bytes: usize,
    /// Maximum typed bindings per statement.
    pub bindings: usize,
    /// Maximum combined text/blob binding bytes per statement.
    pub binding_bytes: usize,
}
impl PreparedSqlStatementCapacity {
    /// Region slots, descriptors and payload bytes; excludes allocator overhead,
    /// alignment rounding, outer `Arc` controls and native materialization.
    ///
    /// # Errors
    /// Returns a memory error if a binding layout or combined storage byte count overflows.
    pub fn demand(self) -> Result<Bytes, MemoryError> {
        let descriptors = std::alloc::Layout::array::<Binding>(self.bindings)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let payload = Bytes::new(self.sql_bytes)
            .checked_add(Bytes::new(self.binding_bytes))?
            .checked_add(Bytes::new(descriptors.size()))?;
        SlotPool::<StatementStorage>::storage_bytes(self.statements)?
            .checked_add(payload.checked_mul(self.statements)?)
    }

    /// Exact worst-case partition bytes (including `RegionAllocator::fresh_partition_capacity`
    /// headers and alignment slack) for preparing this statement pool in one shared region.
    ///
    /// # Errors
    /// Returns a memory error if any layout or combined partition byte count overflows.
    pub fn partition_demand(self) -> Result<Bytes, MemoryError> {
        let sql_layout = std::alloc::Layout::array::<u8>(self.sql_bytes)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let bytes_layout = std::alloc::Layout::array::<u8>(self.binding_bytes)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let descriptors_layout = std::alloc::Layout::array::<Binding>(self.bindings)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let per_statement = crate::demand_math::sequential_partition_bytes(sql_layout)?
            .checked_add(crate::demand_math::sequential_partition_bytes(
                bytes_layout,
            )?)?
            .checked_add(crate::demand_math::sequential_partition_bytes(
                descriptors_layout,
            )?)?;
        crate::demand_math::slot_pool_partition_bytes::<StatementStorage>(self.statements)?
            .checked_add(per_statement.checked_mul(self.statements)?)
    }
}
/// A prepared-construction failure; no dynamic error allocation is needed.
#[derive(Clone, Copy, Debug)]
pub enum PreparedSqlStatementError {
    /// Actual backing or arithmetic refusal.
    Memory(
        /// Reason prepared statement construction could not proceed.
        MemoryError,
    ),
    /// Empty or NUL-containing identifier component.
    InvalidIdentifier,
    /// Empty or NUL-containing SQL text.
    InvalidSql,
}
impl std::fmt::Display for PreparedSqlStatementError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Memory(error) => error.fmt(f),
            Self::InvalidIdentifier => f.write_str("invalid SQL identifier"),
            Self::InvalidSql => f.write_str("invalid SQL text"),
        }
    }
}
impl std::error::Error for PreparedSqlStatementError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Memory(error) => Some(error),
            Self::InvalidIdentifier | Self::InvalidSql => None,
        }
    }
}
impl From<MemoryError> for PreparedSqlStatementError {
    fn from(error: MemoryError) -> Self {
        Self::Memory(error)
    }
}

/// Borrowed typed SQL binding value staged into a [`PreparedSqlStatementBuilder`] without heap copies.
#[derive(Clone, Copy, Debug)]
pub enum PreparedSqlBindingRef<'a> {
    /// Bind SQL `NULL`.
    Null,
    /// Bind a signed 64-bit integer.
    Integer(
        /// Signed integer parameter value.
        i64,
    ),
    /// Bind a 64-bit IEEE-754 floating-point value.
    Real(
        /// Floating-point parameter value.
        f64,
    ),
    /// Copy and bind UTF-8 text into the prepared statement's byte buffer.
    Text(
        /// UTF-8 text parameter slice.
        &'a str,
    ),
    /// Copy and bind binary bytes into the prepared statement's byte buffer.
    Blob(
        /// Binary parameter slice.
        &'a [u8],
    ),
}

/// Check descriptor and byte capacity, copy any payload, and record one positional binding
/// without modifying `storage.sql`.
fn push_binding_ref(
    storage: &mut StatementStorage,
    value: PreparedSqlBindingRef<'_>,
) -> Result<(), PreparedSqlStatementError> {
    if storage.bindings.len() == storage.bindings.capacity() {
        return Err(MemoryError::NoSlot.into());
    }
    let bytes: &[u8] = match value {
        PreparedSqlBindingRef::Null
        | PreparedSqlBindingRef::Integer(_)
        | PreparedSqlBindingRef::Real(_) => &[],
        PreparedSqlBindingRef::Text(text) => text.as_bytes(),
        PreparedSqlBindingRef::Blob(blob) => blob,
    };
    let start = storage.bytes.len();
    let end = start
        .checked_add(bytes.len())
        .ok_or(MemoryError::ArithmeticOverflow)?;
    if end > storage.bytes.capacity().get() {
        return Err(MemoryError::ValueTooLarge {
            requested: Bytes::new(end),
            capacity: storage.bytes.capacity(),
        }
        .into());
    }
    storage.bytes.extend_from_slice(bytes)?;
    let stored = match value {
        PreparedSqlBindingRef::Null => Binding::Null,
        PreparedSqlBindingRef::Integer(v) => Binding::Integer(v),
        PreparedSqlBindingRef::Real(v) => Binding::Real(v),
        PreparedSqlBindingRef::Text(_) => Binding::Text(start..end),
        PreparedSqlBindingRef::Blob(_) => Binding::Blob(start..end),
    };
    if storage.bindings.push(stored).is_err() {
        return Err(MemoryError::NoSlot.into());
    }
    Ok(())
}

/// Inline scalar or range into the statement's fixed byte buffer; no binding borrows caller payloads.
enum Binding {
    /// Bind a SQL null without retaining payload bytes.
    Null,
    /// Bind a native signed integer inline.
    Integer(
        /// The integer to pass to the driver.
        i64,
    ),
    /// Bind a native floating-point value inline.
    Real(
        /// The real value to pass to the driver.
        f64,
    ),
    /// Bind UTF-8 text from the prepared byte buffer.
    Text(
        /// The byte range in the statement storage.
        Range<usize>,
    ),
    /// Bind binary data from the prepared byte buffer.
    Blob(
        /// The byte range in the statement storage.
        Range<usize>,
    ),
}
/// Reusable fixed SQL, payload-byte, and binding-descriptor storage for one statement.
struct StatementStorage {
    /// Fixed-capacity SQL syntax retained in the prepared statement slot.
    sql: Text<'static>,
    /// Fixed byte buffer owning text/blob binding payloads.
    bytes: Buffer<'static>,
    /// Inline scalar or byte-range descriptors in native binding order.
    bindings: FixedVector<'static, Binding>,
}
impl StatementStorage {
    /// Retire initialized SQL and bindings while retaining every prepared allocation for reuse.
    fn clear(&mut self) {
        self.sql.clear();
        self.bytes.clear();
        self.bindings.clear();
    }
    /// Check SQL byte capacity and arithmetic before appending syntax.
    fn sql_room(&self, add: usize) -> Result<(), MemoryError> {
        let requested = self
            .sql
            .as_str()
            .len()
            .checked_add(add)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let capacity = self.sql.capacity();
        if requested > capacity.get() {
            return Err(MemoryError::ValueTooLarge {
                requested: Bytes::new(requested),
                capacity,
            });
        }
        Ok(())
    }
}
/// Startup-owned physical statement slots.
pub struct PreparedSqlStatementPool {
    /// Prepared reusable statement storage registry.
    slots: SlotPool<'static, StatementStorage>,
    /// Optional slot admission coupled to actual prepared statement checkout.
    admission: Option<Admission<'static, 1>>,
    /// Optional execution admission selected before native materialization.
    materialization_admission: Option<Arc<Admission<'static, 1>>>,
}
/// Builder holding an exclusive statement slot until its first error.
pub struct PreparedSqlStatementBuilder {
    /// Prepared statement owner retained by this construction view.
    statement: Result<PreparedSqlStatement, PreparedSqlStatementError>,
}
/// Immutable SQL and typed bindings retaining the actual prepared storage.
pub struct PreparedSqlStatement {
    /// Exclusive prepared statement backing retained by this owner.
    storage: SqlPreparedSlot<StatementStorage>,
    /// Optional execution admission selected before native materialization.
    materialization_admission: Option<Arc<Admission<'static, 1>>>,
}
impl PreparedSqlStatementPool {
    /// Requested region bytes for `capacity` (excluding allocator overhead).
    ///
    /// # Errors
    /// Returns a memory error if any layout or combined storage byte count overflows.
    pub fn storage_bytes(capacity: PreparedSqlStatementCapacity) -> Result<Bytes, MemoryError> {
        capacity.demand()
    }

    /// Exact worst-case partition bytes (including allocator headers and alignment slack)
    /// for preparing `capacity` in one shared region.
    ///
    /// # Errors
    /// Returns a memory error if any layout or combined partition byte count overflows.
    pub fn partition_demand(capacity: PreparedSqlStatementCapacity) -> Result<Bytes, MemoryError> {
        capacity.partition_demand()
    }

    /// Prepare every fixed SQL, binding-byte and descriptor buffer at startup.
    ///
    /// # Errors
    /// Returns a memory error if the requested layout is invalid or the selected region cannot prepare the statement buffers.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedSqlStatementCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = capacity.demand()?;
        let slots = memory.slots(region, capacity.statements, |_| {
            Ok(StatementStorage {
                sql: memory.text(region, Bytes::new(capacity.sql_bytes))?,
                bytes: memory.buffer(region, Bytes::new(capacity.binding_bytes))?,
                bindings: FixedVector::prepare(memory.allocator(region)?, capacity.bindings)?,
            })
        })?;
        Ok(Self {
            slots,
            admission: None,
            materialization_admission: None,
        })
    }
    /// Couple each checked-out statement slot to one Slots work unit.
    ///
    /// # Errors
    /// Returns `MemoryError::UnsupportedRunContract` unless the admission resource uses slot units.
    pub fn with_admission(mut self, admission: Admission<'static, 1>) -> Result<Self, MemoryError> {
        validate_slot_admission(&admission)?;
        self.admission = Some(admission);
        Ok(self)
    }
    /// Select a shared byte admission for each live `SQLx` materialization.
    ///
    /// # Errors
    /// Returns `MemoryError::UnsupportedRunContract` unless the admission resource uses byte units.
    pub fn with_materialization_admission(
        mut self,
        admission: Arc<Admission<'static, 1>>,
    ) -> Result<Self, MemoryError> {
        if admission.capacities().first().map(|capacity| capacity.unit) != Some(CapacityUnit::Bytes)
        {
            return Err(MemoryError::UnsupportedRunContract);
        }
        self.materialization_admission = Some(admission);
        Ok(self)
    }
    /// Claim one physical statement slot without growing backing.
    ///
    /// # Errors
    /// Returns a memory error if no statement slot or selected work admission is available.
    pub fn reserve(&self) -> Result<PreparedSqlStatementBuilder, MemoryError> {
        Ok(PreparedSqlStatementBuilder {
            statement: Ok(PreparedSqlStatement {
                storage: SqlPreparedSlot::checkout(&self.slots, self.admission.as_ref())?,
                materialization_admission: self.materialization_admission.clone(),
            }),
        })
    }
}
impl PreparedSqlStatementBuilder {
    /// Apply a builder operation to live storage and preserve the first failure.
    fn apply(
        mut self,
        operation: impl FnOnce(&mut StatementStorage) -> Result<(), PreparedSqlStatementError>,
    ) -> Self {
        if let Ok(statement) = &mut self.statement
            && let Err(error) = operation(&mut statement.storage)
        {
            self.statement = Err(error);
        }
        self
    }
    /// Append caller-reviewed SQL text, rejecting NUL and overflow.
    #[must_use]
    pub fn text(self, value: &str) -> Self {
        self.apply(|storage| {
            if value.contains('\0') {
                return Err(PreparedSqlStatementError::InvalidSql);
            }
            storage.sql.try_push_str(value)?;
            Ok(())
        })
    }
    /// Append a dotted, SQL-quoted identifier without a temporary `String`.
    #[must_use]
    pub fn identifier(self, value: &str) -> Self {
        self.apply(|storage| {
            if value.contains('\0') || value.split('.').any(|part| part.trim().is_empty()) {
                return Err(PreparedSqlStatementError::InvalidIdentifier);
            }
            let mut length = value.len();
            for part in value.split('.') {
                length = length
                    .checked_add(2)
                    .ok_or(MemoryError::ArithmeticOverflow)?;
                for byte in part.bytes() {
                    if byte == b'"' {
                        length = length
                            .checked_add(1)
                            .ok_or(MemoryError::ArithmeticOverflow)?;
                    }
                }
            }
            storage.sql_room(length)?;
            for (index, part) in value.split('.').enumerate() {
                if index != 0 {
                    storage.sql.try_push_str(".")?;
                }
                storage.sql.try_push_str("\"")?;
                for (piece_index, piece) in part.split('"').enumerate() {
                    if piece_index != 0 {
                        storage.sql.try_push_str("\"\"")?;
                    }
                    storage.sql.try_push_str(piece)?;
                }
                storage.sql.try_push_str("\"")?;
            }
            Ok(())
        })
    }
    /// Check descriptor and byte capacity, copy the payload, and record one positional binding.
    fn bind(self, value: Binding, bytes: &[u8]) -> Self {
        self.apply(|storage| {
            if storage.bindings.len() == storage.bindings.capacity() {
                return Err(MemoryError::NoSlot.into());
            }
            storage.sql_room(1)?;
            let start = storage.bytes.len();
            let end = start
                .checked_add(bytes.len())
                .ok_or(MemoryError::ArithmeticOverflow)?;
            if end > storage.bytes.capacity().get() {
                return Err(MemoryError::ValueTooLarge {
                    requested: Bytes::new(end),
                    capacity: storage.bytes.capacity(),
                }
                .into());
            }
            storage.bytes.extend_from_slice(bytes)?;
            let value = match value {
                Binding::Text(_) => Binding::Text(start..end),
                Binding::Blob(_) => Binding::Blob(start..end),
                other @ (Binding::Null | Binding::Integer(_) | Binding::Real(_)) => other,
            };
            if storage.bindings.push(value).is_err() {
                return Err(MemoryError::NoSlot.into());
            }
            storage.sql.try_push_str("?")?;
            Ok(())
        })
    }
    /// Bind SQL `NULL`.
    #[must_use]
    pub fn null(self) -> Self {
        self.bind(Binding::Null, &[])
    }
    /// Bind a signed integer.
    #[must_use]
    pub fn integer(self, value: i64) -> Self {
        self.bind(Binding::Integer(value), &[])
    }
    /// Bind a floating-point value.
    #[must_use]
    pub fn real(self, value: f64) -> Self {
        self.bind(Binding::Real(value), &[])
    }
    /// Copy and bind UTF-8 text.
    #[must_use]
    pub fn text_param(self, value: &str) -> Self {
        self.bind(Binding::Text(0..0), value.as_bytes())
    }
    /// Copy and bind binary bytes.
    #[must_use]
    pub fn blob(self, value: &[u8]) -> Self {
        self.bind(Binding::Blob(0..0), value)
    }
    /// Append positional bindings matching `?` placeholders already present in `sql`, without
    /// appending extra `?` syntax or performing global-heap allocations.
    #[must_use]
    pub fn bindings<'a>(
        self,
        values: impl IntoIterator<Item = PreparedSqlBindingRef<'a>>,
    ) -> Self {
        self.apply(|storage| {
            for value in values {
                push_binding_ref(storage, value)?;
            }
            Ok(())
        })
    }
    /// Return the first error or the same immutable statement lease.
    ///
    /// # Errors
    /// Returns the first builder failure, or `InvalidSql` if the completed SQL is blank.
    pub fn finish(self) -> Result<PreparedSqlStatement, PreparedSqlStatementError> {
        let statement = self.statement?;
        if statement.storage.sql.as_str().trim().is_empty() {
            return Err(PreparedSqlStatementError::InvalidSql);
        }
        Ok(statement)
    }
}
impl PreparedSqlStatement {
    /// Borrow the retained SQL text.
    #[must_use]
    pub fn sql(&self) -> &str {
        self.storage.sql.as_str()
    }
    /// Materialize a native `SQLx` statement. A selected admission charges each
    /// copy's requested SQL, binding payload and argument descriptor bytes.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns an admission, layout, allocation, binding encoding, or stored payload validation error during native materialization.
    pub fn materialize(&self) -> Result<SqlStatement, SqlError> {
        self.materialize_reserved(self.reserve_materialization()?)
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Acquire the optional materialization charge before converting prepared bindings into native ownership.
    pub(crate) fn reserve_materialization(
        &self,
    ) -> Result<Option<MaterializationCharge>, SqlError> {
        if let Some(admission) = self.materialization_admission.as_deref() {
            let layout = std::alloc::Layout::array::<sqlx::TursoValue>(self.storage.bindings.len())
                .map_err(|_| SqlError::Memory(MemoryError::InvalidLayout))?;
            let requested = Bytes::new(self.sql().len())
                .checked_add(Bytes::new(self.storage.bytes.len()))
                .and_then(|bytes| bytes.checked_add(Bytes::new(layout.size())))
                .map_err(SqlError::Memory)?;
            admission
                .reserve([requested.get()], [0])
                .map(Some)
                .map_err(SqlError::Memory)
        } else {
            Ok(None)
        }
    }

    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    /// Build native SQL and bindings under the supplied charge while retaining the prepared source.
    pub(crate) fn materialize_reserved(
        &self,
        charge: Option<MaterializationCharge>,
    ) -> Result<SqlStatement, SqlError> {
        let mut arguments = sqlx::TursoArguments::default();
        arguments
            .try_reserve_exact(self.storage.bindings.len())
            .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
        for binding in self.storage.bindings.as_slice() {
            match binding {
                Binding::Null => arguments.add(None::<i64>),
                Binding::Integer(value) => arguments.add(*value),
                Binding::Real(value) => arguments.add(*value),
                Binding::Text(range) => {
                    let bytes = self
                        .storage
                        .bytes
                        .as_slice()
                        .get(range.clone())
                        .ok_or(SqlError::Memory(MemoryError::InvalidLayout))?;
                    let text = std::str::from_utf8(bytes)
                        .map_err(|_| SqlError::Memory(MemoryError::InvalidLayout))?;
                    let mut owned = String::new();
                    owned
                        .try_reserve_exact(text.len())
                        .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
                    owned.push_str(text);
                    arguments.add(owned)
                }
                Binding::Blob(range) => {
                    let bytes = self
                        .storage
                        .bytes
                        .as_slice()
                        .get(range.clone())
                        .ok_or(SqlError::Memory(MemoryError::InvalidLayout))?;
                    let mut owned = Vec::new();
                    owned
                        .try_reserve_exact(bytes.len())
                        .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
                    owned.extend_from_slice(bytes);
                    arguments.add(owned)
                }
            }
            .map_err(SqlError::Binding)?;
        }
        let mut text = String::new();
        text.try_reserve_exact(self.sql().len())
            .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
        text.push_str(self.sql());
        Ok(SqlStatement::materialized(text, arguments, charge))
    }
}
impl Drop for PreparedSqlStatement {
    fn drop(&mut self) {
        self.storage.clear();
    }
}
