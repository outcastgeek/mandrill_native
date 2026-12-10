"""Compile-time validated static route tables and zero-allocation unrolled dispatch."""

from std.collections import Array
from effect.core.capture import UnsafeAuditedCapture
from .static_http import _is_valid_method
from .types import AsgiScope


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
        """Unrolled compile-time route matcher returning the matched route id or -1.
        """
        _ = Self()
        comptime for i in range(Self.N):
            comptime entry = Self.routes[i]
            comptime if entry.method == "*":
                if scope.path_equals(entry.path):
                    return entry.id
            else:
                if scope.method_equals(entry.method) and scope.path_equals(
                    entry.path
                ):
                    return entry.id
        return -1
