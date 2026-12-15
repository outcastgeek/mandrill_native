"""Tier-1 1-FFI, 0-spinlock synchronous fast path for the ASGI 3.0 Gateway example."""

from std.atomic import Ordering
from effect import SharedSlot
from asgi import (
    ASGI_PENDING,
    AsgiBytes,
    AsgiQuickReply,
    AsgiScope,
    CAsgiQuickReply,
    StaticRouteTable,
)
from ..env import GatewayServices
from .formatters import build_ext_owned_bytes, format_memory_json_buf
from .table import GATEWAY_ROUTES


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
            var owned = build_ext_owned_bytes(scope, svc.payload_alloc)
            return AsgiQuickReply.write_bytes[200, "text/plain"](reply, owned^)
        except:
            return ASGI_PENDING

    if route_id == 10:
        _ = svc.state._unsafe_mut_pointer()[].requests_served.fetch_add[
            ordering=Ordering.relaxed
        ](1)
        try:
            var out = format_memory_json_buf(svc)
            var owned = AsgiBytes.copy_from_bytes(
                svc.payload_alloc, out.as_slice()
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
