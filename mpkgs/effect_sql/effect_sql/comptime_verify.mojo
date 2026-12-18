"""Compile-time Turso SQL & migration verification via Mojo 1.3.0 `--interpreter-libs`.

Calls the workspace's host-only `crates/mandrill_comptime` (`mandrill_comptime_turso_verify_v1`)
strictly inside `mojo build` `comptime`:
  - `verify_migrations_comptime[Catalog, verify_reversibility=True]()` runs real `effect_sql::SqlMigrator`
    (`initialize -> up -> trailing reversible plan_down -> down -> up`) on a cached ephemeral `:memory:`
    Turso database inside `mojo build` (Negative Proof #74).
  - `checked_raw_sql[Catalog, SQL, expected_params=-1]()` runs real `sqlx::Executor::describe(SQL)`
    against the migrated `:memory:` Turso database inside `mojo build` and folds into a zero-cost
    `CheckedSqlQuery[SQL, param_count, col_count, non_null_mask]` (Negative Proof #73).
  - `verify_schema_query_comptime[Catalog, QueryType]()` verifies any `SqlSchema` query against real
    Turso `describe()` inside `mojo build`.

ZERO runtime dependency on `libmandrill_comptime_v1`: shipping binaries remain 100% static `.a`.
"""

from std.collections import Array
from std.ffi import external_call
from effect.core.capture import UnsafeAuditedCapture
from .schema import MigrationCatalogSpec, SchemaQuerySpec, SqlNull
from .statement import OneShotStatement, SqlParam

# Verification flags matching `crates/mandrill_comptime/src/turso_verify.rs`.
comptime _TURSO_FLAG_VERIFY_REVERSIBILITY = UInt32(1) << UInt32(0)
comptime _TURSO_FLAG_CHECK_EXPECTED_PARAMS = UInt32(1) << UInt32(1)
# Host-compiler-only UTF-8 error diagnostic buffer capacity for `mandrill_comptime_turso_verify_v1`.
comptime _TURSO_VERIFY_DIAG_BYTES = 1024


def _append_u8(mut buf: List[UInt8], val: UInt8):
    buf.append(val)


def _append_u16_le(mut buf: List[UInt8], val: UInt16):
    buf.append(UInt8(val & UInt16(0xFF)))
    buf.append(UInt8((val >> UInt16(8)) & UInt16(0xFF)))


def _append_u32_le(mut buf: List[UInt8], val: UInt32):
    buf.append(UInt8(val & UInt32(0xFF)))
    buf.append(UInt8((val >> UInt32(8)) & UInt32(0xFF)))
    buf.append(UInt8((val >> UInt32(16)) & UInt32(0xFF)))
    buf.append(UInt8((val >> UInt32(24)) & UInt32(0xFF)))


def _append_i64_le(mut buf: List[UInt8], val: Int64):
    var u = UInt64(val)
    for shift in range(8):
        buf.append(UInt8((u >> UInt64(shift * 8)) & UInt64(0xFF)))


def _append_bytes(mut buf: List[UInt8], raw: Span[mut=False, UInt8, _]):
    for i in range(len(raw)):
        buf.append(raw[i])


@fieldwise_init
struct _TursoVerifyRaw(Copyable, Movable, Writable):
    var rc: Int64
    var param_count: Int
    var col_count: Int
    var non_null_mask: UInt64
    var err_len: Int
    var err_buf: Array[UInt8, _TURSO_VERIFY_DIAG_BYTES]

    def write_to(self, mut writer: Some[Writer]):
        if self.rc == Int64(0):
            writer.write("ok")
            return
        if self.err_len > 0:
            var span = Span(self.err_buf)[: self.err_len]
            writer.write(StringSpan(unsafe_from_utf8=span))
            return
        writer.write(
            "mandrill_comptime_turso_verify_v1 failed without diagnostic"
        )


