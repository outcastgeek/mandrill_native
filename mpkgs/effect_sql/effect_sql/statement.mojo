"""Compile-time SQL identifier/schema validators, explicit WHERE predicates, and affine statements.

Enforces three structural safety invariants at compile time in Mojo 1.3:
  1. `StaticIdentifier[Name]` rejects empty, NUL-containing, or whitespace-only dot segments.
  2. `StaticInsert[Table, Cols]` and `StaticUpdate[Table, Cols]` reject duplicate columns
     and empty column lists at compile time, and `StaticUpdate.build` requires an explicit
     `SqlPredicate` `WHERE` clause by type.
  3. `OneShotStatement` and `SqlBatch` are affine move-only (`Movable`, NOT `Copyable`),
     preventing accidental statement reuse after submission.
"""

from std.builtin.tuple import __TupleLike
from effect import MemoryError, PreparedMemory, PreparedValues
from effect.core.capture import UnsafeAuditedCapture
from .errors import SqlError
from .ffi import (
    CMojoSlice,
    CSqlParam,
    SQL_PARAM_BLOB,
    SQL_PARAM_FLOAT64,
    SQL_PARAM_INT64,
    SQL_PARAM_NULL,
    SQL_PARAM_TEXT,
)

# Internal discriminant for zero-heap `StaticString` text parameters (emitted as `SQL_PARAM_TEXT`).
comptime _SQL_PARAM_TEXT_STATIC = UInt8(5)


# Authoritative ASCII byte codes for SQL identifier validation & double-quote escaping.
comptime _ASCII_NUL = UInt8(0)
comptime _ASCII_TAB = UInt8(9)
comptime _ASCII_LF = UInt8(10)
comptime _ASCII_CR = UInt8(13)
comptime _ASCII_SPACE = UInt8(32)
comptime _ASCII_DOUBLE_QUOTE = UInt8(34)
comptime _ASCII_DOT = UInt8(46)


def _is_valid_sql_ident(name: StaticString) -> Bool:
    """Validate SQL identifier rules matching `crates/effect_sql/src/statement.rs`.
    """
    var raw = name.as_bytes()
    var n = len(raw)
    if n == 0:
        return False
    var seg_non_ws = 0
    for i in range(n):
        var b = raw[i]
        if b == _ASCII_NUL:
            return False
        if b == _ASCII_DOT:
            if seg_non_ws == 0:
                return False
            seg_non_ws = 0
        else:
            if (
                b != _ASCII_SPACE
                and b != _ASCII_TAB
                and b != _ASCII_LF
                and b != _ASCII_CR
            ):
                seg_non_ws += 1
    return seg_non_ws > 0


def _static_str_eq(a: StaticString, b: StaticString) -> Bool:
    var ab = a.as_bytes()
    var bb = b.as_bytes()
    if len(ab) != len(bb):
        return False
    for i in range(len(ab)):
        if ab[i] != bb[i]:
            return False
    return True


def _write_quoted_ident(mut out: String, raw: StaticString):
    """Append double-quoted dot-separated SQL identifier segments (doubling inner quotes).
    """
    var bytes = raw.as_bytes()
    var n = len(bytes)
    var seg_start = 0
    var first_seg = True
    for i in range(n + 1):
        var at_end = i == n
        var is_dot = False
        if not at_end:
            is_dot = bytes[i] == _ASCII_DOT
        if at_end or is_dot:
            if not first_seg:
                out += "."
            first_seg = False
            out += '"'
            var chunk_start = seg_start
            for j in range(seg_start, i):
                if bytes[j] == _ASCII_DOUBLE_QUOTE:
                    if j > chunk_start:
                        out += StringSpan(unsafe_from_utf8=bytes[chunk_start:j])
                    out += '""'
                    chunk_start = j + 1
            if i > chunk_start:
                out += StringSpan(unsafe_from_utf8=bytes[chunk_start:i])
            out += '"'
            seg_start = i + 1


