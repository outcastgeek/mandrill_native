"""Compile-time StaticRouteTable, 1-FFI fast_sync replies, and full Effect HTTP/WS handlers."""

from std.atomic import Ordering
from std.collections import Array
from std.collections.string import StringSpan
from std.ffi import c_size_t
from std.memory import unsafe_memcpy
from effect import (
    Defect,
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    MemoryError,
    RegionAllocator,
    SharedSlot,
)
from asgi import (
    ASGI_PENDING,
    AsgiBytes,
    AsgiError,
    AsgiQuickReply,
    AsgiScope,
    CAsgiQuickReply,
    HeaderBuf,
    HttpResponseHandle,
    RouteEntry,
    StaticRouteTable,
    asgi_deny_ws,
    asgi_echo_http,
    asgi_echo_ws,
    asgi_send_http_complete,
    asgi_tokio_blocking,
    asgi_tokio_sleep,
)
from .budget import MEMORY_JSON_STACK_BUF_BYTES
from .env import GatewayEnv, GatewayServices
from .lifespan import handle_lifespan
from .policy import drop_http_done, id_err, on_mem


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


struct _StackBufWriter(Movable, Writer):
    """Fixed-capacity stack `Writer` avoiding heap `String` allocations on hot routes.
    """

    var _bytes: Array[UInt8, MEMORY_JSON_STACK_BUF_BYTES]
    var _used: Int

    def __init__(out self):
        self._bytes = Array[UInt8, MEMORY_JSON_STACK_BUF_BYTES](
            uninitialized=True
        )
        self._used = 0

    def write_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        var n = len(bytes)
        if n <= 0 or n > MEMORY_JSON_STACK_BUF_BYTES - self._used:
            return
        unsafe_memcpy(
            dest=Pointer(to=self._bytes[0]).unsafe_offset(self._used),
            src=bytes.unsafe_ptr(),
            count=n,
        )
        self._used += n

    def write_string(mut self, text: StringSpan):
        self.write_bytes(text.as_bytes())

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = Span(self._bytes)
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=self._used,
        )


def _cpu_compute_work(ctx: c_size_t) abi("C") -> Int32:
    """Deterministic CPU compute workload executed off the event loop."""
    var acc: UInt64 = 1469598103934665603
    for i in range(250_000):
        acc = (acc ^ UInt64(i)) * UInt64(1099511628211)
    return Int32(acc & UInt64(0x7FFFFFFF))


def _format_memory_json_buf(
    ref svc: GatewayServices,
) raises AsgiError -> _StackBufWriter:
    var rep = svc.rt.memory_report()
    var drv_u = svc.driver_mem.usage()
    var pay_u = svc.payload_mem.usage()
    var cln_u = svc.cleanup_mem.usage()
    var served = Int(
        svc.state.value().requests_served.load[ordering=Ordering.relaxed]()
    )
    var buf = _StackBufWriter()
    buf.write(
        '{"rust_committed":',
        rep.committed_bytes,
        ',"rust_bridge_active":',
        rep.bridge.active_bytes,
        ',"rust_bodies_active":',
        rep.bodies.active_bytes,
        ',"mojo_driver_active":',
        drv_u.active,
    )
    buf.write(
        ',"mojo_payload_active":',
        pay_u.active,
        ',"mojo_cleanup_active":',
        cln_u.active,
        ',"requests_served":',
        served,
        "}",
    )
    return buf^


def _build_ext_owned_bytes(
    scope: AsgiScope, allocator: RegionAllocator
) raises MemoryError -> AsgiBytes:
    """Write `ext=<tag>` directly into `AsgiPayloadSegment` with zero heap `String` allocations.
    """
    var prefix = StaticString("ext=").as_bytes()
    if case .some(ext) = scope.find_extension(UInt64(777)):
        var tag_len = Int(ext.data.len)
        if tag_len < 0 or ext.data.data == c_size_t(0):
            tag_len = 0
        var alloc = allocator.allocate_bytes(len(prefix) + tag_len, 1)
        var dst = alloc.mutable_span().unsafe_ptr()
        unsafe_memcpy(dest=dst, src=prefix.unsafe_ptr(), count=len(prefix))
        if tag_len > 0:
            var src = Pointer[UInt8, ImmUntrackedOrigin](
                unsafe_from_address=Int(ext.data.data)
            )
            unsafe_memcpy(
                dest=dst.unsafe_offset(len(prefix)), src=src, count=tag_len
            )
        return AsgiBytes.from_allocation(allocator, alloc^)
    return AsgiBytes.copy_from_bytes(
        allocator, StaticString("ext=none").as_bytes()
    )


