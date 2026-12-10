//! Fixed-capacity retained row backing; native SDK reads remain separately allocated.
use crate::{
    TursoColumn, TursoRow, TursoTypeInfo, TursoValue,
    value::{BlobValue, TextValue, TursoValueKind},
};
use sqlx_core::{HashMap, column::Column, ext::ustr::UStr};
use std::{
    alloc::{AllocError, Allocator, Layout},
    ptr::NonNull,
    sync::{Arc, Mutex},
};

#[derive(Clone)]
/// Cloneable allocator authority retained by each prepared vector and owner header.
pub struct SharedAllocator(
    /// The allocator handle shared by vectors and ownership headers.
    Arc<dyn Allocator + Send + Sync>,
);
// SAFETY: every operation delegates to the same retained allocator owner.
unsafe impl Allocator for SharedAllocator {
    fn allocate(&self, layout: Layout) -> Result<NonNull<[u8]>, AllocError> {
        self.0.allocate(layout)
    }
    unsafe fn deallocate(&self, ptr: NonNull<u8>, layout: Layout) {
        unsafe { self.0.deallocate(ptr, layout) }
    }
    unsafe fn grow(
        &self,
        ptr: NonNull<u8>,
        old: Layout,
        new: Layout,
    ) -> Result<NonNull<[u8]>, AllocError> {
        unsafe { self.0.grow(ptr, old, new) }
    }
    unsafe fn shrink(
        &self,
        ptr: NonNull<u8>,
        old: Layout,
        new: Layout,
    ) -> Result<NonNull<[u8]>, AllocError> {
        unsafe { self.0.shrink(ptr, old, new) }
    }
}

/// Immutable result metadata and allocator-backed counted ownership for retained rows.
pub mod metadata;
use metadata::{ColumnStorage, Metadata, Owner};

/// Vector whose storage is charged to the retained allocator selected at preparation.
type Buffer<T> = Vec<T, SharedAllocator>;
/// Frozen byte backing shared by text and blob projections from one captured row.
pub struct RowBytes(
    /// Immutable regional byte storage for one row's text and blob values.
    pub(crate) Buffer<u8>,
);
/// Prepared cell and staging descriptor vectors retained while a row or value remains live.
pub struct RowValues {
    /// Fixed-capacity initialized adapter cells retained by an immutable captured row.
    pub(crate) values: Buffer<TursoValue>,
    /// Preallocated descriptors staging cell payload ranges before publication.
    pending: Buffer<Pending>,
}
impl std::fmt::Debug for RowValues {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_list().entries(&self.values).finish()
    }
}
/// Staging descriptor recorded before immutable payload spans can be published.
enum PendingKind {
    /// Stage a SQL null without claiming payload bytes.
    Null,
    /// Stage a native signed integer inline.
    Integer(
        /// The decoded SQL integer.
        i64,
    ),
    /// Stage a native floating-point value inline.
    Real(
        /// The decoded SQL real value.
        f64,
    ),
    /// Stage the range for a text value in the common buffer.
    Text(
        /// Byte bounds whose contents must be interpreted as UTF-8.
        std::ops::Range<usize>,
    ),
    /// Stage the range for a blob value in the common buffer.
    Blob(
        /// Byte bounds for a binary SQL value.
        std::ops::Range<usize>,
    ),
}
/// One staged native cell and the type metadata to install after capture succeeds.
struct Pending {
    /// Native storage-class payload or byte range awaiting immutable row publication.
    kind: PendingKind,
    /// Captured declared type metadata installed with the staged cell.
    info: TursoTypeInfo,
}
/// Registry entry bundling independently retained row, byte, and metadata allocations.
struct Cell {
    /// Counted row-cell backing retained for capture and escaped row ownership.
    row: Owner<RowValues>,
    /// Counted byte backing retained by captured text/blob cells.
    bytes: Owner<RowBytes>,
    /// Counted immutable metadata backing retained by rows and escaped columns.
    metadata: Owner<Metadata>,
}
/// Synchronized reusable cell registry with rotating scan cursor; checked-out cells are absent until returned.
struct RegistryState {
    /// Fixed-capacity reusable cell slots.
    cells: Buffer<Option<Cell>>,
    /// Next starting slot index for rotating scan in `reserve`.
    next: usize,
}
/// Synchronized reusable cell registry; checked-out cells are absent until returned.
type Registry = Mutex<RegistryState>;

