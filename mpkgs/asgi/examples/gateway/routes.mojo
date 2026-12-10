"""Compile-time StaticRouteTable, 1-FFI fast_sync replies, and full Effect HTTP/WS handlers."""

from std.collections import Array
from std.ffi import c_size_t
from effect import (
    Defect,
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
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


def _cpu_compute_work(ctx: c_size_t) abi("C") -> Int32:
    """Deterministic CPU compute workload executed off the event loop."""
    var acc: UInt64 = 1469598103934665603
    for i in range(250_000):
        acc = (acc ^ UInt64(i)) * UInt64(1099511628211)
    return Int32(acc & UInt64(0x7FFFFFFF))


def _format_memory_json(ref svc: GatewayServices) raises -> String:
    var rep = svc.rt.memory_report()
    var drv_u = svc.driver_mem.usage()
    var pay_u = svc.payload_mem.usage()
    var cln_u = svc.cleanup_mem.usage()
    return (
        String('{"rust_committed":')
        + String(rep.committed_bytes)
        + String(',"rust_bridge_active":')
        + String(rep.bridge.active_bytes)
        + String(',"rust_bodies_active":')
        + String(rep.bodies.active_bytes)
        + String(',"mojo_driver_active":')
        + String(drv_u.active)
        + String(',"mojo_payload_active":')
        + String(pay_u.active)
        + String(',"mojo_cleanup_active":')
        + String(cln_u.active)
        + String(',"requests_served":')
        + String(Int(svc.state.value().requests_served.load()))
        + String("}")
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
        _ = svc.state._unsafe_mut_pointer()[].requests_served.fetch_add(1)
        return AsgiQuickReply.write_static[200, "text/plain"](reply, "ok")

    if route_id == 4:
        _ = svc.state._unsafe_mut_pointer()[].requests_served.fetch_add(1)
        try:
            var msg = String("owned-from-AsgiPayloadSegment")
            var owned = AsgiBytes.copy_from_bytes(
                svc.payload_alloc, msg.as_bytes()
            )
            return AsgiQuickReply.write_bytes[200, "text/plain"](reply, owned^)
        except:
            return ASGI_PENDING

    if route_id == 9:
        _ = svc.state._unsafe_mut_pointer()[].requests_served.fetch_add(1)
        var tag = String("none")
        if case .some(ext) = scope.find_extension(UInt64(777)):
            tag = ext.data_string()
        try:
            var body_str = String("ext=") + tag
            var owned = AsgiBytes.copy_from_bytes(
                svc.payload_alloc, body_str.as_bytes()
            )
            return AsgiQuickReply.write_bytes[200, "text/plain"](reply, owned^)
        except:
            return ASGI_PENDING

    if route_id == 10:
        _ = svc.state._unsafe_mut_pointer()[].requests_served.fetch_add(1)
        try:
            var json = _format_memory_json(svc)
            var owned = AsgiBytes.copy_from_bytes(
                svc.payload_alloc, json.as_bytes()
            )
            return AsgiQuickReply.write_bytes[200, "application/json"](
                reply, owned^
            )
        except:
            return ASGI_PENDING

    if route_id == -1:
        _ = svc.state._unsafe_mut_pointer()[].requests_served.fetch_add(1)
        return AsgiQuickReply.write_static[404, "text/plain"](reply, "not found")

    return ASGI_PENDING


def _reply_with_owned_string(
    c: EffectConstruction[AsgiError, GatewayEnv],
    mut env: GatewayEnv,
    status: UInt16,
    content_type_json: Bool,
    text: String,
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    try:
        var bytes = text.as_bytes()
        var owned = AsgiBytes.copy_from_bytes(
            env.asgi_payload_allocator(), bytes
        )
        var hdr = HeaderBuf()
        if content_type_json:
            _ = hdr.push_static["content-type", "application/json"]()
        else:
            _ = hdr.push_static["content-type", "text/plain"]()
        return asgi_send_http_complete[AsgiError, GatewayEnv](
            c, id_err, status, hdr, owned^
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, on_mem)


def _after_cpu_compute(
    cap: Int, var checksum: Int32, mut env: GatewayEnv
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    try:
        var c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), on_mem
        )
        var msg = String("cpu=") + String(Int(checksum))
        return _reply_with_owned_string(c, env, UInt16(200), False, msg)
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
        var ws_hdr = HeaderBuf()
        _ = ws_hdr.push_static["x-ws-mode", "echo"]()
        return asgi_echo_ws[AsgiError, GatewayEnv, on_mem](
            c, id_err, "chat.v1", ws_hdr
        )

    _ = env.state_slot()._unsafe_mut_pointer()[].requests_served.fetch_add(1)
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
        var hdr = HeaderBuf()
        _ = hdr.push_static["content-type", "application/octet-stream"]()
        return asgi_echo_http[AsgiError, GatewayEnv, on_mem](
            c, id_err, UInt16(200), hdr
        )

    if route_id == 3:
        var hdr = HeaderBuf()
        _ = hdr.push_static["content-type", "application/octet-stream"]()
        _ = hdr.push_static["trailer", "x-asgi-trailer"]()
        var tr = HeaderBuf()
        _ = tr.push_static["x-asgi-trailer", "verified"]()
        return asgi_echo_http[AsgiError, GatewayEnv, on_mem](
            c, id_err, UInt16(200), hdr, True, tr
        )

    if route_id == 4:
        return _reply_with_owned_string(
            c, env, UInt16(200), False, "owned-from-AsgiPayloadSegment"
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
        var tag = String("none")
        if case .some(ext) = scope.find_extension(UInt64(777)):
            tag = ext.data_string()
        return _reply_with_owned_string(
            c, env, UInt16(200), False, String("ext=") + tag
        )

    if route_id == 10:
        try:
            var json = _format_memory_json(env.services.value())
            return _reply_with_owned_string(c, env, UInt16(200), True, json)
        except err:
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
