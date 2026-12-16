"""Zero-copy origin-bound SQL row accessors backed by `PreparedSqlRowLanes`.

`BorrowedSqlRow[origin]` and `BorrowedCursorRow[origin]` return `StringSpan[Self.origin]`
and `Span[mut=False, UInt8, Self.origin]` pointing directly into `TursoRow`'s slab memory
inside the consumer's `sql.row_lanes` partition — zero copies and zero heap allocations.
"""

from std.ffi import c_size_t
from effect import MemoryError, RegionAllocation, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from .errors import SqlError
from .ffi import (
    CMojoSlice,
    SQL_OK,
    ffi_sql_cursor_row_column_count,
    ffi_sql_cursor_row_column_name,
    ffi_sql_cursor_row_get_blob,
    ffi_sql_cursor_row_get_f64,
    ffi_sql_cursor_row_get_i64,
    ffi_sql_cursor_row_get_text,
    ffi_sql_cursor_row_is_null,
    ffi_sql_rows_column_count,
    ffi_sql_rows_column_index,
    ffi_sql_rows_column_name,
    ffi_sql_rows_destroy,
    ffi_sql_rows_get_blob,
    ffi_sql_rows_get_f64,
    ffi_sql_rows_get_i64,
    ffi_sql_rows_get_text,
    ffi_sql_rows_is_null,
    ffi_sql_rows_len,
)


def _slice_to_borrowed_bytes[
    origin: ImmOrigin
](raw: CMojoSlice) -> Span[mut=False, UInt8, origin]:
    var n = Int(raw.len)
    if n <= 0 or raw.data == c_size_t(0):
        return Span[mut=False, UInt8, origin]()
    return Span[mut=False, UInt8, origin](
        unsafe_ptr=Pointer[UInt8, origin](unsafe_from_address=Int(raw.data)),
        length=n,
    )


def _slice_to_borrowed_text[
    origin: ImmOrigin
](raw: CMojoSlice) -> StringSpan[origin]:
    var bytes = _slice_to_borrowed_bytes[origin](raw)
    return StringSpan(unsafe_from_utf8=bytes)


def _copy_span_into_region[
    origin: ImmOrigin
](
    span: Span[mut=False, UInt8, origin], allocator: RegionAllocator
) raises MemoryError -> RegionAllocation:
    var n = len(span)
    var alloc = allocator.allocate_bytes(n, 1)
    if n > 0:
        for i in range(n):
            alloc.set(i, span[i])
    return alloc^