/// Explicit physical capacities of the retained-row pool.
#[derive(Clone, Copy, Debug)]
pub struct PreparedTursoRowsCapacity {
    /// Number of independently retained row backing cells.
    pub rows: usize,
    /// Maximum cells and metadata entries captured in any one row.
    pub max_columns: usize,
    /// Combined `TEXT` and `BLOB` payload capacity per retained row.
    pub bytes_per_row: usize,
    /// Total UTF-8 column-name bytes in each independently retained snapshot.
    pub column_name_bytes: usize,
    /// Independent total declared-type bytes in each retained snapshot.
    pub column_type_bytes: usize,
}
/// Scalar backing admission failures.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PreparedTursoRowMemoryError {
    /// Every backing cell is currently retained by another cursor, row, or value.
    NoSlot,
    /// A captured row exceeds its fixed cell, payload, or metadata capacity.
    Capacity,
    /// Requested backing layout or byte accounting cannot be represented.
    ArithmeticOverflow,
    /// The selected allocator could not prepare or retain required backing.
    Allocation,
}
/// Failure to copy an SDK row into its reserved backing.
#[derive(Debug)]
pub enum PreparedTursoRowError {
    /// Fixed backing admission, capacity, or allocation failure.
    Memory(
        /// Reason prepared row capture could not reserve or fill its backing.
        PreparedTursoRowMemoryError,
    ),
    /// The native row failed while exposing a column or cell.
    Native(
        /// Native error from reading a column or cell.
        turso::Error,
    ),
}
impl std::fmt::Display for PreparedTursoRowMemoryError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "prepared row backing: {self:?}")
    }
}
impl std::error::Error for PreparedTursoRowMemoryError {}
impl std::fmt::Display for PreparedTursoRowError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Memory(e) => e.fmt(f),
            Self::Native(e) => e.fmt(f),
        }
    }
}
impl std::error::Error for PreparedTursoRowError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Memory(e) => Some(e),
            Self::Native(e) => Some(e),
        }
    }
}
/// Checked region backing and native allocator control demand.
#[derive(Clone, Copy, Debug)]
pub struct PreparedTursoRowsDemand {
    /// Vector layout for optional reusable registry entries.
    pub registry: Layout,
    /// Cell vector layout for one retained row.
    pub values_per_row: Layout,
    /// Temporary capture descriptor vector layout per row.
    pub descriptors_per_row: Layout,
    /// `TEXT`/`BLOB` byte backing layout per row.
    pub bytes_per_row: Layout,
    /// Allocator-owned counted header containing the row vectors.
    pub row_payload: Layout,
    /// Allocator-owned counted header containing the byte vector.
    pub byte_payload: Layout,
    /// Startup shared registry payload layout.
    pub registry_payload: Layout,
    /// Startup shared allocator payload layout.
    pub allocator_payload: Layout,
    /// Number of standard `Arc` control allocations prepared at startup.
    pub startup_arc_controls: usize,
    /// Requested region bytes for vectors, metadata and their owner headers.
    pub requested_vector_bytes: usize,
    /// Per-snapshot column/name vectors and both allocator-owned control headers.
    pub metadata_bytes_per_row: usize,
}
impl PreparedTursoRowsCapacity {
    /// Computes requested vector and startup payload layouts before preparation.
    ///
    /// # Errors
    /// Returns `ArithmeticOverflow` if any requested layout or combined byte count cannot be represented.
    pub fn demand<A: Allocator + Send + Sync + 'static>(
        self,
    ) -> Result<PreparedTursoRowsDemand, PreparedTursoRowMemoryError> {
        let err = |_| PreparedTursoRowMemoryError::ArithmeticOverflow;
        let registry = Layout::array::<Option<Cell>>(self.rows).map_err(err)?;
        let values_per_row = Layout::array::<TursoValue>(self.max_columns).map_err(err)?;
        let descriptors_per_row = Layout::array::<Pending>(self.max_columns).map_err(err)?;
        let bytes_per_row = Layout::array::<u8>(self.bytes_per_row).map_err(err)?;
        let metadata_bytes_per_row = Metadata::demand(
            self.max_columns,
            self.column_name_bytes,
            self.column_type_bytes,
        )?;
        let requested_vector_bytes = values_per_row
            .size()
            .checked_add(descriptors_per_row.size())
            .and_then(|n| n.checked_add(bytes_per_row.size()))
            .and_then(|n| n.checked_add(metadata_bytes_per_row))
            .and_then(|n| n.checked_add(Owner::<RowValues>::layout().size()))
            .and_then(|n| n.checked_add(Owner::<RowBytes>::layout().size()))
            .and_then(|n| n.checked_mul(self.rows))
            .and_then(|n| n.checked_add(registry.size()))
            .and_then(|n| n.checked_add(Owner::<Registry>::layout().size()))
            .ok_or(PreparedTursoRowMemoryError::ArithmeticOverflow)?;
        Ok(PreparedTursoRowsDemand {
            registry,
            values_per_row,
            descriptors_per_row,
            bytes_per_row,
            registry_payload: Layout::new::<Registry>(),
            allocator_payload: Layout::new::<A>(),
            requested_vector_bytes,
            metadata_bytes_per_row,
            row_payload: Layout::new::<RowValues>(),
            byte_payload: Layout::new::<RowBytes>(),
            startup_arc_controls: 1,
        })
    }
}
/// Prepare an empty allocator-backed vector with its complete fixed capacity reserved up front.
fn vector<T>(
    allocator: SharedAllocator,
    cap: usize,
) -> Result<Buffer<T>, PreparedTursoRowMemoryError> {
    let mut v = Vec::new_in(allocator);
    v.try_reserve_exact(cap)
        .map_err(|_| PreparedTursoRowMemoryError::Allocation)?;
    Ok(v)
}
/// Startup-prepared retained row owners, backed by the selected allocator.
#[derive(Clone)]
pub struct PreparedTursoRowsPool {
    /// Shared reusable backing registry retaining checked-in cells.
    registry: Owner<Registry>,
    /// Physical row, column, and byte limits selected during preparation.
    capacity: PreparedTursoRowsCapacity,
}
impl PreparedTursoRowsPool {
    /// Allocates all registry, value, descriptor and byte backing using the supplied allocator.
    /// The allocator owner adds one startup `Arc` with payload `Layout::new::<A>()`;
    /// `Arc` control overhead and allocator rounding are separate from requested vector bytes.
    ///
    /// # Errors
    /// Returns a row memory error if demand overflows or any selected allocator reservation fails.
    pub fn prepare<A: Allocator + Send + Sync + 'static>(
        allocator: A,
        capacity: PreparedTursoRowsCapacity,
    ) -> Result<Self, PreparedTursoRowMemoryError> {
        capacity.demand::<A>()?;
        let allocator = SharedAllocator(Arc::new(allocator));
        let mut cells = vector(allocator.clone(), capacity.rows)?;
        for _ in 0..capacity.rows {
            cells.push(Some(Cell {
                row: Owner::try_new(
                    RowValues {
                        values: vector(allocator.clone(), capacity.max_columns)?,
                        pending: vector(allocator.clone(), capacity.max_columns)?,
                    },
                    allocator.clone(),
                )?,
                bytes: Owner::try_new(
                    RowBytes(vector(allocator.clone(), capacity.bytes_per_row)?),
                    allocator.clone(),
                )?,
                metadata: Metadata::prepare(
                    allocator.clone(),
                    capacity.max_columns,
                    capacity.column_name_bytes,
                    capacity.column_type_bytes,
                )?,
            }));
        }
        Ok(Self {
            registry: Owner::try_new(Mutex::new(RegistryState { cells, next: 0 }), allocator)?,
            capacity,
        })
    }
    /// Reserve the first row backing before native cursor construction.
    ///
    /// # Errors
    /// Returns a row memory error if no reusable row backing is available.
    pub fn reserve_cursor(
        &self,
    ) -> Result<PreparedTursoCursorReservation, PreparedTursoRowMemoryError> {
        Ok(PreparedTursoCursorReservation {
            permit: self.reserve()?,
            pool: Self {
                registry: self.registry.try_clone()?,
                capacity: self.capacity,
            },
        })
    }
    /// Capture immutable column names and types into this reservation's prepared metadata.
    pub(crate) fn capture_columns(
        &self,
        native: &[turso::Column],
        first: Option<&mut PreparedTursoRowReservation>,
    ) -> Result<ColumnStorage, PreparedTursoRowMemoryError> {
        self.check_columns(native.len())?;
        if let Some(first) = first {
            let cell = first
                .cell
                .as_mut()
                .ok_or(PreparedTursoRowMemoryError::NoSlot)?;
            match Metadata::capture(&mut cell.metadata, native) {
                Ok(columns) => return Ok(columns),
                Err(PreparedTursoRowMemoryError::NoSlot) => (),
                Err(error) => return Err(error),
            }
        }
        let mut state = self
            .registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        for cell in state.cells.iter_mut().flatten() {
            match Metadata::capture(&mut cell.metadata, native) {
                Ok(columns) => return Ok(columns),
                Err(PreparedTursoRowMemoryError::NoSlot) => (),
                Err(error) => return Err(error),
            }
        }
        drop(state);
        Err(PreparedTursoRowMemoryError::NoSlot)
    }
    /// Claims backing only if the known column count fits.
    pub(crate) fn reserve_columns(
        &self,
        columns: usize,
    ) -> Result<PreparedTursoRowReservation, PreparedTursoRowMemoryError> {
        self.check_columns(columns)?;
        self.reserve()
    }
    /// Verify the column count fits this reservation before copying row payloads.
    pub(crate) const fn check_columns(
        &self,
        columns: usize,
    ) -> Result<(), PreparedTursoRowMemoryError> {
        if columns > self.capacity.max_columns {
            return Err(PreparedTursoRowMemoryError::Capacity);
        }
        Ok(())
    }
    /// Claims an actually reusable row and byte owner. Escaped values prevent byte reuse.
    ///
    /// # Errors
    /// Returns a row memory error if no reusable row backing is available.
    pub fn reserve(&self) -> Result<PreparedTursoRowReservation, PreparedTursoRowMemoryError> {
        let len = self.capacity.rows;
        if len == 0 {
            return Err(PreparedTursoRowMemoryError::NoSlot);
        }
        let claimed = {
            let mut state = self
                .registry
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let start = if state.next < len { state.next } else { 0 };
            let mut found = None;
            for offset in 0..len {
                let index = if start + offset < len {
                    start + offset
                } else {
                    start + offset - len
                };
                let Some(slot) = state.cells.get_mut(index) else {
                    continue;
                };
                let Some(cell) = slot.as_mut() else {
                    continue;
                };
                let Some(row) = cell.row.get_mut() else {
                    continue;
                };
                row.values.clear();
                row.pending.clear();
                let Some(bytes) = cell.bytes.get_mut() else {
                    continue;
                };
                bytes.0.clear();
                found = slot.take().map(|cell| (index, cell));
                state.next = if index + 1 < len { index + 1 } else { 0 };
                break;
            }
            drop(state);
            found
        };
        let Some((index, cell)) = claimed else {
            return Err(PreparedTursoRowMemoryError::NoSlot);
        };
        let cell = std::mem::DropGuard::new(cell, |cell| {
            return_cell(&self.registry, index, cell);
        });
        let registry = self.registry.try_clone()?;
        Ok(PreparedTursoRowReservation {
            registry,
            index,
            cell: Some(std::mem::DropGuard::dismiss(cell)),
            capacity: self.capacity,
        })
    }
}
/// Exclusive permit for one row; dropping it returns the backing.
#[must_use]
pub struct PreparedTursoRowReservation {
    /// Shared reusable backing registry retaining checked-in cells.
    registry: Owner<Registry>,
    /// Registry position to which the checked-out backing returns.
    index: usize,
    /// Exclusively checked-out backing not available to another cursor.
    cell: Option<Cell>,
    /// Physical row, column, and byte limits selected during preparation.
    capacity: PreparedTursoRowsCapacity,
}
impl PreparedTursoRowReservation {
    /// Copies one SDK row with existing shared metadata. SDK `get_value` may allocate transient native text/blob values.
    ///
    /// # Errors
    /// Returns a native row access or prepared row capacity error while copying the row.
    pub fn copy_native(
        self,
        raw: &turso::Row,
        columns: Arc<[TursoColumn]>,
        names: Arc<HashMap<UStr, usize>>,
    ) -> Result<TursoRow, PreparedTursoRowError> {
        self.copy_native_with_metadata(raw, ColumnStorage::External { columns, names })
    }
    /// Copy one SDK row into fixed backing while retaining the supplied immutable metadata snapshot.
    pub(crate) fn copy_native_with_metadata(
        mut self,
        raw: &turso::Row,
        columns: ColumnStorage,
    ) -> Result<TursoRow, PreparedTursoRowError> {
        use PreparedTursoRowMemoryError as M;
        if columns.len() > self.capacity.max_columns {
            return Err(PreparedTursoRowError::Memory(M::Capacity));
        }
        let cell = self
            .cell
            .as_mut()
            .ok_or(PreparedTursoRowError::Memory(M::NoSlot))?;
        let row = cell
            .row
            .get_mut()
            .ok_or(PreparedTursoRowError::Memory(M::NoSlot))?;
        let bytes = cell
            .bytes
            .get_mut()
            .ok_or(PreparedTursoRowError::Memory(M::NoSlot))?;
        for (index, column) in columns.iter().enumerate() {
            let value = raw
                .get_value(index)
                .map_err(PreparedTursoRowError::Native)?;
            let kind = match value {
                turso::Value::Null => PendingKind::Null,
                turso::Value::Integer(v) => PendingKind::Integer(v),
                turso::Value::Real(v) => PendingKind::Real(v),
                turso::Value::Text(v) => {
                    let end = bytes
                        .0
                        .len()
                        .checked_add(v.len())
                        .ok_or(PreparedTursoRowError::Memory(M::ArithmeticOverflow))?;
                    if end > self.capacity.bytes_per_row {
                        return Err(PreparedTursoRowError::Memory(M::Capacity));
                    }
                    let range = bytes.0.len()..end;
                    bytes.0.extend_from_slice(v.as_bytes());
                    PendingKind::Text(range)
                }
                turso::Value::Blob(v) => {
                    let end = bytes
                        .0
                        .len()
                        .checked_add(v.len())
                        .ok_or(PreparedTursoRowError::Memory(M::ArithmeticOverflow))?;
                    if end > self.capacity.bytes_per_row {
                        return Err(PreparedTursoRowError::Memory(M::Capacity));
                    }
                    let range = bytes.0.len()..end;
                    bytes.0.extend_from_slice(&v);
                    PendingKind::Blob(range)
                }
            };
            row.pending.push(Pending {
                kind,
                info: column
                    .type_info()
                    .try_clone_prepared()
                    .map_err(PreparedTursoRowError::Memory)?,
            });
        }
        let retain_bytes = || {
            cell.bytes
                .try_clone()
                .map_err(PreparedTursoRowError::Memory)
        };
        for pending in &mut row.pending {
            let pending_kind = std::mem::replace(&mut pending.kind, PendingKind::Null);
            let pending_info = std::mem::replace(&mut pending.info, TursoTypeInfo::NULL);
            let kind = match pending_kind {
                PendingKind::Null => TursoValueKind::Null,
                PendingKind::Integer(v) => TursoValueKind::Integer(v),
                PendingKind::Real(v) => TursoValueKind::Real(v),
                PendingKind::Text(range) => TursoValueKind::Text(
                    // SAFETY: `range` spans bytes copied directly from `turso::Value::Text(String)`.
                    unsafe { TextValue::prepared_validated(retain_bytes()?, range) }
                        .ok_or(PreparedTursoRowError::Memory(M::Capacity))?,
                ),
                PendingKind::Blob(range) => TursoValueKind::Blob(
                    BlobValue::prepared(retain_bytes()?, range)
                        .ok_or(PreparedTursoRowError::Memory(M::Capacity))?,
                ),
            };
            let info = if pending_info == TursoTypeInfo::NULL {
                match &kind {
                    TursoValueKind::Null => TursoTypeInfo::NULL,
                    TursoValueKind::Integer(_) => TursoTypeInfo::new("INTEGER"),
                    TursoValueKind::Real(_) => TursoTypeInfo::new("REAL"),
                    TursoValueKind::Text(_) => TursoTypeInfo::new("TEXT"),
                    TursoValueKind::Blob(_) => TursoTypeInfo::new("BLOB"),
                }
            } else {
                pending_info
            };
            row.values.push(TursoValue::prepared(kind, info));
        }
        row.pending.clear();
        let row = cell
            .row
            .try_clone()
            .map_err(PreparedTursoRowError::Memory)?;
        Ok(TursoRow::prepared(columns, row))
    }
}
#[expect(
    clippy::unreachable,
    reason = "the permit retains its fixed registry and claimed index"
)]
/// Return reusable row backing to its registry after all escaped owners permit exclusive reuse.
fn return_cell(registry: &Registry, index: usize, cell: Cell) {
    let mut state = registry
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    *state
        .cells
        .get_mut(index)
        .unwrap_or_else(|| unreachable!("fixed registry index")) = Some(cell);
}
impl Drop for PreparedTursoRowReservation {
    fn drop(&mut self) {
        if let Some(mut cell) = self.cell.take() {
            if let Some(row) = cell.row.get_mut() {
                row.values.clear();
                row.pending.clear();
                if let Some(bytes) = cell.bytes.get_mut() {
                    bytes.0.clear();
                }
            }
            return_cell(&self.registry, self.index, cell);
        }
    }
}

/// First row permit and the exact pool used by a prepared incremental cursor.
#[must_use]
pub struct PreparedTursoCursorReservation {
    /// Initial row reservation retained before cursor capture begins.
    pub(crate) permit: PreparedTursoRowReservation,
    /// Retained registry authority needed to return checked-out backing.
    pub(crate) pool: PreparedTursoRowsPool,
}
impl PreparedTursoRowReservation {
    /// Verify the column count fits this reservation before copying row payloads.
    pub(crate) const fn check_columns(
        &self,
        columns: usize,
    ) -> Result<(), PreparedTursoRowMemoryError> {
        if columns > self.capacity.max_columns {
            Err(PreparedTursoRowMemoryError::Capacity)
        } else {
            Ok(())
        }
    }
}