struct StaticIdentifier[Name: StaticString](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Compile-time validated SQL identifier (table, column, or schema-qualified name).
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert _is_valid_sql_ident(Self.Name), (
            "StaticIdentifier requires a non-empty, NUL-free SQL identifier"
            " with non-whitespace dot segments"
        )

    @staticmethod
    def raw_name() -> StaticString:
        comptime assert _is_valid_sql_ident(
            Self.Name
        ), "StaticIdentifier requires a valid SQL identifier"
        return Self.Name

    def write_quoted(self, mut out: String):
        _write_quoted_ident(out, Self.Name)


trait StaticColSpec:
    """Compile-time column declaration pairing a validated SQL column name."""

    comptime ColName: StaticString


struct StaticCol[Name: StaticString](
    Copyable, ImplicitlyCopyable, Movable, StaticColSpec, UnsafeAuditedCapture
):
    """Validated compile-time column marker for `StaticInsert` and `StaticUpdate`.
    """

    comptime ColName = Self.Name

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert _is_valid_sql_ident(
            Self.Name
        ), "StaticCol requires a valid non-empty SQL column identifier"


struct SqlParamValue(Copyable, Movable, UnsafeAuditedCapture):
    """Owned typed SQL bind value bridged cleanly into `PreparedSqlStatementPool`.
    """

    var kind: UInt8
    var i64_val: Int64
    var f64_val: Float64
    var static_text: StaticString
    var text_val: String
    var blob_val: List[UInt8]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        kind: UInt8,
        i64_val: Int64,
        f64_val: Float64,
        var text_val: String,
        var blob_val: List[UInt8],
        static_text: StaticString = "",
    ):
        self.kind = kind
        self.i64_val = i64_val
        self.f64_val = f64_val
        self.static_text = static_text
        self.text_val = text_val^
        self.blob_val = blob_val^

    def __init__(out self, *, copy: Self):
        self.kind = copy.kind
        self.i64_val = copy.i64_val
        self.f64_val = copy.f64_val
        self.static_text = copy.static_text
        self.text_val = copy.text_val.copy()
        self.blob_val = copy.blob_val.copy()

    @staticmethod
    def null() -> Self:
        return Self(
            SQL_PARAM_NULL, Int64(0), Float64(0.0), String(""), List[UInt8]()
        )

    @staticmethod
    def int64(val: Int64) -> Self:
        return Self(
            SQL_PARAM_INT64, val, Float64(0.0), String(""), List[UInt8]()
        )

    @staticmethod
    def float64(val: Float64) -> Self:
        return Self(SQL_PARAM_FLOAT64, Int64(0), val, String(""), List[UInt8]())

    @staticmethod
    def text(var val: String) -> Self:
        return Self(SQL_PARAM_TEXT, Int64(0), Float64(0.0), val^, List[UInt8]())

    @staticmethod
    def text_static(val: StaticString) -> Self:
        return Self(
            _SQL_PARAM_TEXT_STATIC,
            Int64(0),
            Float64(0.0),
            String(""),
            List[UInt8](),
            val,
        )

    @staticmethod
    def blob(var val: List[UInt8]) -> Self:
        return Self(SQL_PARAM_BLOB, Int64(0), Float64(0.0), String(""), val^)

    def to_c_param(self) -> CSqlParam:
        """Borrow a `CSqlParam` pointing into `self` for synchronous Rust FFI staging.
        """
        match self.kind:
            case == SQL_PARAM_NULL:
                return CSqlParam.null()
            case == SQL_PARAM_INT64:
                return CSqlParam.int64(self.i64_val)
            case == SQL_PARAM_FLOAT64:
                return CSqlParam.float64(self.f64_val)
            case == SQL_PARAM_TEXT:
                return CSqlParam.text(
                    CMojoSlice.from_span(self.text_val.as_bytes())
                )
            case == _SQL_PARAM_TEXT_STATIC:
                return CSqlParam.text(CMojoSlice.from_static(self.static_text))
            case == SQL_PARAM_BLOB:
                return CSqlParam.blob(CMojoSlice.from_span(Span(self.blob_val)))
            case _:
                return CSqlParam.null()


struct OneShotStatement(Movable, UnsafeAuditedCapture):
    """Affine move-only SQL statement consumed once by execution or batch submission.

    Intentionally NOT `Copyable`: attempting to reuse a statement after passing `stmt^`
    to `execute`, `scalar_i64`, `query_rows`, `open_cursor`, or `SqlBatch.push` is a
    compile-time error in Mojo 1.3.
    """

    var _static_sql: StaticString
    var _sql: String
    var _params: List[SqlParamValue]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var sql: String, var params: List[SqlParamValue]):
        self._static_sql = ""
        self._sql = sql^
        self._params = params^

    def __init__(out self, *, static_sql: StaticString):
        self._static_sql = static_sql
        self._sql = String("")
        self._params = List[SqlParamValue]()

    @staticmethod
    def static_sql(sql: StaticString) raises SqlError -> Self:
        if len(sql.as_bytes()) == 0:
            raise SqlError.invalid()
        return Self(static_sql=sql)

    def sql_slice(self) -> CMojoSlice:
        if len(self._static_sql.as_bytes()) > 0:
            return CMojoSlice.from_static(self._static_sql)
        return CMojoSlice.from_span(self._sql.as_bytes())

    def param_count(self) -> Int:
        return len(self._params)

    def param_c_at(self, idx: Int) -> CSqlParam:
        return self._params[idx].to_c_param()

    def build_c_params_in(
        self, memory: PreparedMemory
    ) raises MemoryError -> PreparedValues[CSqlParam]:
        """Stage C-ABI parameter descriptors strictly inside consumer's regional `memory`.
        """
        var n = len(self._params)
        var out = PreparedValues[CSqlParam](memory, n)
        for i in range(n):
            out.append(self._params[i].to_c_param())
        return out^


struct SqlPredicate(Movable, UnsafeAuditedCapture):
    """Explicit structured SQL `WHERE` predicate required by `StaticUpdate.build`.
    """

    var _sql: String
    var _params: List[SqlParamValue]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var sql: String, var params: List[SqlParamValue]):
        self._sql = sql^
        self._params = params^

    @staticmethod
    def equal_i64[Col: StaticString](val: Int64) -> Self:
        var ident = StaticIdentifier[Col]()
        var sql = String("")
        ident.write_quoted(sql)
        sql += " = ?"
        var params = List[SqlParamValue](capacity=1)
        params.append(SqlParamValue.int64(val))
        return Self(sql^, params^)

    @staticmethod
    def equal_f64[Col: StaticString](val: Float64) -> Self:
        var ident = StaticIdentifier[Col]()
        var sql = String("")
        ident.write_quoted(sql)
        sql += " = ?"
        var params = List[SqlParamValue](capacity=1)
        params.append(SqlParamValue.float64(val))
        return Self(sql^, params^)

    @staticmethod
    def equal_text[Col: StaticString](var val: String) -> Self:
        var ident = StaticIdentifier[Col]()
        var sql = String("")
        ident.write_quoted(sql)
        sql += " = ?"
        var params = List[SqlParamValue](capacity=1)
        params.append(SqlParamValue.text(val^))
        return Self(sql^, params^)

    @staticmethod
    def equal_text_static[Col: StaticString](val: StaticString) -> Self:
        var ident = StaticIdentifier[Col]()
        var sql = String("")
        ident.write_quoted(sql)
        sql += " = ?"
        var params = List[SqlParamValue](capacity=1)
        params.append(SqlParamValue.text_static(val))
        return Self(sql^, params^)

    @staticmethod
    def is_null[Col: StaticString]() -> Self:
        var ident = StaticIdentifier[Col]()
        var sql = String("")
        ident.write_quoted(sql)
        sql += " IS NULL"
        return Self(sql^, List[SqlParamValue]())

    @staticmethod
    def is_not_null[Col: StaticString]() -> Self:
        var ident = StaticIdentifier[Col]()
        var sql = String("")
        ident.write_quoted(sql)
        sql += " IS NOT NULL"
        return Self(sql^, List[SqlParamValue]())

    def and_(deinit self, var rhs: SqlPredicate) -> Self:
        var combined = String("(")
        combined += self._sql
        combined += ") AND ("
        combined += rhs._sql
        combined += ")"
        var params = self._params^
        for i in range(len(rhs._params)):
            params.append(rhs._params[i].copy())
        return Self(combined^, params^)


struct StatementBuilder(Movable, UnsafeAuditedCapture):
    """Composable SQL statement builder emitting affine `OneShotStatement` values.
    """

    var _sql: String
    var _params: List[SqlParamValue]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        self._sql = String("")
        self._params = List[SqlParamValue]()

    def text(mut self, fragment: StaticString):
        self._sql += fragment

    def text_str(mut self, fragment: String):
        self._sql += fragment

    def identifier[Name: StaticString](mut self):
        var ident = StaticIdentifier[Name]()
        ident.write_quoted(self._sql)

    def param_null(mut self):
        self._sql += "?"
        self._params.append(SqlParamValue.null())

    def param_i64(mut self, val: Int64):
        self._sql += "?"
        self._params.append(SqlParamValue.int64(val))

    def param_f64(mut self, val: Float64):
        self._sql += "?"
        self._params.append(SqlParamValue.float64(val))

    def param_text(mut self, var val: String):
        self._sql += "?"
        self._params.append(SqlParamValue.text(val^))

    def param_text_static(mut self, val: StaticString):
        self._sql += "?"
        self._params.append(SqlParamValue.text_static(val))

    def param_blob(mut self, var val: List[UInt8]):
        self._sql += "?"
        self._params.append(SqlParamValue.blob(val^))

    def bind_param_only(mut self, var val: SqlParamValue):
        """Append a bind parameter when `?` was already written via `.text(...)`.
        """
        self._params.append(val^)

    def where_predicate(mut self, var pred: SqlPredicate):
        self._sql += " WHERE "
        self._sql += pred._sql
        for i in range(len(pred._params)):
            self._params.append(pred._params[i].copy())

    def finish(deinit self) raises SqlError -> OneShotStatement:
        if len(self._sql.as_bytes()) == 0:
            raise SqlError.invalid()
        return OneShotStatement(self._sql^, self._params^)


def _validate_table_and_cols[Table: StaticString, Cols: __TupleLike]():
    comptime assert _is_valid_sql_ident(Table), (
        "SQL table identifier must be non-empty, NUL-free, with valid dot"
        " segments"
    )
    comptime entries = TypeList[Trait=AnyType, Cols.__element_types]()
    comptime n = len(entries)
    comptime assert (
        n > 0
    ), "Static SQL column tuple must contain at least one StaticCol"
    comptime for i in range(n):
        comptime assert conforms_to(
            entries[i], StaticColSpec
        ), "Every column tuple element must be StaticCol[Name]"
        comptime if conforms_to(entries[i], StaticColSpec):
            comptime col_i = entries[i].ColName
            comptime assert _is_valid_sql_ident(
                col_i
            ), "Every StaticCol name must be a valid SQL identifier"
            comptime for j in range(i + 1, n):
                comptime if conforms_to(entries[j], StaticColSpec):
                    comptime assert not _static_str_eq(
                        col_i, entries[j].ColName
                    ), (
                        "Duplicate column name in StaticInsert/StaticUpdate is"
                        " forbidden"
                    )


struct StaticInsert[Table: StaticString, Cols: __TupleLike](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Compile-time validated `INSERT INTO <table> (<cols>) VALUES (?, ...)`.

    Rejects invalid table/column identifiers, empty column lists, and duplicate column
    names at compile time via Mojo 1.3 `comptime assert`.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        _validate_table_and_cols[Self.Table, Self.Cols]()

    @staticmethod
    def column_count() -> Int:
        comptime entries = TypeList[Trait=AnyType, Self.Cols.__element_types]()
        return len(entries)

    def build(
        self, var values: List[SqlParamValue]
    ) raises SqlError -> OneShotStatement:
        comptime entries = TypeList[Trait=AnyType, Self.Cols.__element_types]()
        comptime n = len(entries)
        if len(values) != n:
            raise SqlError.from_status(SqlError.Binding)
        var sql = String("INSERT INTO ")
        _write_quoted_ident(sql, Self.Table)
        sql += " ("
        comptime for i in range(n):
            comptime if i > 0:
                sql += ", "
            comptime if conforms_to(entries[i], StaticColSpec):
                _write_quoted_ident(sql, entries[i].ColName)
        sql += ") VALUES ("
        comptime for i in range(n):
            comptime if i > 0:
                sql += ", "
            sql += "?"
        sql += ")"
        return OneShotStatement(sql^, values^)


struct StaticUpdate[Table: StaticString, Cols: __TupleLike](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Compile-time validated `UPDATE <table> SET <col> = ?, ... WHERE <predicate>`.

    Rejects invalid identifiers and duplicate SET columns at compile time, and requires
    an explicit `SqlPredicate` `WHERE` clause in `build(...)` by type.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        _validate_table_and_cols[Self.Table, Self.Cols]()

    @staticmethod
    def column_count() -> Int:
        comptime entries = TypeList[Trait=AnyType, Self.Cols.__element_types]()
        return len(entries)

    def build(
        self, var values: List[SqlParamValue], var predicate: SqlPredicate
    ) raises SqlError -> OneShotStatement:
        comptime entries = TypeList[Trait=AnyType, Self.Cols.__element_types]()
        comptime n = len(entries)
        if len(values) != n or len(predicate._sql.as_bytes()) == 0:
            raise SqlError.from_status(SqlError.Binding)
        var sql = String("UPDATE ")
        _write_quoted_ident(sql, Self.Table)
        sql += " SET "
        comptime for i in range(n):
            comptime if i > 0:
                sql += ", "
            comptime if conforms_to(entries[i], StaticColSpec):
                _write_quoted_ident(sql, entries[i].ColName)
                sql += " = ?"
        sql += " WHERE "
        sql += predicate._sql
        for i in range(len(predicate._params)):
            values.append(predicate._params[i].copy())
        return OneShotStatement(sql^, values^)


struct SqlBatch(Movable, UnsafeAuditedCapture):
    """Affine move-only batch of `OneShotStatement`s executed atomically in one transaction.
    """

    var _statements: List[OneShotStatement]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        self._statements = List[OneShotStatement]()

    def push(mut self, var stmt: OneShotStatement):
        self._statements.append(stmt^)

    def len(self) -> Int:
        return len(self._statements)

    def is_empty(self) -> Bool:
        return len(self._statements) == 0
