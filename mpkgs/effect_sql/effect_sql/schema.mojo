"""100% pure-Mojo `comptime` `SqlSchema`, typed query DSL, and ascending `StaticMigrationCatalog`.

ZERO Zig production codegen, ZERO magic caps, ZERO runtime string hacks:
  - `SqlCol[Name, col_type, pk=False, nullable=False, fk_table="", fk_col=""]`
  - `SqlSchema().table[Name, *Cols]()...` validates every table name, column name,
    uniqueness constraint, and foreign-key target `(fk_table, fk_col)` + column type
    at `mojo build` compile time (Negative Proofs #63–#67).
  - `.select`, `.insert`, `.update`, `.delete`, `.join`, `.where_*`, `.order_by`, `.limit`
    enforce valid tables, valid columns, mandatory `.where_*()` on `UPDATE`/`DELETE`,
    and exact bind parameter count + type matching at compile time.
  - `StaticMigrationCatalog` enforces strictly ascending unique positive migration versions
    at compile time (Negative Proof #68) and serves as the single source of truth for BOTH
    `comptime` Turso verification (`comptime_verify.mojo`) and runtime `SqlMigrator`.
"""

from effect.core.capture import UnsafeAuditedCapture
from .config import SqlColType
from .statement import (
    MigrationStep,
    OneShotStatement,
    SqlParam,
    _is_valid_sql_ident,
    _static_str_eq,
    _write_quoted_ident,
)

# Concise column type constants matching Addendum 5 sketches
comptime SQL_NULL = SqlColType.null
comptime SQL_INT64 = SqlColType.integer
comptime SQL_REAL = SqlColType.real
comptime SQL_TEXT = SqlColType.text
comptime SQL_BLOB = SqlColType.blob
comptime SQL_BOOL = SqlColType.boolean


