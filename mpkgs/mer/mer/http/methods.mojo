"""Dual HTTP verb bitmask vocabulary (`GET`..`ANY` and `Method.GET`..`Method.ANY`) for `@mpkgs/mer`.

Maps 1:1 onto `asgi.ASGI_METHOD_*` (`UInt32` bitmasks composable with `|`, e.g. `GET | HEAD` or
`Method.GET | Method.HEAD`). The namespaced carrier is named `Method` rather than `HttpMethod`
to avoid colliding with `effect.HttpMethod`.
"""

from asgi import (
    ASGI_METHOD_ALL_STANDARD_MASK,
    ASGI_METHOD_CONNECT,
    ASGI_METHOD_DELETE,
    ASGI_METHOD_GET,
    ASGI_METHOD_HEAD,
    ASGI_METHOD_OPTIONS,
    ASGI_METHOD_PATCH,
    ASGI_METHOD_POST,
    ASGI_METHOD_PUT,
    ASGI_METHOD_TRACE,
)

comptime GET: UInt32 = ASGI_METHOD_GET
comptime HEAD: UInt32 = ASGI_METHOD_HEAD
comptime POST: UInt32 = ASGI_METHOD_POST
comptime PUT: UInt32 = ASGI_METHOD_PUT
comptime DELETE: UInt32 = ASGI_METHOD_DELETE
comptime PATCH: UInt32 = ASGI_METHOD_PATCH
comptime OPTIONS: UInt32 = ASGI_METHOD_OPTIONS
comptime TRACE: UInt32 = ASGI_METHOD_TRACE
comptime CONNECT: UInt32 = ASGI_METHOD_CONNECT
comptime ANY: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK


struct Method(Copyable, ImplicitlyCopyable, Movable):
    """Namespaced HTTP method bitmask constants matching `asgi.ASGI_METHOD_*`.

    Composable with bitwise `|` (for example, `Method.GET | Method.HEAD`).
    Named `Method` rather than `HttpMethod` to avoid colliding with `effect.HttpMethod`.
    """

    comptime GET: UInt32 = ASGI_METHOD_GET
    comptime HEAD: UInt32 = ASGI_METHOD_HEAD
    comptime POST: UInt32 = ASGI_METHOD_POST
    comptime PUT: UInt32 = ASGI_METHOD_PUT
    comptime DELETE: UInt32 = ASGI_METHOD_DELETE
    comptime PATCH: UInt32 = ASGI_METHOD_PATCH
    comptime OPTIONS: UInt32 = ASGI_METHOD_OPTIONS
    comptime TRACE: UInt32 = ASGI_METHOD_TRACE
    comptime CONNECT: UInt32 = ASGI_METHOD_CONNECT
    comptime ANY: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK
