"""Compile-fail test: duplicate (method, path) entries in StaticRouteTable must not compile."""

from std.collections import Array
from asgi import RouteEntry, StaticRouteTable


def main():
    comptime ROUTES: Array[RouteEntry, 2] = [
        RouteEntry("GET", "/health", 1),
        RouteEntry("GET", "/health", 2),
    ]
    # Invalid: duplicate ("GET", "/health") route!
    _ = StaticRouteTable[2, ROUTES]()
