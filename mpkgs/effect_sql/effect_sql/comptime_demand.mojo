"""Compile-time exact Rust SQL demand validation via `mandrill_comptime_query_demand_v1`.

Evaluates the workspace's real `effect_sql_bridge::demand::compute_sql_demand` calculator
inside Mojo 1.3.0's `--interpreter-libs` comptime host plugin (`BRIDGE_SQL = 4`).
NEVER links `libmandrill_comptime_v1` into shipping binaries: every FFI call runs
exclusively at `comptime` and folds into immediate compile-time integers or fails
`mojo build` with Rust's exact UTF-8 validation diagnostic.
"""

from std.collections import Array
from std.ffi import external_call
from std.sys import align_of, size_of
from effect.core.capture import UnsafeAuditedCapture
from .config import SqlCapacities
from .ffi import CSqlCapacities, assert_sql_c_abi_layouts

# Exact bridge selector matching `crates/mandrill_comptime/src/demand.rs::BRIDGE_SQL`.
comptime BRIDGE_SQL = UInt64(4)
# Host-compiler-only UTF-8 error diagnostic scratch capacity for `mandrill_comptime_query_demand_v1`.
comptime SQL_COMPTIME_DIAG_BYTES = 512


@fieldwise_init
struct SqlComptimeDemand(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Exact compile-time Rust SQL segment floor `(min_total_bytes, required_align)`.
    """

    var min_total_bytes: Int
    var required_align: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __eq__(self, other: Self) -> Bool:
        return (
            self.min_total_bytes == other.min_total_bytes
            and self.required_align == other.required_align
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "SqlComptimeDemand(min_total_bytes=",
            self.min_total_bytes,
            ", required_align=",
            self.required_align,
            ")",
        )


@fieldwise_init
struct _SqlComptimeDemandRaw(Copyable, Movable, Writable):
    var rc: Int64
    var min_total_bytes: Int
    var required_align: Int
    var err_len: Int
    var err_buf: Array[UInt8, SQL_COMPTIME_DIAG_BYTES]

    def write_to(self, mut writer: Some[Writer]):
        if self.rc == Int64(0):
            writer.write("ok")
            return
        if self.err_len > 0:
            var span = Span(self.err_buf)[: self.err_len]
            writer.write(StringSpan(unsafe_from_utf8=span))
            return
        writer.write(
            "mandrill_comptime_query_demand_v1(BRIDGE_SQL) failed without"
            " diagnostic"
        )


def _query_sql_demand_raw[cap: SqlCapacities]() -> _SqlComptimeDemandRaw:
    assert_sql_c_abi_layouts()
    comptime assert (
        size_of[CSqlCapacities]() == 88
    ), "CSqlCapacities must be 88 bytes"
    comptime assert (
        align_of[CSqlCapacities]() == 4
    ), "CSqlCapacities must be 4-byte aligned"
    var input = CSqlCapacities.from_config(cap)
    var out_pair = Array[UInt64, 2](fill=UInt64(0))
    var err_buf = Array[UInt8, SQL_COMPTIME_DIAG_BYTES](fill=UInt8(0))
    var cap_ptr = Pointer(to=input).unsafe_bitcast[UInt8]()
    var out_ptr = Pointer(to=out_pair[0])
    var err_ptr = Pointer(to=err_buf[0])
    var rc = external_call["mandrill_comptime_query_demand_v1", Int64](
        BRIDGE_SQL,
        cap_ptr,
        UInt64(size_of[CSqlCapacities]()),
        out_ptr,
        err_ptr,
        UInt64(SQL_COMPTIME_DIAG_BYTES),
    )
    _ = input
    if rc == Int64(0):
        return _SqlComptimeDemandRaw(
            Int64(0),
            Int(out_pair[0]),
            Int(out_pair[1]),
            0,
            err_buf^,
        )
    var err_len = 0
    if rc > Int64(0):
        err_len = Int(rc)
        if err_len > SQL_COMPTIME_DIAG_BYTES:
            err_len = SQL_COMPTIME_DIAG_BYTES
    return _SqlComptimeDemandRaw(rc, 0, 0, err_len, err_buf^)


def comptime_query_sql_demand[cap: SqlCapacities]() -> SqlComptimeDemand:
    """Evaluate exact Rust SQL demand for `cap` at compile time."""
    comptime raw = _query_sql_demand_raw[cap]()
    comptime assert raw.rc == Int64(0), String(raw)
    return SqlComptimeDemand(raw.min_total_bytes, raw.required_align)


def comptime_assert_sql_budget[
    cap: SqlCapacities,
    segment_bytes: Int,
    alignment: Int = 64,
]():
    """Assert at compile time that `(segment_bytes, alignment)` satisfies Rust's exact SQL floor.
    """
    comptime demand = comptime_query_sql_demand[cap]()
    comptime assert segment_bytes >= demand.min_total_bytes, (
        "SQL segment budget is smaller than Rust's exact demand floor"
    )
    comptime assert alignment >= demand.required_align, (
        "SQL segment alignment is smaller than Rust's required alignment"
    )