struct SqlNull(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Explicit typed SQL `NULL` value accepted by `.bind(...)` for nullable columns."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass


# ---------------------------------------------------------------------------
# Compile-time Column, Table & Schema Traits / Builders
# ---------------------------------------------------------------------------


trait SqlColSpec:
    """Compile-time column metadata contract."""

    comptime ColName: StaticString
    comptime ColType: SqlColType
    comptime IsPk: Bool
    comptime IsNullable: Bool
    comptime FkTable: StaticString
    comptime FkCol: StaticString


struct SqlCol[
    Name: StaticString,
    col_type: SqlColType,
    pk: Bool = False,
    nullable: Bool = False,
    fk_table: StaticString = "",
    fk_col: StaticString = "",
](Copyable, ImplicitlyCopyable, Movable, SqlColSpec, UnsafeAuditedCapture):
    """Compile-time validated SQL column declaration."""

    comptime ColName = Self.Name
    comptime ColType = Self.col_type
    comptime IsPk = Self.pk
    comptime IsNullable = Self.nullable
    comptime FkTable = Self.fk_table
    comptime FkCol = Self.fk_col

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert _is_valid_sql_ident(
            Self.Name
        ), "SqlCol requires a valid non-empty SQL column identifier"
        comptime has_fk_t = len(Self.fk_table.as_bytes()) > 0
        comptime has_fk_c = len(Self.fk_col.as_bytes()) > 0
        comptime assert (
            has_fk_t == has_fk_c
        ), "SqlCol foreign key must specify both fk_table and fk_col"
        comptime if has_fk_t:
            comptime assert _is_valid_sql_ident(
                Self.fk_table
            ), "SqlCol fk_table must be a valid SQL identifier"
            comptime assert _is_valid_sql_ident(
                Self.fk_col
            ), "SqlCol fk_col must be a valid SQL identifier"


trait SqlColNameList:
    """Compile-time ordered list of column names."""

    comptime Count: Int

    @staticmethod
    def name_at(idx: Int) -> StaticString: ...


struct Cols[*names: StaticString](
    Copyable, ImplicitlyCopyable, Movable, SqlColNameList
):
    """Compile-time variadic column name list (`Cols["id", "username", "status"]`)."""

    comptime Count: Int = len(Self.names)

    @staticmethod
    def name_at(idx: Int) -> StaticString:
        comptime for i in range(Self.Count):
            if i == idx:
                return Self.names[i]
        return StaticString("")


trait SqlTableSpec:
    """Compile-time table metadata contract."""

    comptime TableName: StaticString
    comptime ColCount: Int

    @staticmethod
    def col_name(idx: Int) -> StaticString: ...

    @staticmethod
    def col_type(idx: Int) -> SqlColType: ...

    @staticmethod
    def col_nullable(idx: Int) -> Bool: ...

    @staticmethod
    def col_pk(idx: Int) -> Bool: ...

    @staticmethod
    def col_fk_table(idx: Int) -> StaticString: ...

    @staticmethod
    def col_fk_col(idx: Int) -> StaticString: ...

    @staticmethod
    def col_index(name: StaticString) -> Int: ...


struct SqlTable[Name: StaticString, *ColTypes: SqlColSpec](
    Copyable, ImplicitlyCopyable, Movable, SqlTableSpec, UnsafeAuditedCapture
):
    """Compile-time validated SQL table definition."""

    comptime TableName = Self.Name
    comptime _Cols = TypeList.Of[Trait=SqlColSpec, *Self.ColTypes]()
    comptime ColCount: Int = Self._Cols.length

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        Self.assert_valid()

    @staticmethod
    def assert_valid():
        comptime assert _is_valid_sql_ident(
            Self.Name
        ), "SqlTable requires a valid non-empty SQL table identifier"
        comptime assert (
            Self.ColCount > 0
        ), "SqlTable must declare at least one SqlCol"
        comptime for i in range(Self.ColCount):
            comptime col_i = Self._Cols[i]
            comptime assert _is_valid_sql_ident(
                col_i.ColName
            ), "SqlTable contains an invalid SqlCol identifier"
            comptime has_fk_t = len(col_i.FkTable.as_bytes()) > 0
            comptime has_fk_c = len(col_i.FkCol.as_bytes()) > 0
            comptime assert (
                has_fk_t == has_fk_c
            ), "SqlCol foreign key must set both fk_table and fk_col"
            comptime for j in range(i + 1, Self.ColCount):
                comptime assert not _static_str_eq(
                    col_i.ColName, Self._Cols[j].ColName
                ), "SqlTable contains duplicate column names"

    @staticmethod
    def col_name(idx: Int) -> StaticString:
        comptime for i in range(Self.ColCount):
            if i == idx:
                return Self._Cols[i].ColName
        return StaticString("")

    @staticmethod
    def col_type(idx: Int) -> SqlColType:
        comptime for i in range(Self.ColCount):
            if i == idx:
                return Self._Cols[i].ColType
        return SQL_NULL

    @staticmethod
    def col_nullable(idx: Int) -> Bool:
        comptime for i in range(Self.ColCount):
            if i == idx:
                return Self._Cols[i].IsNullable
        return False

    @staticmethod
    def col_pk(idx: Int) -> Bool:
        comptime for i in range(Self.ColCount):
            if i == idx:
                return Self._Cols[i].IsPk
        return False

    @staticmethod
    def col_fk_table(idx: Int) -> StaticString:
        comptime for i in range(Self.ColCount):
            if i == idx:
                return Self._Cols[i].FkTable
        return StaticString("")

    @staticmethod
    def col_fk_col(idx: Int) -> StaticString:
        comptime for i in range(Self.ColCount):
            if i == idx:
                return Self._Cols[i].FkCol
        return StaticString("")

    @staticmethod
    def col_index(name: StaticString) -> Int:
        comptime for i in range(Self.ColCount):
            if _static_str_eq(Self._Cols[i].ColName, name):
                return i
        return -1


trait SqlTableList:
    """Compile-time linked list of `SqlTableSpec` entries (zero magic table cap)."""

    comptime TableCount: Int

    @staticmethod
    def has_table(name: StaticString) -> Bool: ...

    @staticmethod
    def has_col(table: StaticString, col: StaticString) -> Bool: ...

    @staticmethod
    def get_col_type(table: StaticString, col: StaticString) -> SqlColType: ...

    @staticmethod
    def get_col_nullable(table: StaticString, col: StaticString) -> Bool: ...


struct TableNil(Copyable, ImplicitlyCopyable, Movable, SqlTableList):
    comptime TableCount: Int = 0

    @staticmethod
    def has_table(name: StaticString) -> Bool:
        return False

    @staticmethod
    def has_col(table: StaticString, col: StaticString) -> Bool:
        return False

    @staticmethod
    def get_col_type(table: StaticString, col: StaticString) -> SqlColType:
        return SQL_NULL

    @staticmethod
    def get_col_nullable(table: StaticString, col: StaticString) -> Bool:
        return False


struct TableAppend[Prev: SqlTableList, Tbl: SqlTableSpec](
    Copyable, ImplicitlyCopyable, Movable, SqlTableList
):
    comptime TableCount: Int = Self.Prev.TableCount + 1

    @staticmethod
    def has_table(name: StaticString) -> Bool:
        if _static_str_eq(Self.Tbl.TableName, name):
            return True
        return Self.Prev.has_table(name)

    @staticmethod
    def has_col(table: StaticString, col: StaticString) -> Bool:
        if _static_str_eq(Self.Tbl.TableName, table):
            return Self.Tbl.col_index(col) >= 0
        return Self.Prev.has_col(table, col)

    @staticmethod
    def get_col_type(table: StaticString, col: StaticString) -> SqlColType:
        if _static_str_eq(Self.Tbl.TableName, table):
            var idx = Self.Tbl.col_index(col)
            if idx >= 0:
                return Self.Tbl.col_type(idx)
            return SQL_NULL
        return Self.Prev.get_col_type(table, col)

    @staticmethod
    def get_col_nullable(table: StaticString, col: StaticString) -> Bool:
        if _static_str_eq(Self.Tbl.TableName, table):
            var idx = Self.Tbl.col_index(col)
            if idx >= 0:
                return Self.Tbl.col_nullable(idx)
            return False
        return Self.Prev.get_col_nullable(table, col)


def _validate_col_list_in_table[
    Tables: SqlTableList,
    TableName: StaticString,
    ColNames: SqlColNameList,
    forbid_duplicates: Bool,
]():
    comptime assert Tables.has_table(TableName), String(
        "SqlSchema error: table does not exist in schema: ", TableName
    )
    comptime assert (
        ColNames.Count > 0
    ), "SqlSchema error: column list must contain at least one column"
    comptime for i in range(ColNames.Count):
        comptime col_i = ColNames.name_at(i)
        comptime assert Tables.has_col(TableName, col_i), String(
            "SqlSchema error: column '",
            col_i,
            "' does not exist in table '",
            TableName,
            "'",
        )
        comptime if forbid_duplicates:
            comptime for j in range(i + 1, ColNames.Count):
                comptime assert not _static_str_eq(
                    col_i, ColNames.name_at(j)
                ), String("SqlSchema error: duplicate column in query: ", col_i)


def _validate_table_fks[AllTables: SqlTableList, Tbl: SqlTableSpec]():
    """Verify every foreign key in `Tbl` targets a valid table, column, and matching type."""
    comptime for i in range(Tbl.ColCount):
        comptime fk_t = Tbl.col_fk_table(i)
        comptime fk_c = Tbl.col_fk_col(i)
        comptime if len(fk_t.as_bytes()) > 0:
            comptime assert AllTables.has_table(fk_t), String(
                "SqlSchema FK error: target table '",
                fk_t,
                "' does not exist (referenced by ",
                Tbl.TableName,
                ".",
                Tbl.col_name(i),
                ")",
            )
            comptime assert AllTables.has_col(fk_t, fk_c), String(
                "SqlSchema FK error: target column '",
                fk_t,
                ".",
                fk_c,
                "' does not exist (referenced by ",
                Tbl.TableName,
                ".",
                Tbl.col_name(i),
                ")",
            )
            comptime src_ty = Tbl.col_type(i)
            comptime dst_ty = AllTables.get_col_type(fk_t, fk_c)
            comptime assert src_ty == dst_ty, String(
                "SqlSchema FK error: column type mismatch between ",
                Tbl.TableName,
                ".",
                Tbl.col_name(i),
                " (",
                src_ty,
                ") and ",
                fk_t,
                ".",
                fk_c,
                " (",
                dst_ty,
                ")",
            )


# ---------------------------------------------------------------------------
# Compile-time Parameter Type List, WHERE / JOIN / ORDER Clauses & Typed Bind
# ---------------------------------------------------------------------------


trait SqlParamSpecList:
    """Compile-time ordered parameter `(SqlColType, Nullable)` list for typed `.bind(...)`."""

    comptime Count: Int

    @staticmethod
    def type_at(idx: Int) -> SqlColType: ...

    @staticmethod
    def nullable_at(idx: Int) -> Bool: ...


struct ParamSpecNil(Copyable, ImplicitlyCopyable, Movable, SqlParamSpecList):
    comptime Count: Int = 0

    @staticmethod
    def type_at(idx: Int) -> SqlColType:
        return SQL_NULL

    @staticmethod
    def nullable_at(idx: Int) -> Bool:
        return False


struct ParamSpecAppend[
    Prev: SqlParamSpecList, col_type: SqlColType, nullable: Bool
](Copyable, ImplicitlyCopyable, Movable, SqlParamSpecList):
    comptime Count: Int = Self.Prev.Count + 1

    @staticmethod
    def type_at(idx: Int) -> SqlColType:
        if idx == Self.Prev.Count:
            return Self.col_type
        return Self.Prev.type_at(idx)

    @staticmethod
    def nullable_at(idx: Int) -> Bool:
        if idx == Self.Prev.Count:
            return Self.nullable
        return Self.Prev.nullable_at(idx)


struct ParamSpecFromCols[
    Tables: SqlTableList, TableName: StaticString, ColNames: SqlColNameList
](Copyable, ImplicitlyCopyable, Movable, SqlParamSpecList):
    comptime Count: Int = Self.ColNames.Count

    @staticmethod
    def type_at(idx: Int) -> SqlColType:
        if idx < 0 or idx >= Self.ColNames.Count:
            return SQL_NULL
        return Self.Tables.get_col_type(
            Self.TableName, Self.ColNames.name_at(idx)
        )

    @staticmethod
    def nullable_at(idx: Int) -> Bool:
        if idx < 0 or idx >= Self.ColNames.Count:
            return False
        return Self.Tables.get_col_nullable(
            Self.TableName, Self.ColNames.name_at(idx)
        )


def _is_valid_bind_arg[
    ArgT: AnyType, expected: SqlColType, nullable: Bool
]() -> Bool:
    comptime if nullable and ArgT == SqlNull:
        return True
    comptime if expected == SQL_INT64:
        comptime if ArgT == Int64 or ArgT == Int:
            return True
        comptime if nullable and (
            ArgT == Optional[Int64] or ArgT == Optional[Int]
        ):
            return True
        return False
    comptime if expected == SQL_BOOL:
        comptime if ArgT == Bool:
            return True
        comptime if nullable and ArgT == Optional[Bool]:
            return True
        return False
    comptime if expected == SQL_REAL:
        comptime if ArgT == Float64:
            return True
        comptime if nullable and ArgT == Optional[Float64]:
            return True
        return False
    comptime if expected == SQL_TEXT:
        comptime if ArgT == String or ArgT == StaticString:
            return True
        comptime if nullable and (
            ArgT == Optional[String] or ArgT == Optional[StaticString]
        ):
            return True
        return False
    comptime if expected == SQL_BLOB:
        comptime if ArgT == List[UInt8]:
            return True
        comptime if nullable and ArgT == Optional[List[UInt8]]:
            return True
        return False
    comptime if expected == SQL_NULL:
        return ArgT == SqlNull
    return False


def _convert_bind_arg[
    ArgT: AnyType, expected: SqlColType, nullable: Bool
](arg: ArgT) -> SqlParam:
    comptime assert _is_valid_bind_arg[ArgT, expected, nullable](), String(
        "SqlSchema bind type mismatch: argument does not match expected SQL"
        " column type (",
        expected,
        ", nullable=",
        nullable,
        ")",
    )
    comptime if ArgT == SqlNull:
        return SqlParam.null()
    comptime if ArgT == Int64:
        return SqlParam.int64(Pointer(to=arg).unsafe_bitcast[Int64]()[])
    comptime if ArgT == Int:
        return SqlParam.int64(
            Int64(Pointer(to=arg).unsafe_bitcast[Int]()[])
        )
    comptime if ArgT == Bool:
        var b = Pointer(to=arg).unsafe_bitcast[Bool]()[]
        return SqlParam.int64(Int64(1) if b else Int64(0))
    comptime if ArgT == Float64:
        return SqlParam.float64(Pointer(to=arg).unsafe_bitcast[Float64]()[])
    comptime if ArgT == String:
        return SqlParam.text(Pointer(to=arg).unsafe_bitcast[String]()[].copy())
    comptime if ArgT == StaticString:
        return SqlParam.text_static(
            Pointer(to=arg).unsafe_bitcast[StaticString]()[]
        )
    comptime if ArgT == List[UInt8]:
        return SqlParam.blob(
            Pointer(to=arg).unsafe_bitcast[List[UInt8]]()[].copy()
        )
    comptime if ArgT == Optional[Int64]:
        ref opt = Pointer(to=arg).unsafe_bitcast[Optional[Int64]]()[]
        if case .some(v) = opt:
            return SqlParam.int64(v)
        return SqlParam.null()
    comptime if ArgT == Optional[Int]:
        ref opt = Pointer(to=arg).unsafe_bitcast[Optional[Int]]()[]
        if case .some(v) = opt:
            return SqlParam.int64(Int64(v))
        return SqlParam.null()
    comptime if ArgT == Optional[Bool]:
        ref opt = Pointer(to=arg).unsafe_bitcast[Optional[Bool]]()[]
        if case .some(v) = opt:
            return SqlParam.int64(Int64(1) if v else Int64(0))
        return SqlParam.null()
    comptime if ArgT == Optional[Float64]:
        ref opt = Pointer(to=arg).unsafe_bitcast[Optional[Float64]]()[]
        if case .some(v) = opt:
            return SqlParam.float64(v)
        return SqlParam.null()
    comptime if ArgT == Optional[String]:
        ref opt = Pointer(to=arg).unsafe_bitcast[Optional[String]]()[]
        if case .some(ref v) = opt:
            return SqlParam.text(v.copy())
        return SqlParam.null()
    comptime if ArgT == Optional[StaticString]:
        ref opt = Pointer(to=arg).unsafe_bitcast[Optional[StaticString]]()[]
        if case .some(v) = opt:
            return SqlParam.text_static(v)
        return SqlParam.null()
    comptime if ArgT == Optional[List[UInt8]]:
        ref opt = Pointer(to=arg).unsafe_bitcast[Optional[List[UInt8]]]()[]
        if case .some(ref v) = opt:
            return SqlParam.blob(v.copy())
        return SqlParam.null()
    return SqlParam.null()


trait SqlWhereList:
    comptime Count: Int

    @staticmethod
    def append_sql(mut out: String): ...


struct WhereNil(Copyable, ImplicitlyCopyable, Movable, SqlWhereList):
    comptime Count: Int = 0

    @staticmethod
    def append_sql(mut out: String):
        pass


struct WhereAppend[
    Prev: SqlWhereList,
    TableName: StaticString,
    ColName: StaticString,
    OpSql: StaticString,
](Copyable, ImplicitlyCopyable, Movable, SqlWhereList):
    comptime Count: Int = Self.Prev.Count + 1

    @staticmethod
    def append_sql(mut out: String):
        comptime if Self.Prev.Count > 0:
            Self.Prev.append_sql(out)
            out += " AND "
        _write_quoted_ident(out, Self.TableName)
        out += "."
        _write_quoted_ident(out, Self.ColName)
        out += Self.OpSql


trait SqlJoinList:
    comptime Count: Int

    @staticmethod
    def append_sql(mut out: String): ...


struct JoinNil(Copyable, ImplicitlyCopyable, Movable, SqlJoinList):
    comptime Count: Int = 0

    @staticmethod
    def append_sql(mut out: String):
        pass


struct JoinAppend[
    Prev: SqlJoinList,
    LeftTable: StaticString,
    RightTable: StaticString,
    LeftCol: StaticString,
    RightCol: StaticString,
](Copyable, ImplicitlyCopyable, Movable, SqlJoinList):
    comptime Count: Int = Self.Prev.Count + 1

    @staticmethod
    def append_sql(mut out: String):
        Self.Prev.append_sql(out)
        out += " JOIN "
        _write_quoted_ident(out, Self.RightTable)
        out += " ON "
        _write_quoted_ident(out, Self.LeftTable)
        out += "."
        _write_quoted_ident(out, Self.LeftCol)
        out += " = "
        _write_quoted_ident(out, Self.RightTable)
        out += "."
        _write_quoted_ident(out, Self.RightCol)


trait SqlOrderList:
    comptime Count: Int

    @staticmethod
    def append_sql(mut out: String): ...


struct OrderNil(Copyable, ImplicitlyCopyable, Movable, SqlOrderList):
    comptime Count: Int = 0

    @staticmethod
    def append_sql(mut out: String):
        pass


struct OrderAppend[
    Prev: SqlOrderList,
    TableName: StaticString,
    ColName: StaticString,
    Desc: Bool,
](Copyable, ImplicitlyCopyable, Movable, SqlOrderList):
    comptime Count: Int = Self.Prev.Count + 1

    @staticmethod
    def append_sql(mut out: String):
        comptime if Self.Prev.Count > 0:
            Self.Prev.append_sql(out)
            out += ", "
        _write_quoted_ident(out, Self.TableName)
        out += "."
        _write_quoted_ident(out, Self.ColName)
        comptime if Self.Desc:
            out += " DESC"
        else:
            out += " ASC"


# ---------------------------------------------------------------------------
# Common Query Spec Trait (bridges `SqlSchema` queries -> `verify_schema_query_comptime`)
# ---------------------------------------------------------------------------


trait SchemaQuerySpec:
    """Compile-time SQL query descriptor verifiable directly by Turso `describe()`."""

    comptime PARAM_COUNT: Int

    @staticmethod
    def sql_string() -> String: ...


# ---------------------------------------------------------------------------
# Typed `SELECT`, `INSERT`, `UPDATE`, `DELETE` Builders
# ---------------------------------------------------------------------------


struct SchemaSelectQuery[
    Tables: SqlTableList,
    TableName: StaticString,
    SelCols: SqlColNameList,
    Joins: SqlJoinList = JoinNil,
    Wheres: SqlWhereList = WhereNil,
    Orders: SqlOrderList = OrderNil,
    LimitVal: Int = -1,
    Params: SqlParamSpecList = ParamSpecNil,
](Copyable, ImplicitlyCopyable, Movable, SchemaQuerySpec):
    """Compile-time schema-checked `SELECT` query with typed `.bind(...)`."""

    comptime PARAM_COUNT: Int = Self.Params.Count

    def __init__(out self):
        _validate_col_list_in_table[
            Self.Tables, Self.TableName, Self.SelCols, False
        ]()

    def join[
        JoinTable: StaticString,
        LeftCol: StaticString,
        RightCol: StaticString,
    ](self) -> SchemaSelectQuery[
        Self.Tables,
        Self.TableName,
        Self.SelCols,
        JoinAppend[Self.Joins, Self.TableName, JoinTable, LeftCol, RightCol],
        Self.Wheres,
        Self.Orders,
        Self.LimitVal,
        Self.Params,
    ]:
        comptime assert Self.Tables.has_table(JoinTable), String(
            "SqlSchema JOIN error: unknown join table: ", JoinTable
        )
        comptime assert Self.Tables.has_col(Self.TableName, LeftCol), String(
            "SqlSchema JOIN error: unknown left column: ", LeftCol
        )
        comptime assert Self.Tables.has_col(JoinTable, RightCol), String(
            "SqlSchema JOIN error: unknown right column: ", RightCol
        )
        comptime assert Self.Tables.get_col_type(
            Self.TableName, LeftCol
        ) == Self.Tables.get_col_type(
            JoinTable, RightCol
        ), "SqlSchema JOIN error: joined column types do not match"
        return SchemaSelectQuery[
            Self.Tables,
            Self.TableName,
            Self.SelCols,
            JoinAppend[
                Self.Joins, Self.TableName, JoinTable, LeftCol, RightCol
            ],
            Self.Wheres,
            Self.Orders,
            Self.LimitVal,
            Self.Params,
        ]()

    def where_eq[
        Col: StaticString
    ](self) -> SchemaSelectQuery[
        Self.Tables,
        Self.TableName,
        Self.SelCols,
        Self.Joins,
        WhereAppend[Self.Wheres, Self.TableName, Col, " = ?"],
        Self.Orders,
        Self.LimitVal,
        ParamSpecAppend[
            Self.Params,
            Self.Tables.get_col_type(Self.TableName, Col),
            Self.Tables.get_col_nullable(Self.TableName, Col),
        ],
    ]:
        comptime assert Self.Tables.has_col(Self.TableName, Col), String(
            "SqlSchema WHERE error: unknown column: ", Col
        )
        return SchemaSelectQuery[
            Self.Tables,
            Self.TableName,
            Self.SelCols,
            Self.Joins,
            WhereAppend[Self.Wheres, Self.TableName, Col, " = ?"],
            Self.Orders,
            Self.LimitVal,
            ParamSpecAppend[
                Self.Params,
                Self.Tables.get_col_type(Self.TableName, Col),
                Self.Tables.get_col_nullable(Self.TableName, Col),
            ],
        ]()

    def where_ne[
        Col: StaticString
    ](self) -> SchemaSelectQuery[
        Self.Tables,
        Self.TableName,
        Self.SelCols,
        Self.Joins,
        WhereAppend[Self.Wheres, Self.TableName, Col, " != ?"],
        Self.Orders,
        Self.LimitVal,
        ParamSpecAppend[
            Self.Params,
            Self.Tables.get_col_type(Self.TableName, Col),
            Self.Tables.get_col_nullable(Self.TableName, Col),
        ],
    ]:
        comptime assert Self.Tables.has_col(Self.TableName, Col), String(
            "SqlSchema WHERE error: unknown column: ", Col
        )
        return SchemaSelectQuery[
            Self.Tables,
            Self.TableName,
            Self.SelCols,
            Self.Joins,
            WhereAppend[Self.Wheres, Self.TableName, Col, " != ?"],
            Self.Orders,
            Self.LimitVal,
            ParamSpecAppend[
                Self.Params,
                Self.Tables.get_col_type(Self.TableName, Col),
                Self.Tables.get_col_nullable(Self.TableName, Col),
            ],
        ]()

    def where_gt[
        Col: StaticString
    ](self) -> SchemaSelectQuery[
        Self.Tables,
        Self.TableName,
        Self.SelCols,
        Self.Joins,
        WhereAppend[Self.Wheres, Self.TableName, Col, " > ?"],
        Self.Orders,
        Self.LimitVal,
        ParamSpecAppend[
            Self.Params,
            Self.Tables.get_col_type(Self.TableName, Col),
            False,
        ],
    ]:
        comptime assert Self.Tables.has_col(Self.TableName, Col), String(
            "SqlSchema WHERE error: unknown column: ", Col
        )
        return SchemaSelectQuery[
            Self.Tables,
            Self.TableName,
            Self.SelCols,
            Self.Joins,
            WhereAppend[Self.Wheres, Self.TableName, Col, " > ?"],
            Self.Orders,
            Self.LimitVal,
            ParamSpecAppend[
                Self.Params,
                Self.Tables.get_col_type(Self.TableName, Col),
                False,
            ],
        ]()

    def where_lt[
        Col: StaticString
    ](self) -> SchemaSelectQuery[
        Self.Tables,
        Self.TableName,
        Self.SelCols,
        Self.Joins,
        WhereAppend[Self.Wheres, Self.TableName, Col, " < ?"],
        Self.Orders,
        Self.LimitVal,
        ParamSpecAppend[
            Self.Params,
            Self.Tables.get_col_type(Self.TableName, Col),
            False,
        ],
    ]:
        comptime assert Self.Tables.has_col(Self.TableName, Col), String(
            "SqlSchema WHERE error: unknown column: ", Col
        )
        return SchemaSelectQuery[
            Self.Tables,
            Self.TableName,
            Self.SelCols,
            Self.Joins,
            WhereAppend[Self.Wheres, Self.TableName, Col, " < ?"],
            Self.Orders,
            Self.LimitVal,
            ParamSpecAppend[
                Self.Params,
                Self.Tables.get_col_type(Self.TableName, Col),
                False,
            ],
        ]()

    def where_like[
        Col: StaticString
    ](self) -> SchemaSelectQuery[
        Self.Tables,
        Self.TableName,
        Self.SelCols,
        Self.Joins,
        WhereAppend[Self.Wheres, Self.TableName, Col, " LIKE ?"],
        Self.Orders,
        Self.LimitVal,
        ParamSpecAppend[Self.Params, SQL_TEXT, False],
    ]:
        comptime assert Self.Tables.has_col(Self.TableName, Col), String(
            "SqlSchema WHERE error: unknown column: ", Col
        )
        comptime assert (
            Self.Tables.get_col_type(Self.TableName, Col) == SQL_TEXT
        ), "SqlSchema where_like requires a TEXT column"
        return SchemaSelectQuery[
            Self.Tables,
            Self.TableName,
            Self.SelCols,
            Self.Joins,
            WhereAppend[Self.Wheres, Self.TableName, Col, " LIKE ?"],
            Self.Orders,
            Self.LimitVal,
            ParamSpecAppend[Self.Params, SQL_TEXT, False],
        ]()

    def where_is_null[
        Col: StaticString
    ](self) -> SchemaSelectQuery[
        Self.Tables,
        Self.TableName,
        Self.SelCols,
        Self.Joins,
        WhereAppend[Self.Wheres, Self.TableName, Col, " IS NULL"],
        Self.Orders,
        Self.LimitVal,
        Self.Params,
    ]:
        comptime assert Self.Tables.has_col(Self.TableName, Col), String(
            "SqlSchema WHERE error: unknown column: ", Col
        )
        return SchemaSelectQuery[
            Self.Tables,
            Self.TableName,
            Self.SelCols,
            Self.Joins,
            WhereAppend[Self.Wheres, Self.TableName, Col, " IS NULL"],
            Self.Orders,
            Self.LimitVal,
            Self.Params,
        ]()

    def where_is_not_null[
        Col: StaticString
    ](self) -> SchemaSelectQuery[
        Self.Tables,
        Self.TableName,
        Self.SelCols,
        Self.Joins,
        WhereAppend[Self.Wheres, Self.TableName, Col, " IS NOT NULL"],
        Self.Orders,
        Self.LimitVal,
        Self.Params,
    ]:
        comptime assert Self.Tables.has_col(Self.TableName, Col), String(
            "SqlSchema WHERE error: unknown column: ", Col
        )
        return SchemaSelectQuery[
            Self.Tables,
            Self.TableName,
            Self.SelCols,
            Self.Joins,
            WhereAppend[Self.Wheres, Self.TableName, Col, " IS NOT NULL"],
            Self.Orders,
            Self.LimitVal,
            Self.Params,
        ]()

    def order_by[
        Col: StaticString, desc: Bool = False
    ](self) -> SchemaSelectQuery[
        Self.Tables,
        Self.TableName,
        Self.SelCols,
        Self.Joins,
        Self.Wheres,
        OrderAppend[Self.Orders, Self.TableName, Col, desc],
        Self.LimitVal,
        Self.Params,
    ]:
        comptime assert Self.Tables.has_col(Self.TableName, Col), String(
            "SqlSchema ORDER BY error: unknown column: ", Col
        )
        return SchemaSelectQuery[
            Self.Tables,
            Self.TableName,
            Self.SelCols,
            Self.Joins,
            Self.Wheres,
            OrderAppend[Self.Orders, Self.TableName, Col, desc],
            Self.LimitVal,
            Self.Params,
        ]()

    def limit[
        N: Int
    ](self) -> SchemaSelectQuery[
        Self.Tables,
        Self.TableName,
        Self.SelCols,
        Self.Joins,
        Self.Wheres,
        Self.Orders,
        N,
        Self.Params,
    ]:
        comptime assert N >= 0, "SqlSchema LIMIT must be non-negative"
        return SchemaSelectQuery[
            Self.Tables,
            Self.TableName,
            Self.SelCols,
            Self.Joins,
            Self.Wheres,
            Self.Orders,
            N,
            Self.Params,
        ]()

    @staticmethod
    def sql_string() -> String:
        var sql = String("SELECT ")
        comptime for i in range(Self.SelCols.Count):
            comptime if i > 0:
                sql += ", "
            _write_quoted_ident(sql, Self.TableName)
            sql += "."
            _write_quoted_ident(sql, Self.SelCols.name_at(i))
        sql += " FROM "
        _write_quoted_ident(sql, Self.TableName)
        Self.Joins.append_sql(sql)
        comptime if Self.Wheres.Count > 0:
            sql += " WHERE "
            Self.Wheres.append_sql(sql)
        comptime if Self.Orders.Count > 0:
            sql += " ORDER BY "
            Self.Orders.append_sql(sql)
        comptime if Self.LimitVal >= 0:
            sql += " LIMIT "
            sql += String(Self.LimitVal)
        return sql^

    def bind[*Args: AnyType](self, *args: *Args) -> OneShotStatement:
        comptime assert len(Args) == Self.Params.Count, String(
            "SqlSchema SELECT bind arity mismatch: expected ",
            Self.Params.Count,
            " parameters, got ",
            len(Args),
        )
        var params = List[SqlParam](capacity=Self.Params.Count)
        comptime for i in range(len(Args)):
            params.append(
                _convert_bind_arg[
                    Args[i],
                    Self.Params.type_at(i),
                    Self.Params.nullable_at(i),
                ](args[i])
            )
        return OneShotStatement(Self.sql_string(), params^)


struct SchemaInsertQuery[
    Tables: SqlTableList,
    TableName: StaticString,
    InsCols: SqlColNameList,
](Copyable, ImplicitlyCopyable, Movable, SchemaQuerySpec):
    """Compile-time schema-checked `INSERT INTO` query with typed `.bind(...)`."""

    comptime _Params = ParamSpecFromCols[
        Self.Tables, Self.TableName, Self.InsCols
    ]
    comptime PARAM_COUNT: Int = Self._Params.Count

    def __init__(out self):
        _validate_col_list_in_table[
            Self.Tables, Self.TableName, Self.InsCols, True
        ]()

    @staticmethod
    def sql_string() -> String:
        var sql = String("INSERT INTO ")
        _write_quoted_ident(sql, Self.TableName)
        sql += " ("
        comptime for i in range(Self.InsCols.Count):
            comptime if i > 0:
                sql += ", "
            _write_quoted_ident(sql, Self.InsCols.name_at(i))
        sql += ") VALUES ("
        comptime for i in range(Self.InsCols.Count):
            comptime if i > 0:
                sql += ", "
            sql += "?"
        sql += ")"
        return sql^

    def bind[*Args: AnyType](self, *args: *Args) -> OneShotStatement:
        comptime assert len(Args) == Self._Params.Count, String(
            "SqlSchema INSERT bind arity mismatch: expected ",
            Self._Params.Count,
            " parameters, got ",
            len(Args),
        )
        var params = List[SqlParam](capacity=Self._Params.Count)
        comptime for i in range(len(Args)):
            params.append(
                _convert_bind_arg[
                    Args[i],
                    Self._Params.type_at(i),
                    Self._Params.nullable_at(i),
                ](args[i])
            )
        return OneShotStatement(Self.sql_string(), params^)


struct SchemaUpdateQuery[
    Tables: SqlTableList,
    TableName: StaticString,
    UpdCols: SqlColNameList,
    Wheres: SqlWhereList = WhereNil,
    Params: SqlParamSpecList = ParamSpecFromCols[Tables, TableName, UpdCols],
](Copyable, ImplicitlyCopyable, Movable, SchemaQuerySpec):
    """Compile-time schema-checked `UPDATE` query requiring explicit `.where_*()` (Proof #66)."""

    comptime PARAM_COUNT: Int = Self.Params.Count

    def __init__(out self):
        _validate_col_list_in_table[
            Self.Tables, Self.TableName, Self.UpdCols, True
        ]()

    def where_eq[
        Col: StaticString
    ](self) -> SchemaUpdateQuery[
        Self.Tables,
        Self.TableName,
        Self.UpdCols,
        WhereAppend[Self.Wheres, Self.TableName, Col, " = ?"],
        ParamSpecAppend[
            Self.Params,
            Self.Tables.get_col_type(Self.TableName, Col),
            Self.Tables.get_col_nullable(Self.TableName, Col),
        ],
    ]:
        comptime assert Self.Tables.has_col(Self.TableName, Col), String(
            "SqlSchema UPDATE WHERE error: unknown column: ", Col
        )
        return SchemaUpdateQuery[
            Self.Tables,
            Self.TableName,
            Self.UpdCols,
            WhereAppend[Self.Wheres, Self.TableName, Col, " = ?"],
            ParamSpecAppend[
                Self.Params,
                Self.Tables.get_col_type(Self.TableName, Col),
                Self.Tables.get_col_nullable(Self.TableName, Col),
            ],
        ]()

    def where_ne[
        Col: StaticString
    ](self) -> SchemaUpdateQuery[
        Self.Tables,
        Self.TableName,
        Self.UpdCols,
        WhereAppend[Self.Wheres, Self.TableName, Col, " != ?"],
        ParamSpecAppend[
            Self.Params,
            Self.Tables.get_col_type(Self.TableName, Col),
            Self.Tables.get_col_nullable(Self.TableName, Col),
        ],
    ]:
        comptime assert Self.Tables.has_col(Self.TableName, Col), String(
            "SqlSchema UPDATE WHERE error: unknown column: ", Col
        )
        return SchemaUpdateQuery[
            Self.Tables,
            Self.TableName,
            Self.UpdCols,
            WhereAppend[Self.Wheres, Self.TableName, Col, " != ?"],
            ParamSpecAppend[
                Self.Params,
                Self.Tables.get_col_type(Self.TableName, Col),
                Self.Tables.get_col_nullable(Self.TableName, Col),
            ],
        ]()

    def where_is_null[
        Col: StaticString
    ](self) -> SchemaUpdateQuery[
        Self.Tables,
        Self.TableName,
        Self.UpdCols,
        WhereAppend[Self.Wheres, Self.TableName, Col, " IS NULL"],
        Self.Params,
    ]:
        comptime assert Self.Tables.has_col(Self.TableName, Col), String(
            "SqlSchema UPDATE WHERE error: unknown column: ", Col
        )
        return SchemaUpdateQuery[
            Self.Tables,
            Self.TableName,
            Self.UpdCols,
            WhereAppend[Self.Wheres, Self.TableName, Col, " IS NULL"],
            Self.Params,
        ]()

    @staticmethod
    def sql_string() -> String:
        comptime assert Self.Wheres.Count > 0, (
            "SqlSchema safety error: UPDATE requires at least one explicit"
            " .where_*() predicate"
        )
        var sql = String("UPDATE ")
        _write_quoted_ident(sql, Self.TableName)
        sql += " SET "
        comptime for i in range(Self.UpdCols.Count):
            comptime if i > 0:
                sql += ", "
            _write_quoted_ident(sql, Self.UpdCols.name_at(i))
            sql += " = ?"
        sql += " WHERE "
        Self.Wheres.append_sql(sql)
        return sql^

    def bind[*Args: AnyType](self, *args: *Args) -> OneShotStatement:
        comptime assert Self.Wheres.Count > 0, (
            "SqlSchema safety error: UPDATE requires at least one explicit"
            " .where_*() predicate"
        )
        comptime assert len(Args) == Self.Params.Count, String(
            "SqlSchema UPDATE bind arity mismatch: expected ",
            Self.Params.Count,
            " parameters, got ",
            len(Args),
        )
        var params = List[SqlParam](capacity=Self.Params.Count)
        comptime for i in range(len(Args)):
            params.append(
                _convert_bind_arg[
                    Args[i],
                    Self.Params.type_at(i),
                    Self.Params.nullable_at(i),
                ](args[i])
            )
        return OneShotStatement(Self.sql_string(), params^)


struct SchemaDeleteQuery[
    Tables: SqlTableList,
    TableName: StaticString,
    Wheres: SqlWhereList = WhereNil,
    Params: SqlParamSpecList = ParamSpecNil,
](Copyable, ImplicitlyCopyable, Movable, SchemaQuerySpec):
    """Compile-time schema-checked `DELETE FROM` query requiring explicit `.where_*()`."""

    comptime PARAM_COUNT: Int = Self.Params.Count

    def __init__(out self):
        comptime assert Self.Tables.has_table(Self.TableName), String(
            "SqlSchema DELETE error: unknown table: ", Self.TableName
        )

    def where_eq[
        Col: StaticString
    ](self) -> SchemaDeleteQuery[
        Self.Tables,
        Self.TableName,
        WhereAppend[Self.Wheres, Self.TableName, Col, " = ?"],
        ParamSpecAppend[
            Self.Params,
            Self.Tables.get_col_type(Self.TableName, Col),
            Self.Tables.get_col_nullable(Self.TableName, Col),
        ],
    ]:
        comptime assert Self.Tables.has_col(Self.TableName, Col), String(
            "SqlSchema DELETE WHERE error: unknown column: ", Col
        )
        return SchemaDeleteQuery[
            Self.Tables,
            Self.TableName,
            WhereAppend[Self.Wheres, Self.TableName, Col, " = ?"],
            ParamSpecAppend[
                Self.Params,
                Self.Tables.get_col_type(Self.TableName, Col),
                Self.Tables.get_col_nullable(Self.TableName, Col),
            ],
        ]()

    def where_is_null[
        Col: StaticString
    ](self) -> SchemaDeleteQuery[
        Self.Tables,
        Self.TableName,
        WhereAppend[Self.Wheres, Self.TableName, Col, " IS NULL"],
        Self.Params,
    ]:
        comptime assert Self.Tables.has_col(Self.TableName, Col), String(
            "SqlSchema DELETE WHERE error: unknown column: ", Col
        )
        return SchemaDeleteQuery[
            Self.Tables,
            Self.TableName,
            WhereAppend[Self.Wheres, Self.TableName, Col, " IS NULL"],
            Self.Params,
        ]()

    @staticmethod
    def sql_string() -> String:
        comptime assert Self.Wheres.Count > 0, (
            "SqlSchema safety error: DELETE requires at least one explicit"
            " .where_*() predicate"
        )
        var sql = String("DELETE FROM ")
        _write_quoted_ident(sql, Self.TableName)
        sql += " WHERE "
        Self.Wheres.append_sql(sql)
        return sql^

    def bind[*Args: AnyType](self, *args: *Args) -> OneShotStatement:
        comptime assert Self.Wheres.Count > 0, (
            "SqlSchema safety error: DELETE requires at least one explicit"
            " .where_*() predicate"
        )
        comptime assert len(Args) == Self.Params.Count, String(
            "SqlSchema DELETE bind arity mismatch: expected ",
            Self.Params.Count,
            " parameters, got ",
            len(Args),
        )
        var params = List[SqlParam](capacity=Self.Params.Count)
        comptime for i in range(len(Args)):
            params.append(
                _convert_bind_arg[
                    Args[i],
                    Self.Params.type_at(i),
                    Self.Params.nullable_at(i),
                ](args[i])
            )
        return OneShotStatement(Self.sql_string(), params^)


# ---------------------------------------------------------------------------
# Root `SqlSchema` Builder
# ---------------------------------------------------------------------------


struct SqlSchema[Tables: SqlTableList = TableNil](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Pure-Mojo compile-time relational schema anchor for typed SQL queries."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def table[
        TableName: StaticString, *ColTypes: SqlColSpec
    ](self) -> SqlSchema[
        TableAppend[Self.Tables, SqlTable[TableName, *ColTypes]]
    ]:
        comptime Tbl = SqlTable[TableName, *ColTypes]
        Tbl.assert_valid()
        comptime assert not Self.Tables.has_table(TableName), String(
            "SqlSchema error: duplicate table name: ", TableName
        )
        comptime NextTables = TableAppend[Self.Tables, Tbl]
        _validate_table_fks[NextTables, Tbl]()
        return SqlSchema[NextTables]()

    def select[
        TableName: StaticString, SelCols: SqlColNameList
    ](self) -> SchemaSelectQuery[Self.Tables, TableName, SelCols]:
        return SchemaSelectQuery[Self.Tables, TableName, SelCols]()

    def insert[
        TableName: StaticString, InsCols: SqlColNameList
    ](self) -> SchemaInsertQuery[Self.Tables, TableName, InsCols]:
        return SchemaInsertQuery[Self.Tables, TableName, InsCols]()

    def update[
        TableName: StaticString, UpdCols: SqlColNameList
    ](self) -> SchemaUpdateQuery[Self.Tables, TableName, UpdCols]:
        return SchemaUpdateQuery[Self.Tables, TableName, UpdCols]()

    def delete[
        TableName: StaticString
    ](self) -> SchemaDeleteQuery[Self.Tables, TableName]:
        return SchemaDeleteQuery[Self.Tables, TableName]()


# ---------------------------------------------------------------------------
# Compile-Time Strictly Ascending `StaticMigrationCatalog` (Negative Proof #68)
# ---------------------------------------------------------------------------


trait StaticMigrationStepSpec:
    """Compile-time migration step contract shared between comptime verification and runtime migrator."""

    comptime Version: Int64
    comptime Name: StaticString
    comptime UpSql: StaticString
    comptime DownSql: StaticString
    comptime NoTx: Bool


struct StaticMigrationStep[
    version: Int64,
    name: StaticString,
    up_sql: StaticString,
    down_sql: StaticString = "",
    no_tx: Bool = False,
](
    Copyable,
    ImplicitlyCopyable,
    Movable,
    StaticMigrationStepSpec,
    UnsafeAuditedCapture,
):
    """One compile-time checked versioned migration step (single source of truth)."""

    comptime Version = Self.version
    comptime Name = Self.name
    comptime UpSql = Self.up_sql
    comptime DownSql = Self.down_sql
    comptime NoTx = Self.no_tx

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert (
            Self.version > Int64(0)
        ), "Migration version must be strictly positive"
        comptime assert (
            len(Self.name.as_bytes()) > 0
        ), "Migration name must be non-empty"
        comptime assert (
            len(Self.up_sql.as_bytes()) > 0
        ), "Migration up_sql must be non-empty"


trait MigrationCatalogSpec:
    """Compile-time ordered migration catalog consumed by `verify_migrations_comptime` & `checked_raw_sql`."""

    comptime StepCount: Int

    @staticmethod
    def assert_valid(): ...

    @staticmethod
    def step_version(idx: Int) -> Int64: ...

    @staticmethod
    def step_name(idx: Int) -> StaticString: ...

    @staticmethod
    def step_up_sql(idx: Int) -> StaticString: ...

    @staticmethod
    def step_down_sql(idx: Int) -> StaticString: ...

    @staticmethod
    def step_no_tx(idx: Int) -> Bool: ...

    @staticmethod
    def to_migration_steps() -> List[MigrationStep]: ...


struct StaticMigrationCatalog[*Steps: StaticMigrationStepSpec](
    Copyable,
    ImplicitlyCopyable,
    Movable,
    MigrationCatalogSpec,
    UnsafeAuditedCapture,
):
    """Compile-time validated migration catalog enforcing strictly ascending unique positive versions."""

    comptime _Steps = TypeList.Of[Trait=StaticMigrationStepSpec, *Self.Steps]()
    comptime StepCount: Int = Self._Steps.length

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        Self.assert_valid()

    @staticmethod
    def assert_valid():
        comptime for i in range(Self.StepCount):
            comptime s_i = Self._Steps[i]
            comptime assert (
                s_i.Version > Int64(0)
            ), "Migration version must be strictly positive"
            comptime assert (
                len(s_i.Name.as_bytes()) > 0
            ), "Migration step name must be non-empty"
            comptime assert (
                len(s_i.UpSql.as_bytes()) > 0
            ), "Migration step up_sql must be non-empty"
            comptime if i > 0:
                comptime prev = Self._Steps[i - 1]
                comptime assert s_i.Version > prev.Version, String(
                    "SqlSchema migration catalog error: versions must be"
                    " strictly ascending and unique (v",
                    s_i.Version,
                    " <= v",
                    prev.Version,
                    ")",
                )

    @staticmethod
    def step_version(idx: Int) -> Int64:
        comptime for i in range(Self.StepCount):
            if i == idx:
                return Self._Steps[i].Version
        return Int64(0)

    @staticmethod
    def step_name(idx: Int) -> StaticString:
        comptime for i in range(Self.StepCount):
            if i == idx:
                return Self._Steps[i].Name
        return StaticString("")

    @staticmethod
    def step_up_sql(idx: Int) -> StaticString:
        comptime for i in range(Self.StepCount):
            if i == idx:
                return Self._Steps[i].UpSql
        return StaticString("")

    @staticmethod
    def step_down_sql(idx: Int) -> StaticString:
        comptime for i in range(Self.StepCount):
            if i == idx:
                return Self._Steps[i].DownSql
        return StaticString("")

    @staticmethod
    def step_no_tx(idx: Int) -> Bool:
        comptime for i in range(Self.StepCount):
            if i == idx:
                return Self._Steps[i].NoTx
        return False

    @staticmethod
    def to_migration_steps() -> List[MigrationStep]:
        Self.assert_valid()
        var out = List[MigrationStep](capacity=Self.StepCount)
        comptime for i in range(Self.StepCount):
            comptime s = Self._Steps[i]
            out.append(
                MigrationStep.static_step(
                    s.Version, s.Name, s.UpSql, s.DownSql, s.NoTx
                )
            )
        return out^