def gateway_fast_sync(
    scope: AsgiScope,
    services: SharedSlot[GatewayServices],
    mut reply: CAsgiQuickReply,
) -> Int32:
    """1-FFI, 0-spinlock, 0-driver synchronous fast path for single-shot HTTP routes.

    Handles `/health`, `/owned`, `/ext`, `/memory`, and `404` directly into Rust's stack
    `AsgiQuickReply`. Returns `ASGI_PENDING` for streaming, async, and policy routes so
    they execute through the full universal `Effect[NoneType, AsgiError, GatewayEnv]` engine.
    """
    var route_id = StaticRouteTable[11, GATEWAY_ROUTES].dispatch(scope)
    ref svc = services.value()

    if route_id == 1:
        _ = svc.state._unsafe_mut_pointer()[].requests_served.fetch_add[
            ordering=Ordering.relaxed
        ](1)
        return AsgiQuickReply.write_static[200, "text/plain"](reply, "ok")

    if route_id == 4:
        _ = svc.state._unsafe_mut_pointer()[].requests_served.fetch_add[
            ordering=Ordering.relaxed
        ](1)
        try:
            var owned = AsgiBytes.copy_from_bytes(
                svc.payload_alloc,
                StaticString("owned-from-AsgiPayloadSegment").as_bytes(),
            )
            return AsgiQuickReply.write_bytes[200, "text/plain"](reply, owned^)
        except:
            return ASGI_PENDING

    if route_id == 9:
        _ = svc.state._unsafe_mut_pointer()[].requests_served.fetch_add[
            ordering=Ordering.relaxed
        ](1)
        try:
            var owned = _build_ext_owned_bytes(scope, svc.payload_alloc)
            return AsgiQuickReply.write_bytes[200, "text/plain"](reply, owned^)
        except:
            return ASGI_PENDING

    if route_id == 10:
        _ = svc.state._unsafe_mut_pointer()[].requests_served.fetch_add[
            ordering=Ordering.relaxed
        ](1)
        try:
            var buf = _format_memory_json_buf(svc)
            var owned = AsgiBytes.copy_from_bytes(
                svc.payload_alloc, buf.as_span()
            )
            return AsgiQuickReply.write_bytes[200, "application/json"](
                reply, owned^
            )
        except:
            return ASGI_PENDING

    if route_id == -1:
        _ = svc.state._unsafe_mut_pointer()[].requests_served.fetch_add[
            ordering=Ordering.relaxed
        ](1)
        return AsgiQuickReply.write_static[404, "text/plain"](
            reply, "not found"
        )

    return ASGI_PENDING


def _send_owned_reply(
    c: EffectConstruction[AsgiError, GatewayEnv],
    status: UInt16,
    content_type_json: Bool,
    var owned: AsgiBytes,
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    var hdr = HeaderBuf[1]()
    if content_type_json:
        _ = hdr.push_static["content-type", "application/json"]()
    else:
        _ = hdr.push_static["content-type", "text/plain"]()
    return asgi_send_http_complete[AsgiError, GatewayEnv, 1](
        c, id_err, status, hdr, owned^
    )


def _reply_with_owned_bytes(
    c: EffectConstruction[AsgiError, GatewayEnv],
    mut env: GatewayEnv,
    status: UInt16,
    content_type_json: Bool,
    bytes: Span[UInt8, _],
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    try:
        var owned = AsgiBytes.copy_from_bytes(
            env.asgi_payload_allocator(), bytes
        )
        return _send_owned_reply(c, status, content_type_json, owned^)
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, on_mem)


def _after_cpu_compute(
    cap: Int, var checksum: Int32, mut env: GatewayEnv
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    try:
        var c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), on_mem
        )
        var buf = _StackBufWriter()
        buf.write("cpu=", Int(checksum))
        return _reply_with_owned_bytes(
            c, env, UInt16(200), False, buf.as_span()
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, on_mem)


def _after_sleep(
    cap: Int, var ignored: NoneType, mut env: GatewayEnv
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    try:
        var c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), on_mem
        )
        guard case .some(conn) = env.asgi_connection() else:
            return Effect[NoneType, AsgiError, GatewayEnv].succeed[on_mem](
                NoneType(), c.memory()
            )
        return (
            HttpResponseHandle.begin(conn)
            .complete_static[200, "text/plain", AsgiError, GatewayEnv](
                c, id_err, "slept"
            )
            .map_with_storage[Int, NoneType, drop_http_done](c, 0)
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, on_mem)


