"""Compile-time `StaticRouteTable` declarations for the ASGI 3.0 Gateway example."""

from std.collections import Array
from asgi import RouteEntry


comptime GATEWAY_ROUTES: Array[RouteEntry, 11] = [
    RouteEntry("GET", "/health", 1),
    RouteEntry("HEAD", "/health", 1),
    RouteEntry("POST", "/echo", 2),
    RouteEntry("POST", "/trailers", 3),
    RouteEntry("GET", "/owned", 4),
    RouteEntry("GET", "/cpu", 5),
    RouteEntry("GET", "/sleep", 6),
    RouteEntry("GET", "/error", 7),
    RouteEntry("GET", "/defect", 8),
    RouteEntry("GET", "/ext", 9),
    RouteEntry("GET", "/memory", 10),
]