def _run_turso_verify_frame[
    Catalog: MigrationCatalogSpec,
    verify_reversibility: Bool,
    expected_params: Int,
](query_sql: String) -> _TursoVerifyRaw:
    Catalog.assert_valid()
    var frame = List[UInt8]()
    var flags = UInt32(0)
    comptime if verify_reversibility:
        flags |= _TURSO_FLAG_VERIFY_REVERSIBILITY
    comptime if expected_params >= 0:
        flags |= _TURSO_FLAG_CHECK_EXPECTED_PARAMS
    _append_u32_le(frame, flags)
    var exp_u32 = UInt32(expected_params) if expected_params >= 0 else UInt32(0)
    _append_u32_le(frame, exp_u32)
    _append_u32_le(frame, UInt32(Catalog.StepCount))

    comptime for i in range(Catalog.StepCount):
        comptime ver = Catalog.step_version(i)
        comptime name_s = Catalog.step_name(i)
        comptime up_s = Catalog.step_up_sql(i)
        comptime down_s = Catalog.step_down_sql(i)
        comptime no_tx = Catalog.step_no_tx(i)
        var name_b = name_s.as_bytes()
        var up_b = up_s.as_bytes()
        var down_b = down_s.as_bytes()
        var rev_flag = UInt8(1) if len(down_b) > 0 else UInt8(0)
        var no_tx_flag = UInt8(1) if no_tx else UInt8(0)
        _append_i64_le(frame, ver)
        _append_u8(frame, rev_flag)
        _append_u8(frame, no_tx_flag)
        _append_u16_le(frame, UInt16(0))
        _append_u32_le(frame, UInt32(len(name_b)))
        _append_u32_le(frame, UInt32(len(up_b)))
        _append_u32_le(frame, UInt32(len(down_b)))
        _append_bytes(frame, name_b)
        _append_bytes(frame, up_b)
        _append_bytes(frame, down_b)

    var q_bytes = query_sql.as_bytes()
    _append_u32_le(frame, UInt32(len(q_bytes)))
    _append_bytes(frame, q_bytes)

    var out_meta = Array[UInt64, 3](fill=UInt64(0))
    var err_buf = Array[UInt8, _TURSO_VERIFY_DIAG_BYTES](fill=UInt8(0))
    var rc = external_call["mandrill_comptime_turso_verify_v1", Int64](
        frame.unsafe_ptr(),
        UInt64(len(frame)),
        Pointer(to=out_meta[0]),
        UInt64(3),
        Pointer(to=err_buf[0]),
        UInt64(_TURSO_VERIFY_DIAG_BYTES),
    )
    _ = frame^
    if rc == Int64(0):
        return _TursoVerifyRaw(
            Int64(0),
            Int(out_meta[0]),
            Int(out_meta[1]),
            out_meta[2],
            0,
            err_buf^,
        )
    var err_len = 0
    if rc > Int64(0):
        err_len = Int(rc)
        if err_len > _TURSO_VERIFY_DIAG_BYTES:
            err_len = _TURSO_VERIFY_DIAG_BYTES
    return _TursoVerifyRaw(rc, 0, 0, UInt64(0), err_len, err_buf^)