def _defect_handler(cap: Int, mut env: GatewayEnv) -> Exit[NoneType, AsgiError]:
    return Exit[NoneType, AsgiError].failure(
        FailureReason[AsgiError].defected(Defect(500, "gateway test defect"))
    )


def gateway_dispatch(
    cap: Int, var ignored: NoneType, mut env: GatewayEnv
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    """Universal `Effect[NoneType, AsgiError, GatewayEnv]` handler for Lifespan, WebSocket, and async HTTP.
    """
    var c: EffectConstruction[AsgiError, GatewayEnv]
    try:
        c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), on_mem
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, on_mem)
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[NoneType, AsgiError, GatewayEnv].succeed[on_mem](
            NoneType(), c.memory()
        )
    var scope = conn.scope()

    if scope.is_lifespan():
        return handle_lifespan(c)

    if scope.is_websocket():
        if scope.path_equals("/ws-deny"):
            return asgi_deny_ws[AsgiError, GatewayEnv, on_mem](
                c, id_err, UInt16(1008), "denied"
            )
        var ws_hdr = HeaderBuf[1]()
        _ = ws_hdr.push_static["x-ws-mode", "echo"]()
        return asgi_echo_ws[AsgiError, GatewayEnv, on_mem, 1](
            c, id_err, "chat.v1", ws_hdr
        )

    _ = (
        env.state_slot()
        ._unsafe_mut_pointer()[]
        .requests_served.fetch_add[ordering=Ordering.relaxed](1)
    )
    var route_id = StaticRouteTable[11, GATEWAY_ROUTES].dispatch(scope)

    if route_id == 1:
        return (
            HttpResponseHandle.begin(conn)
            .complete_static[200, "text/plain", AsgiError, GatewayEnv](
                c, id_err, "ok"
            )
            .map_with_storage[Int, NoneType, drop_http_done](c, 0)
        )

    if route_id == 2:
        var hdr = HeaderBuf[1]()
        _ = hdr.push_static["content-type", "application/octet-stream"]()
        return asgi_echo_http[AsgiError, GatewayEnv, on_mem, 1, 1](
            c, id_err, UInt16(200), hdr
        )

    if route_id == 3:
        var hdr = HeaderBuf[2]()
        _ = hdr.push_static["content-type", "application/octet-stream"]()
        _ = hdr.push_static["trailer", "x-asgi-trailer"]()
        var tr = HeaderBuf[1]()
        _ = tr.push_static["x-asgi-trailer", "verified"]()
        return asgi_echo_http[AsgiError, GatewayEnv, on_mem, 2, 1](
            c, id_err, UInt16(200), hdr, True, tr
        )

    if route_id == 4:
        return _reply_with_owned_bytes(
            c,
            env,
            UInt16(200),
            False,
            StaticString("owned-from-AsgiPayloadSegment").as_bytes(),
        )

    if route_id == 5:
        return asgi_tokio_blocking[AsgiError, GatewayEnv](
            c, id_err, c_size_t(0), _cpu_compute_work
        ).flat_map_with_storage[Int, NoneType, _after_cpu_compute](c, 0)

    if route_id == 6:
        return asgi_tokio_sleep[AsgiError, GatewayEnv](
            c, id_err, UInt64(25)
        ).flat_map_with_storage[Int, NoneType, _after_sleep](c, 0)

    if route_id == 7:
        return Effect[NoneType, AsgiError, GatewayEnv].fail[on_mem](
            AsgiError.invalid(), c.memory()
        )

    if route_id == 8:
        return Effect[NoneType, AsgiError, GatewayEnv].leaf_reason_with_storage[
            Int, _defect_handler
        ](c, 0)

    if route_id == 9:
        try:
            var owned = _build_ext_owned_bytes(
                scope, env.asgi_payload_allocator()
            )
            return _send_owned_reply(c, UInt16(200), False, owned^)
        except err:
            return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, on_mem)

    if route_id == 10:
        try:
            var buf = _format_memory_json_buf(env.services.value())
            return _reply_with_owned_bytes(
                c, env, UInt16(200), True, buf.as_span()
            )
        except:
            return Effect[NoneType, AsgiError, GatewayEnv].fail[on_mem](
                AsgiError.invalid(), c.memory()
            )

    return (
        HttpResponseHandle.begin(conn)
        .complete_static[404, "text/plain", AsgiError, GatewayEnv](
            c, id_err, "not found"
        )
        .map_with_storage[Int, NoneType, drop_http_done](c, 0)
    )
