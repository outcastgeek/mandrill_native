"""Compile-time validated static route tables and zero-allocation unrolled dispatch."""

from std.collections import Array
from std.ffi import c_size_t
from effect.core.capture import UnsafeAuditedCapture
from .ffi import CAsgiSlice
from .static_http import _is_valid_method
from .types import AsgiScope


@always_inline
def _slice_equals_comptime[expected: StaticString](slice: CAsgiSlice) -> Bool:
    """Length-first compile-time specialized byte equality (1-cycle length reject, 0 FFI calls).
    """
    comptime raw = expected.as_bytes()
    comptime expected_len = len(raw)
    if Int(slice.len) != expected_len:
        return False
    comptime if expected_len == 0:
        return True
    if slice.data == c_size_t(0):
        return False
    var ptr = Pointer[UInt8, ImmUntrackedOrigin](
        unsafe_from_address=Int(slice.data)
    )
    for i in range(expected_len):
        if ptr[unsafe_offset=i] != raw[i]:
            return False
    return True


@fieldwise_init
struct RouteEntry(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Static `(method, path) -> id` route entry validated at compile time.

    Use `method = "*"` to match any HTTP method for `path`.
    """

    var method: StaticString
    var path: StaticString
    var id: Int

    @staticmethod
    def audit_capture():
        pass


def _is_valid_route_path(path: StaticString) -> Bool:
    var raw = path.as_bytes()
    if len(raw) == 0:
        return False
    if raw[0] != UInt8(ord("/")):
        return False
    for i in range(len(raw)):
        var b = raw[i]
        if b == UInt8(0) or b == UInt8(10) or b == UInt8(13) or b == UInt8(32):
            return False
    return True


def _is_valid_route_method(method: StaticString) -> Bool:
    if method == "*":
        return True
    return _is_valid_method(method)


def _routes_have_valid_entries[N: Int](routes: Array[RouteEntry, N]) -> Bool:
    for i in range(N):
        if not _is_valid_route_method(routes[i].method):
            return False
        if not _is_valid_route_path(routes[i].path):
            return False
        if routes[i].id < 0:
            return False
    return True


def _routes_have_no_duplicates[N: Int](routes: Array[RouteEntry, N]) -> Bool:
    for i in range(N):
        for j in range(i + 1, N):
            if (
                routes[i].method == routes[j].method
                and routes[i].path == routes[j].path
            ):
                return False
    return True


struct StaticRouteTable[N: Int, routes: Array[RouteEntry, N]](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Compile-time validated route table with zero-allocation `comptime for` dispatch.
    """

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert _routes_have_valid_entries[Self.N](Self.routes), (
            "RouteEntry must have a valid uppercase method (or '*'), leading"
            " '/', and non-negative id"
        )
        comptime assert _routes_have_no_duplicates[Self.N](
            Self.routes
        ), "StaticRouteTable contains duplicate (method, path) route entries"

    @staticmethod
    def dispatch(scope: AsgiScope) -> Int:
        """Unrolled compile-time length-first route matcher on cached `scope._view` (0 FFI calls).
        """
        _ = Self()
        var view = scope.header_view()
        comptime for i in range(Self.N):
            comptime entry = Self.routes[i]
            comptime if entry.method == "*":
                if _slice_equals_comptime[entry.path](view.path):
                    return entry.id
            else:
                if _slice_equals_comptime[entry.method](
                    view.method
                ) and _slice_equals_comptime[entry.path](view.path):
                    return entry.id
        return -1