@fieldwise_init
struct MigrationVerificationProof(
    Copyable, Equatable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Compile-time witness proving `Catalog` passed real Turso migration & reversibility checks."""

    var step_count: Int
    var reversibility_verified: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __eq__(self, other: Self) -> Bool:
        return (
            self.step_count == other.step_count
            and self.reversibility_verified == other.reversibility_verified
        )


def verify_migrations_comptime[
    Catalog: MigrationCatalogSpec,
    verify_reversibility: Bool = True,
]() -> MigrationVerificationProof:
    """Verify `Catalog` at `mojo build` compile time using real `:memory:` Turso `SqlMigrator`.

    When `verify_reversibility=True`, proves every trailing reversible migration round-trips
    through `up -> plan_down -> down -> up` cleanly. Fails `mojo build` with Turso's exact
    error diagnostic on any invalid DDL or broken `down_sql` (Negative Proof #74).
    """
    comptime raw = _run_turso_verify_frame[
        Catalog, verify_reversibility, -1
    ](String(""))
    comptime assert raw.rc == Int64(0), String(
        "Turso comptime migration verification failed: ",
        raw,
    )
    return MigrationVerificationProof(Catalog.StepCount, verify_reversibility)


def _raw_arg_to_sql_param[ArgT: AnyType](arg: ArgT) -> SqlParam:
    comptime if ArgT == SqlParam:
        return Pointer(to=arg).unsafe_bitcast[SqlParam]()[].copy()
    elif ArgT == SqlNull:
        return SqlParam.null()
    elif ArgT == Int64:
        return SqlParam.int64(Pointer(to=arg).unsafe_bitcast[Int64]()[])
    elif ArgT == Int:
        return SqlParam.int64(Int64(Pointer(to=arg).unsafe_bitcast[Int]()[]))
    elif ArgT == Bool:
        var b = Pointer(to=arg).unsafe_bitcast[Bool]()[]
        return SqlParam.int64(Int64(1) if b else Int64(0))
    elif ArgT == Float64:
        return SqlParam.float64(Pointer(to=arg).unsafe_bitcast[Float64]()[])
    elif ArgT == String:
        return SqlParam.text(Pointer(to=arg).unsafe_bitcast[String]()[].copy())
    elif ArgT == StaticString:
        return SqlParam.text_static(
            Pointer(to=arg).unsafe_bitcast[StaticString]()[]
        )
    elif ArgT == List[UInt8]:
        return SqlParam.blob(
            Pointer(to=arg).unsafe_bitcast[List[UInt8]]()[].copy()
        )
    elif ArgT == Optional[Int64]:
        ref opt = Pointer(to=arg).unsafe_bitcast[Optional[Int64]]()[]
        if case .some(v) = opt:
            return SqlParam.int64(v)
        return SqlParam.null()
    elif ArgT == Optional[String]:
        ref opt = Pointer(to=arg).unsafe_bitcast[Optional[String]]()[]
        if case .some(ref v) = opt:
            return SqlParam.text(v.copy())
        return SqlParam.null()
    else:
        comptime assert False, (
            "Unsupported bind argument type passed to CheckedSqlQuery.bind(...)"
        )


struct CheckedSqlQuery[
    SQL: StaticString,
    param_count: Int,
    col_count: Int,
    non_null_mask: UInt64,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Compile-time Turso-verified SQL query carrying exact `describe()` metadata."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    @staticmethod
    def column_is_not_null(col_idx: Int) -> Bool:
        if col_idx < 0 or col_idx >= 64:
            return False
        return (
            Self.non_null_mask & (UInt64(1) << UInt64(col_idx))
        ) != UInt64(0)

    def bind[*Args: AnyType](self, *args: *Args) -> OneShotStatement:
        """Bind exactly `param_count` parameters (checked at compile time) into `OneShotStatement`."""
        comptime assert len(Args) == Self.param_count, String(
            "CheckedSqlQuery bind arity mismatch: Turso describe() requires ",
            Self.param_count,
            " parameters, got ",
            len(Args),
        )
        var params = List[SqlParam](capacity=Self.param_count)
        comptime for i in range(len(Args)):
            params.append(_raw_arg_to_sql_param[Args[i]](args[i]))
        return OneShotStatement(static_sql=Self.SQL, params=params^)


def checked_raw_sql[
    Catalog: MigrationCatalogSpec,
    SQL: StaticString,
    expected_params: Int = -1,
    _meta: _TursoVerifyRaw = _run_turso_verify_frame[
        Catalog, False, expected_params
    ](String(SQL)),
]() -> CheckedSqlQuery[
    SQL,
    _meta.param_count,
    _meta.col_count,
    _meta.non_null_mask,
]:
    """Verify arbitrary SQL (CTEs, windows, joins, DML) against real Turso `describe()` at `mojo build`.

    Fails compilation immediately with Turso's exact diagnostic on any unknown table,
    unknown column, syntax error, or parameter-count mismatch (Negative Proof #73).
    """
    comptime assert _meta.rc == Int64(0), String(
        "Turso comptime SQL verification failed for query: ",
        _meta,
    )
    return CheckedSqlQuery[
        SQL,
        _meta.param_count,
        _meta.col_count,
        _meta.non_null_mask,
    ]()


def verify_schema_query_comptime[
    Catalog: MigrationCatalogSpec, QueryType: SchemaQuerySpec
]() -> Int:
    """Verify a `SqlSchema` query against real migrated Turso `describe()` at `mojo build`."""
    comptime raw = _run_turso_verify_frame[
        Catalog, False, QueryType.PARAM_COUNT
    ](QueryType.sql_string())
    comptime assert raw.rc == Int64(0), String(
        "Turso comptime SchemaQuery verification failed: ",
        raw,
    )
    return raw.col_count
