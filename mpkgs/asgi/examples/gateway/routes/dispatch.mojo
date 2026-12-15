"""Universal `Effect[NoneType, AsgiError, GatewayEnv]` ASGI router for Gateway."""

from std.atomic import Ordering
from std.ffi import c_size_t
from effect import Effect, EffectConstruction
from asgi import (
    AsgiError,
    HeaderBuf,
    HttpResponseHandle,
    StaticRouteTable,
    asgi_deny_ws,
    asgi_echo_http,
    asgi_echo_ws,
    asgi_tokio_blocking,
    asgi_tokio_sleep,
)
from ..env import GatewayEnv
from ..lifespan import handle_lifespan
from ..policy import drop_http_done, id_err, on_mem
from .formatters import build_ext_owned_bytes, format_memory_json_buf
from .handlers import (
    after_cpu_compute,
    after_sleep,
    cpu_compute_work,
    defect_handler,
    reply_with_owned_bytes,
    send_owned_reply,
)
from .table import GATEWAY_ROUTES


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
        return reply_with_owned_bytes(
            c,
            env,
            UInt16(200),
            False,
            StaticString("owned-from-AsgiPayloadSegment").as_bytes(),
        )

    if route_id == 5:
        return asgi_tokio_blocking[AsgiError, GatewayEnv](
            c, id_err, c_size_t(0), cpu_compute_work
        ).flat_map_with_storage[Int, NoneType, after_cpu_compute](c, 0)

    if route_id == 6:
        return asgi_tokio_sleep[AsgiError, GatewayEnv](
            c, id_err, UInt64(25)
        ).flat_map_with_storage[Int, NoneType, after_sleep](c, 0)

    if route_id == 7:
        return Effect[NoneType, AsgiError, GatewayEnv].fail[on_mem](
            AsgiError.invalid(), c.memory()
        )

    if route_id == 8:
        return Effect[NoneType, AsgiError, GatewayEnv].leaf_reason_with_storage[
            Int, defect_handler
        ](c, 0)

    if route_id == 9:
        try:
            var owned = build_ext_owned_bytes(
                scope, env.asgi_payload_allocator()
            )
            return send_owned_reply(c, UInt16(200), False, owned^)
        except err:
            return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, on_mem)

    if route_id == 10:
        try:
            var out = format_memory_json_buf(env.services.value())
            return reply_with_owned_bytes(
                c, env, UInt16(200), True, out.as_slice()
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