struct BorrowedSqlRow[origin: ImmOrigin](Copyable, ImplicitlyCopyable, Movable):
    """Zero-copy borrowed view of one row inside a live `SqlRowSet`.

    All `get_text()` and `get_blob()` slices carry `Self.origin`, binding them to the
    parent `SqlRowSet`'s lifetime so they cannot escape after the row set is dropped.
    """

    var _rows_handle: c_size_t
    var _row_idx: c_size_t

    def __init__(out self, rows_handle: c_size_t, row_idx: c_size_t):
        self._rows_handle = rows_handle
        self._row_idx = row_idx

    def column_count(self) -> Int:
        return Int(ffi_sql_rows_column_count(self._rows_handle, self._row_idx))

    def column_name(
        self, col_idx: Int
    ) raises SqlError -> StringSpan[Self.origin]:
        if col_idx < 0:
            raise SqlError.from_status(SqlError.Decode)
        var raw = CMojoSlice.empty()
        var status = ffi_sql_rows_column_name(
            self._rows_handle, self._row_idx, c_size_t(col_idx), raw
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return _slice_to_borrowed_text[Self.origin](raw)

    def column_index(self, name: StaticString) raises SqlError -> Int:
        var col_idx = c_size_t(0)
        var status = ffi_sql_rows_column_index(
            self._rows_handle,
            self._row_idx,
            CMojoSlice.from_static(name),
            col_idx,
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return Int(col_idx)

    def is_null(self, col_idx: Int) raises SqlError -> Bool:
        if col_idx < 0:
            raise SqlError.from_status(SqlError.Decode)
        var flag = UInt8(0)
        var status = ffi_sql_rows_is_null(
            self._rows_handle, self._row_idx, c_size_t(col_idx), flag
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return flag != UInt8(0)

    def get_i64(self, col_idx: Int) raises SqlError -> Int64:
        if col_idx < 0:
            raise SqlError.from_status(SqlError.Decode)
        var out = Int64(0)
        var status = ffi_sql_rows_get_i64(
            self._rows_handle, self._row_idx, c_size_t(col_idx), out
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return out

    def get_f64(self, col_idx: Int) raises SqlError -> Float64:
        if col_idx < 0:
            raise SqlError.from_status(SqlError.Decode)
        var out = Float64(0.0)
        var status = ffi_sql_rows_get_f64(
            self._rows_handle, self._row_idx, c_size_t(col_idx), out
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return out

    def get_text(self, col_idx: Int) raises SqlError -> StringSpan[Self.origin]:
        """Borrow UTF-8 column bytes directly from `PreparedSqlRowLanes` with zero copies.
        """
        if col_idx < 0:
            raise SqlError.from_status(SqlError.Decode)
        var raw = CMojoSlice.empty()
        var status = ffi_sql_rows_get_text(
            self._rows_handle, self._row_idx, c_size_t(col_idx), raw
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return _slice_to_borrowed_text[Self.origin](raw)

    def get_blob(
        self, col_idx: Int
    ) raises SqlError -> Span[mut=False, UInt8, Self.origin]:
        """Borrow raw BLOB bytes directly from `PreparedSqlRowLanes` with zero copies.
        """
        if col_idx < 0:
            raise SqlError.from_status(SqlError.Decode)
        var raw = CMojoSlice.empty()
        var status = ffi_sql_rows_get_blob(
            self._rows_handle, self._row_idx, c_size_t(col_idx), raw
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return _slice_to_borrowed_bytes[Self.origin](raw)

    def copy_text_into_region(
        self, col_idx: Int, allocator: RegionAllocator
    ) raises SqlError -> RegionAllocation:
        """Copy a borrowed UTF-8 column into consumer's own `RegionAllocator` when it must outlive the row set.
        """
        var text = self.get_text(col_idx)
        try:
            return _copy_span_into_region(text.as_bytes(), allocator)
        except err:
            raise SqlError.from_memory(err)

    def copy_blob_into_region(
        self, col_idx: Int, allocator: RegionAllocator
    ) raises SqlError -> RegionAllocation:
        """Copy a borrowed BLOB column into consumer's own `RegionAllocator` when it must outlive the row set.
        """
        var blob = self.get_blob(col_idx)
        try:
            return _copy_span_into_region(blob, allocator)
        except err:
            raise SqlError.from_memory(err)


struct SqlRowSet(Movable, UnsafeAuditedCapture):
    """Owned bounded query result set backed by `PreparedSqlRowsPool` + `PreparedSqlRowLanes`.

    Releasing `SqlRowSet` returns the `sql.rows` slot and every `sql.row_lanes` row lease
    immediately back to the consumer's `Region[SqlSegment]`.
    """

    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, handle: c_size_t):
        self._handle = handle

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_sql_rows_destroy(self._handle)

    def len(self) -> Int:
        if self._handle == c_size_t(0):
            return 0
        return Int(ffi_sql_rows_len(self._handle))

    def is_empty(self) -> Bool:
        return self.len() == 0

    def row(
        ref self, idx: Int
    ) raises SqlError -> BorrowedSqlRow[origin_of(self)]:
        if self._handle == c_size_t(0) or idx < 0 or idx >= self.len():
            raise SqlError.row_absent()
        return BorrowedSqlRow[origin_of(self)](self._handle, c_size_t(idx))


struct BorrowedCursorRow[origin: ImmOrigin](
    Copyable, ImplicitlyCopyable, Movable
):
    """Zero-copy borrowed view of the single live row currently held by a streaming `SqlCursor`.
    """

    var _cursor_handle: c_size_t

    def __init__(out self, cursor_handle: c_size_t):
        self._cursor_handle = cursor_handle

    def column_count(self) -> Int:
        return Int(ffi_sql_cursor_row_column_count(self._cursor_handle))

    def column_name(
        self, col_idx: Int
    ) raises SqlError -> StringSpan[Self.origin]:
        if col_idx < 0:
            raise SqlError.from_status(SqlError.Decode)
        var raw = CMojoSlice.empty()
        var status = ffi_sql_cursor_row_column_name(
            self._cursor_handle, c_size_t(col_idx), raw
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return _slice_to_borrowed_text[Self.origin](raw)

    def is_null(self, col_idx: Int) raises SqlError -> Bool:
        if col_idx < 0:
            raise SqlError.from_status(SqlError.Decode)
        var flag = UInt8(0)
        var status = ffi_sql_cursor_row_is_null(
            self._cursor_handle, c_size_t(col_idx), flag
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return flag != UInt8(0)

    def get_i64(self, col_idx: Int) raises SqlError -> Int64:
        if col_idx < 0:
            raise SqlError.from_status(SqlError.Decode)
        var out = Int64(0)
        var status = ffi_sql_cursor_row_get_i64(
            self._cursor_handle, c_size_t(col_idx), out
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return out

    def get_f64(self, col_idx: Int) raises SqlError -> Float64:
        if col_idx < 0:
            raise SqlError.from_status(SqlError.Decode)
        var out = Float64(0.0)
        var status = ffi_sql_cursor_row_get_f64(
            self._cursor_handle, c_size_t(col_idx), out
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return out

    def get_text(self, col_idx: Int) raises SqlError -> StringSpan[Self.origin]:
        if col_idx < 0:
            raise SqlError.from_status(SqlError.Decode)
        var raw = CMojoSlice.empty()
        var status = ffi_sql_cursor_row_get_text(
            self._cursor_handle, c_size_t(col_idx), raw
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return _slice_to_borrowed_text[Self.origin](raw)

    def get_blob(
        self, col_idx: Int
    ) raises SqlError -> Span[mut=False, UInt8, Self.origin]:
        if col_idx < 0:
            raise SqlError.from_status(SqlError.Decode)
        var raw = CMojoSlice.empty()
        var status = ffi_sql_cursor_row_get_blob(
            self._cursor_handle, c_size_t(col_idx), raw
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return _slice_to_borrowed_bytes[Self.origin](raw)

    def copy_text_into_region(
        self, col_idx: Int, allocator: RegionAllocator
    ) raises SqlError -> RegionAllocation:
        """Copy a borrowed UTF-8 column into consumer's own `RegionAllocator` when it must outlive the cursor row.
        """
        var text = self.get_text(col_idx)
        try:
            return _copy_span_into_region(text.as_bytes(), allocator)
        except err:
            raise SqlError.from_memory(err)

    def copy_blob_into_region(
        self, col_idx: Int, allocator: RegionAllocator
    ) raises SqlError -> RegionAllocation:
        """Copy a borrowed BLOB column into consumer's own `RegionAllocator` when it must outlive the cursor row.
        """
        var blob = self.get_blob(col_idx)
        try:
            return _copy_span_into_region(blob, allocator)
        except err:
            raise SqlError.from_memory(err)
