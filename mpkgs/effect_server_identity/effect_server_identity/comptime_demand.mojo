"""Compile-time exact Rust Identity demand validation via `mandrill_comptime_query_demand_v1`.

Evaluates the workspace's real `effect_server_identity_bridge::demand::compute_identity_demand`
calculator inside Mojo 1.3.0's `--interpreter-libs` comptime host plugin (`BRIDGE_IDENTITY = 5`).
NEVER links `libmandrill_comptime_v1` into shipping binaries: every FFI call runs exclusively at
`comptime` and folds into immediate compile-time integers or fails `mojo build` with Rust's exact
UTF-8 validation diagnostic.
"""

from std.collections import Array
from std.ffi import external_call
from std.sys import align_of, size_of
from effect.core.capture import UnsafeAuditedCapture
from .config import IdentityCapacity
from .ffi import CIdentityCapacities, assert_identity_c_abi_layouts

# Exact bridge selector matching `crates/mandrill_comptime/src/demand.rs::BRIDGE_IDENTITY`.
comptime BRIDGE_IDENTITY = UInt64(5)
# Host-compiler-only UTF-8 error diagnostic scratch capacity for `mandrill_comptime_query_demand_v1`.
comptime IDENTITY_COMPTIME_DIAG_BYTES = 512


@fieldwise_init
struct IdentityComptimeDemand(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Exact compile-time Rust Identity segment floor `(min_total_bytes, required_align)`.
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
            "IdentityComptimeDemand(min_total_bytes=",
            self.min_total_bytes,
            ", required_align=",
            self.required_align,
            ")",
        )


@fieldwise_init
struct _IdentityComptimeDemandRaw(Copyable, Movable, Writable):
    var rc: Int64
    var min_total_bytes: Int
    var required_align: Int
    var err_len: Int
    var err_buf: Array[UInt8, IDENTITY_COMPTIME_DIAG_BYTES]

    def write_to(self, mut writer: Some[Writer]):
        if self.rc == Int64(0):
            writer.write("ok")
            return
        if self.err_len > 0:
            var span = Span(self.err_buf)[: self.err_len]
            writer.write(StringSpan(unsafe_from_utf8=span))
            return
        writer.write(
            "mandrill_comptime_query_demand_v1(BRIDGE_IDENTITY) failed without"
            " diagnostic"
        )


def _query_identity_demand_raw[
    cap: IdentityCapacity,
]() -> _IdentityComptimeDemandRaw:
    assert_identity_c_abi_layouts()
    comptime assert (
        size_of[CIdentityCapacities]() == 52
    ), "CIdentityCapacities must be 52 bytes"
    comptime assert (
        align_of[CIdentityCapacities]() == 4
    ), "CIdentityCapacities must be 4-byte aligned"
    var input = CIdentityCapacities.from_config(cap)
    var out_pair = Array[UInt64, 2](fill=UInt64(0))
    var err_buf = Array[UInt8, IDENTITY_COMPTIME_DIAG_BYTES](fill=UInt8(0))
    var cap_ptr = Pointer(to=input).unsafe_bitcast[UInt8]()
    var out_ptr = Pointer(to=out_pair[0])
    var err_ptr = Pointer(to=err_buf[0])
    var rc = external_call["mandrill_comptime_query_demand_v1", Int64](
        BRIDGE_IDENTITY,
        cap_ptr,
        UInt64(size_of[CIdentityCapacities]()),
        out_ptr,
        err_ptr,
        UInt64(IDENTITY_COMPTIME_DIAG_BYTES),
    )
    _ = input
    if rc == Int64(0):
        return _IdentityComptimeDemandRaw(
            Int64(0),
            Int(out_pair[0]),
            Int(out_pair[1]),
            0,
            err_buf^,
        )
    var err_len = 0
    if rc > Int64(0):
        err_len = Int(rc)
        if err_len > IDENTITY_COMPTIME_DIAG_BYTES:
            err_len = IDENTITY_COMPTIME_DIAG_BYTES
    return _IdentityComptimeDemandRaw(rc, 0, 0, err_len, err_buf^)


def comptime_query_identity_demand[
    cap: IdentityCapacity,
]() -> IdentityComptimeDemand:
    """Query exact `(min_total_bytes, required_align)` from Rust `compute_identity_demand` at `comptime`.
    """
    comptime raw = _query_identity_demand_raw[cap]()
    comptime assert raw.rc == Int64(0), t"{raw}"
    return IdentityComptimeDemand(raw.min_total_bytes, raw.required_align)


def comptime_assert_identity_budget[
    cap: IdentityCapacity,
    budget_bytes: Int,
    align: Int,
]():
    """Verify at `mojo build` `comptime` that `(budget_bytes, align)` satisfies exact Rust Identity demand.
    """
    comptime demand = comptime_query_identity_demand[cap]()
    comptime assert align > 0 and (
        align & (align - 1)
    ) == 0, t"Identity segment alignment ({align}) must be a positive power of two"
    comptime assert align >= demand.required_align, (
        t"Identity segment alignment ({align}) is smaller than required Rust"
        t" alignment ({demand.required_align})"
    )
    comptime assert budget_bytes >= demand.min_total_bytes, (
        t"Identity segment budget ({budget_bytes} bytes) is smaller than exact"
        t" Rust demand floor ({demand.min_total_bytes} bytes)"
    )
