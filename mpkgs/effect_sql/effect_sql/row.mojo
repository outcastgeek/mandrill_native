"""Zero-copy origin-bound SQL row accessors, row-returning batch result sets, `RowDecoder`, and `CellCodec`.

`BorrowedSqlRow[origin]`, `BorrowedCursorRow[origin]`, and `BorrowedBatchRow[origin]`
return `StringSpan[Self.origin]` and `Span[mut=False, UInt8, Self.origin]` pointing
directly into `TursoRow`'s slab memory inside the consumer's `sql.row_lanes` partition —
zero copies and zero heap allocations.
"""

from std.ffi import c_size_t
from std.math import isfinite
from effect import MemoryError, RegionAllocation, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from .errors import SqlError
from .ffi import (
    CMojoSlice,
    SQL_OK,
    ffi_sql_batch_results_destroy,
    ffi_sql_batch_results_item_info,
    ffi_sql_batch_results_len,
    ffi_sql_batch_results_row_column_count,
    ffi_sql_batch_results_row_column_index,
    ffi_sql_batch_results_row_column_name,
    ffi_sql_batch_results_row_get_blob,
    ffi_sql_batch_results_row_get_f64,
    ffi_sql_batch_results_row_get_i64,
    ffi_sql_batch_results_row_get_text,
    ffi_sql_batch_results_row_is_null,
    ffi_sql_cursor_row_column_count,
    ffi_sql_cursor_row_column_index,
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


def _is_valid_decimal_text(raw: Span[mut=False, UInt8, _]) -> Bool:
    """Validate canonical SQL decimal text (`[+-]?digits(.digits)?`, zero whitespace/NaN)."""
    var n = len(raw)
    if n == 0:
        return False
    var idx = 0
    if raw[0] == UInt8(43) or raw[0] == UInt8(45):  # '+' or '-'
        idx = 1
        if idx >= n:
            return False
    var saw_digit = False
    var saw_dot = False
    while idx < n:
        var b = raw[idx]
        if b >= UInt8(48) and b <= UInt8(57):
            saw_digit = True
        elif b == UInt8(46) and not saw_dot:
            saw_dot = True
            if idx + 1 >= n:
                return False
        else:
            return False
        idx += 1
    return saw_digit


trait SqlRowView:
    """Common zero-copy column reading interface implemented by row set, cursor, and batch rows."""

    def column_count(self) -> Int: ...
    def column_index(self, name: StaticString) raises SqlError -> Int: ...
    def is_null(self, col_idx: Int) raises SqlError -> Bool: ...
    def get_i64(self, col_idx: Int) raises SqlError -> Int64: ...
    def get_f64(self, col_idx: Int) raises SqlError -> Float64: ...
    def get_text_span[
        o: ImmOrigin, //
    ](ref[o] self, col_idx: Int) raises SqlError -> StringSpan[o]: ...
    def get_blob_span[
        o: ImmOrigin, //
    ](ref[o] self, col_idx: Int) raises SqlError -> Span[mut=False, UInt8, o]: ...


struct BorrowedSqlRow[origin: ImmOrigin](
    Copyable, ImplicitlyCopyable, Movable, SqlRowView
):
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
            raise SqlError.decode()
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
            raise SqlError.decode()
        var flag = UInt8(0)
        var status = ffi_sql_rows_is_null(
            self._rows_handle, self._row_idx, c_size_t(col_idx), flag
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return flag != UInt8(0)

    def get_i64(self, col_idx: Int) raises SqlError -> Int64:
        if col_idx < 0:
            raise SqlError.decode()
        var out = Int64(0)
        var status = ffi_sql_rows_get_i64(
            self._rows_handle, self._row_idx, c_size_t(col_idx), out
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return out

    def get_f64(self, col_idx: Int) raises SqlError -> Float64:
        if col_idx < 0:
            raise SqlError.decode()
        var out = Float64(0.0)
        var status = ffi_sql_rows_get_f64(
            self._rows_handle, self._row_idx, c_size_t(col_idx), out
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return out

    def get_text(self, col_idx: Int) raises SqlError -> StringSpan[Self.origin]:
        """Borrow UTF-8 column bytes directly from `PreparedSqlRowLanes` with zero copies."""
        if col_idx < 0:
            raise SqlError.decode()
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
        """Borrow raw BLOB bytes directly from `PreparedSqlRowLanes` with zero copies."""
        if col_idx < 0:
            raise SqlError.decode()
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
        var text = self.get_text(col_idx)
        try:
            return _copy_span_into_region(text.as_bytes(), allocator)
        except err:
            raise SqlError.from_memory(err)

    def copy_blob_into_region(
        self, col_idx: Int, allocator: RegionAllocator
    ) raises SqlError -> RegionAllocation:
        var blob = self.get_blob(col_idx)
        try:
            return _copy_span_into_region(blob, allocator)
        except err:
            raise SqlError.from_memory(err)

    def get_text_span[
        o: ImmOrigin, //
    ](ref[o] self, col_idx: Int) raises SqlError -> StringSpan[o]:
        var s = self.get_text(col_idx)
        var raw = CMojoSlice(
            c_size_t(Int(s.as_bytes().unsafe_ptr())), c_size_t(s.byte_length())
        )
        return _slice_to_borrowed_text[o](raw)

    def get_blob_span[
        o: ImmOrigin, //
    ](ref[o] self, col_idx: Int) raises SqlError -> Span[mut=False, UInt8, o]:
        var b = self.get_blob(col_idx)
        var raw = CMojoSlice(c_size_t(Int(b.unsafe_ptr())), c_size_t(len(b)))
        return _slice_to_borrowed_bytes[o](raw)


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

    def decode_all[Dec: RowDecoder](ref self) raises SqlError -> List[Dec.Output]:
        """Decode every row in this result set via typed `RowDecoder` `Dec`."""
        var n = self.len()
        var out = List[Dec.Output](capacity=n)
        for i in range(n):
            var r = self.row(i)
            out.append(Dec.decode(r))
        return out^


struct BorrowedCursorRow[origin: ImmOrigin](
    Copyable, ImplicitlyCopyable, Movable, SqlRowView
):
    """Zero-copy borrowed view of the single live row currently held by a streaming `SqlCursor`."""

    var _cursor_handle: c_size_t

    def __init__(out self, cursor_handle: c_size_t):
        self._cursor_handle = cursor_handle

    def column_count(self) -> Int:
        return Int(ffi_sql_cursor_row_column_count(self._cursor_handle))

    def column_name(
        self, col_idx: Int
    ) raises SqlError -> StringSpan[Self.origin]:
        if col_idx < 0:
            raise SqlError.decode()
        var raw = CMojoSlice.empty()
        var status = ffi_sql_cursor_row_column_name(
            self._cursor_handle, c_size_t(col_idx), raw
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return _slice_to_borrowed_text[Self.origin](raw)

    def column_index(self, name: StaticString) raises SqlError -> Int:
        var col_idx = c_size_t(0)
        var status = ffi_sql_cursor_row_column_index(
            self._cursor_handle,
            CMojoSlice.from_static(name),
            col_idx,
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return Int(col_idx)

    def is_null(self, col_idx: Int) raises SqlError -> Bool:
        if col_idx < 0:
            raise SqlError.decode()
        var flag = UInt8(0)
        var status = ffi_sql_cursor_row_is_null(
            self._cursor_handle, c_size_t(col_idx), flag
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return flag != UInt8(0)

    def get_i64(self, col_idx: Int) raises SqlError -> Int64:
        if col_idx < 0:
            raise SqlError.decode()
        var out = Int64(0)
        var status = ffi_sql_cursor_row_get_i64(
            self._cursor_handle, c_size_t(col_idx), out
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return out

    def get_f64(self, col_idx: Int) raises SqlError -> Float64:
        if col_idx < 0:
            raise SqlError.decode()
        var out = Float64(0.0)
        var status = ffi_sql_cursor_row_get_f64(
            self._cursor_handle, c_size_t(col_idx), out
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return out

    def get_text(self, col_idx: Int) raises SqlError -> StringSpan[Self.origin]:
        if col_idx < 0:
            raise SqlError.decode()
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
            raise SqlError.decode()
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
        var text = self.get_text(col_idx)
        try:
            return _copy_span_into_region(text.as_bytes(), allocator)
        except err:
            raise SqlError.from_memory(err)

    def copy_blob_into_region(
        self, col_idx: Int, allocator: RegionAllocator
    ) raises SqlError -> RegionAllocation:
        var blob = self.get_blob(col_idx)
        try:
            return _copy_span_into_region(blob, allocator)
        except err:
            raise SqlError.from_memory(err)

    def get_text_span[
        o: ImmOrigin, //
    ](ref[o] self, col_idx: Int) raises SqlError -> StringSpan[o]:
        var s = self.get_text(col_idx)
        var raw = CMojoSlice(
            c_size_t(Int(s.as_bytes().unsafe_ptr())), c_size_t(s.byte_length())
        )
        return _slice_to_borrowed_text[o](raw)

    def get_blob_span[
        o: ImmOrigin, //
    ](ref[o] self, col_idx: Int) raises SqlError -> Span[mut=False, UInt8, o]:
        var b = self.get_blob(col_idx)
        var raw = CMojoSlice(c_size_t(Int(b.unsafe_ptr())), c_size_t(len(b)))
        return _slice_to_borrowed_bytes[o](raw)


@fieldwise_init
struct BatchItemInfo(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Metadata for one item inside a row-returning `SqlBatchResultSet`."""

    var statement_index: Int
    var is_row: Bool
    var rows_affected: UInt64
    var last_insert_rowid: Int64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


struct BorrowedBatchRow[origin: ImmOrigin](
    Copyable, ImplicitlyCopyable, Movable, SqlRowView
):
    """Zero-copy borrowed view of one returned row item inside a live `SqlBatchResultSet`."""

    var _results_handle: c_size_t
    var _item_idx: c_size_t

    def __init__(out self, results_handle: c_size_t, item_idx: c_size_t):
        self._results_handle = results_handle
        self._item_idx = item_idx

    def column_count(self) -> Int:
        return Int(
            ffi_sql_batch_results_row_column_count(
                self._results_handle, self._item_idx
            )
        )

    def column_name(
        self, col_idx: Int
    ) raises SqlError -> StringSpan[Self.origin]:
        if col_idx < 0:
            raise SqlError.decode()
        var raw = CMojoSlice.empty()
        var status = ffi_sql_batch_results_row_column_name(
            self._results_handle, self._item_idx, c_size_t(col_idx), raw
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return _slice_to_borrowed_text[Self.origin](raw)

    def column_index(self, name: StaticString) raises SqlError -> Int:
        var col_idx = c_size_t(0)
        var status = ffi_sql_batch_results_row_column_index(
            self._results_handle,
            self._item_idx,
            CMojoSlice.from_static(name),
            col_idx,
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return Int(col_idx)

    def is_null(self, col_idx: Int) raises SqlError -> Bool:
        if col_idx < 0:
            raise SqlError.decode()
        var flag = UInt8(0)
        var status = ffi_sql_batch_results_row_is_null(
            self._results_handle, self._item_idx, c_size_t(col_idx), flag
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return flag != UInt8(0)

    def get_i64(self, col_idx: Int) raises SqlError -> Int64:
        if col_idx < 0:
            raise SqlError.decode()
        var out = Int64(0)
        var status = ffi_sql_batch_results_row_get_i64(
            self._results_handle, self._item_idx, c_size_t(col_idx), out
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return out

    def get_f64(self, col_idx: Int) raises SqlError -> Float64:
        if col_idx < 0:
            raise SqlError.decode()
        var out = Float64(0.0)
        var status = ffi_sql_batch_results_row_get_f64(
            self._results_handle, self._item_idx, c_size_t(col_idx), out
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return out

    def get_text(self, col_idx: Int) raises SqlError -> StringSpan[Self.origin]:
        if col_idx < 0:
            raise SqlError.decode()
        var raw = CMojoSlice.empty()
        var status = ffi_sql_batch_results_row_get_text(
            self._results_handle, self._item_idx, c_size_t(col_idx), raw
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return _slice_to_borrowed_text[Self.origin](raw)

    def get_blob(
        self, col_idx: Int
    ) raises SqlError -> Span[mut=False, UInt8, Self.origin]:
        if col_idx < 0:
            raise SqlError.decode()
        var raw = CMojoSlice.empty()
        var status = ffi_sql_batch_results_row_get_blob(
            self._results_handle, self._item_idx, c_size_t(col_idx), raw
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return _slice_to_borrowed_bytes[Self.origin](raw)

    def get_text_span[
        o: ImmOrigin, //
    ](ref[o] self, col_idx: Int) raises SqlError -> StringSpan[o]:
        var s = self.get_text(col_idx)
        var raw = CMojoSlice(
            c_size_t(Int(s.as_bytes().unsafe_ptr())), c_size_t(s.byte_length())
        )
        return _slice_to_borrowed_text[o](raw)

    def get_blob_span[
        o: ImmOrigin, //
    ](ref[o] self, col_idx: Int) raises SqlError -> Span[mut=False, UInt8, o]:
        var b = self.get_blob(col_idx)
        var raw = CMojoSlice(c_size_t(Int(b.unsafe_ptr())), c_size_t(len(b)))
        return _slice_to_borrowed_bytes[o](raw)


struct SqlBatchResultSet(Movable, UnsafeAuditedCapture):
    """Owned regional result set for row-returning `batch_with_results` (`PreparedSqlBatchItem`)."""

    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, handle: c_size_t):
        self._handle = handle

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_sql_batch_results_destroy(self._handle)

    def len(self) -> Int:
        if self._handle == c_size_t(0):
            return 0
        return Int(ffi_sql_batch_results_len(self._handle))

    def is_empty(self) -> Bool:
        return self.len() == 0

    def item_info(self, idx: Int) raises SqlError -> BatchItemInfo:
        if self._handle == c_size_t(0) or idx < 0 or idx >= self.len():
            raise SqlError.row_absent()
        var stmt_idx = c_size_t(0)
        var is_row = UInt8(0)
        var affected = UInt64(0)
        var last_id = Int64(0)
        var status = ffi_sql_batch_results_item_info(
            self._handle,
            c_size_t(idx),
            stmt_idx,
            is_row,
            affected,
            last_id,
        )
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return BatchItemInfo(
            Int(stmt_idx), is_row != UInt8(0), affected, last_id
        )

    def row(
        ref self, idx: Int
    ) raises SqlError -> BorrowedBatchRow[origin_of(self)]:
        var info = self.item_info(idx)
        if not info.is_row:
            raise SqlError.row_absent()
        return BorrowedBatchRow[origin_of(self)](self._handle, c_size_t(idx))

    def total_rows_affected(self) raises SqlError -> UInt64:
        var total = UInt64(0)
        for i in range(self.len()):
            var info = self.item_info(i)
            if not info.is_row:
                total += info.rows_affected
        return total


# ---------------------------------------------------------------------------
# Typed `RowDecoder` & `CellCodec` (mirrors `crates/effect_sql::row`)
# ---------------------------------------------------------------------------


trait RowDecoder:
    """Typed zero-copy SQL row projection from `BorrowedSqlRow[o]`."""

    comptime Output: Movable & Deinitable

    @staticmethod
    def decode[o: ImmOrigin](row: BorrowedSqlRow[o]) raises SqlError -> Self.Output: ...


struct StaticChoices[*choices: StaticString](
    Copyable, ImplicitlyCopyable, Movable
):
    """Compile-time closed set of allowed string values for `CellCodec.choice_text`."""

    def __init__(out self):
        pass

    @staticmethod
    def contains(value: StringSpan[_]) -> Bool:
        var vb = value.as_bytes()
        comptime for i in range(len(Self.choices)):
            var cb = Self.choices[i].as_bytes()
            if len(vb) == len(cb):
                var same = True
                for k in range(len(vb)):
                    if vb[k] != cb[k]:
                        same = False
                        break
                if same:
                    return True
        return False


struct CellCodec:
    """Validated named-column SQL cell decoders mirroring `crates/effect_sql::CellCodec`."""

    @staticmethod
    def i64[R: SqlRowView](row: R, col: StaticString) raises SqlError -> Int64:
        var idx = row.column_index(col)
        return row.get_i64(idx)

    @staticmethod
    def i64_positive[
        R: SqlRowView
    ](row: R, col: StaticString) raises SqlError -> Int64:
        var v = CellCodec.i64(row, col)
        if v <= Int64(0):
            raise SqlError.decode()
        return v

    @staticmethod
    def i64_non_negative[
        R: SqlRowView
    ](row: R, col: StaticString) raises SqlError -> Int64:
        var v = CellCodec.i64(row, col)
        if v < Int64(0):
            raise SqlError.decode()
        return v

    @staticmethod
    def f64[R: SqlRowView](row: R, col: StaticString) raises SqlError -> Float64:
        var idx = row.column_index(col)
        return row.get_f64(idx)

    @staticmethod
    def finite_real[
        R: SqlRowView
    ](row: R, col: StaticString) raises SqlError -> Float64:
        """Decode finite `REAL` (`Float64`), rejecting `NaN` and `+/-Inf` with `SqlError.Decode`."""
        var v = CellCodec.f64(row, col)
        if not isfinite(v):
            raise SqlError.decode()
        return v

    @staticmethod
    def bool_strict[
        R: SqlRowView
    ](row: R, col: StaticString) raises SqlError -> Bool:
        """Decode strict SQL integer boolean (`0` -> False, `1` -> True; rejects all other ints)."""
        var v = CellCodec.i64(row, col)
        if v == Int64(0):
            return False
        if v == Int64(1):
            return True
        raise SqlError.decode()

    @staticmethod
    def text[
        R: SqlRowView
    ](row: R, col: StaticString) raises SqlError -> String:
        var idx = row.column_index(col)
        return String(row.get_text_span(idx))

    @staticmethod
    def text_span[
        o: ImmOrigin, //
    ](row: BorrowedSqlRow[o], col: StaticString) raises SqlError -> StringSpan[o]:
        var idx = row.column_index(col)
        return row.get_text(idx)

    @staticmethod
    def non_empty_text[
        R: SqlRowView
    ](row: R, col: StaticString) raises SqlError -> String:
        var idx = row.column_index(col)
        var span = row.get_text_span(idx)
        if len(span.as_bytes()) == 0:
            raise SqlError.decode()
        return String(span)

    @staticmethod
    def decimal_text[
        R: SqlRowView
    ](row: R, col: StaticString) raises SqlError -> String:
        """Decode canonical decimal string (`[+-]?digits(.digits)?`), rejecting malformed input."""
        var idx = row.column_index(col)
        var span = row.get_text_span(idx)
        if not _is_valid_decimal_text(span.as_bytes()):
            raise SqlError.decode()
        return String(span)

    @staticmethod
    def blob[
        R: SqlRowView
    ](row: R, col: StaticString) raises SqlError -> List[UInt8]:
        var idx = row.column_index(col)
        var span = row.get_blob_span(idx)
        var out = List[UInt8](capacity=len(span))
        for i in range(len(span)):
            out.append(span[i])
        return out^

    @staticmethod
    def optional_i64[
        R: SqlRowView
    ](row: R, col: StaticString) raises SqlError -> Optional[Int64]:
        var idx = row.column_index(col)
        if row.is_null(idx):
            return None
        return row.get_i64(idx)

    @staticmethod
    def optional_f64[
        R: SqlRowView
    ](row: R, col: StaticString) raises SqlError -> Optional[Float64]:
        var idx = row.column_index(col)
        if row.is_null(idx):
            return None
        return row.get_f64(idx)

    @staticmethod
    def optional_text[
        R: SqlRowView
    ](row: R, col: StaticString) raises SqlError -> Optional[String]:
        var idx = row.column_index(col)
        if row.is_null(idx):
            return None
        return String(row.get_text_span(idx))

    @staticmethod
    def optional_blob[
        R: SqlRowView
    ](row: R, col: StaticString) raises SqlError -> Optional[List[UInt8]]:
        var idx = row.column_index(col)
        if row.is_null(idx):
            return None
        var span = row.get_blob_span(idx)
        var out = List[UInt8](capacity=len(span))
        for i in range(len(span)):
            out.append(span[i])
        return out^

    @staticmethod
    def choice_text[
        *choices: StaticString, R: SqlRowView
    ](
        row: R, col: StaticString, _allowed: StaticChoices[*choices]
    ) raises SqlError -> String:
        """Decode text column constrained to a compile-time closed set `StaticChoices[...]`."""
        var idx = row.column_index(col)
        var span = row.get_text_span(idx)
        if not StaticChoices[*choices].contains(span):
            raise SqlError.decode()
        return String(span)

    @staticmethod
    def validate[
        T: Movable & Deinitable, pred: def(T) thin -> Bool
    ](var value: T) raises SqlError -> T:
        """Validate decoded value `value` against `pred`, raising `SqlError.Decode` on failure."""
        if not pred(value):
            raise SqlError.decode()
        return value^

    @staticmethod
    def refine[
        T: Movable & Deinitable,
        U: Movable & Deinitable,
        transform: def(var T) thin raises SqlError -> U,
    ](var value: T) raises SqlError -> U:
        """Refine decoded value `T` into domain value `U` via fallible `transform`."""
        return transform(value^)
