"""Async HTTP reply, blocking CPU compute, sleep, and defect handlers for Gateway."""

from std.ffi import c_size_t
from effect import Defect, Effect, EffectConstruction, Exit, FailureReason
from effect.encoding.owned import EncodingBytes
from asgi import (
    AsgiBytes,
    AsgiError,
    HeaderBuf,
    HttpResponseHandle,
    asgi_send_http_complete,
)
from ..env import GatewayEnv
from ..policy import drop_http_done, id_err, on_mem


def cpu_compute_work(ctx: c_size_t) abi("C") -> Int32:
    """Deterministic CPU compute workload executed off the event loop."""
    var acc: UInt64 = 1469598103934665603
    for i in range(250_000):
        acc = (acc ^ UInt64(i)) * UInt64(1099511628211)
    return Int32(acc & UInt64(0x7FFFFFFF))


def send_owned_reply(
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


def reply_with_owned_bytes(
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
        return send_owned_reply(c, status, content_type_json, owned^)
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, on_mem)


def after_cpu_compute(
    cap: Int, var checksum: Int32, mut env: GatewayEnv
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    try:
        var c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), on_mem
        )
        var buf = EncodingBytes(env.payload_memory())
        buf.write("cpu=", Int(checksum))
        buf.check_write()
        return reply_with_owned_bytes(
            c, env, UInt16(200), False, buf.as_slice()
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, on_mem)


def after_sleep(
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


def defect_handler(cap: Int, mut env: GatewayEnv) -> Exit[NoneType, AsgiError]:
    return Exit[NoneType, AsgiError].failure(
        FailureReason[AsgiError].defected(Defect(500, "gateway test defect"))
    )
