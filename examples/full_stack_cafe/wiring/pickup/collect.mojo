"""CSRF-protected pickup order collection view (`POST /pickup/collect`) supporting `order_id` or direct collect."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect.encoding.owned import EncodingBytes
from effect_sql import SqlError
from mer import MerError, MerRequest, MerResponse
from ...database import (
    collect_existing_order,
    collect_pickup_order,
    on_sql_mem,
)
from ...env import CafeEnv
from ...schemas import extract_collect_input
from ..errors import CafeError, mer_http_err, on_mer_cafe_mem, sql_err_to_mer
from ..http import (
    BODY_MEDIA_JSON,
    BODY_MEDIA_UNSUPPORTED,
    enforce_cafe_rate_limit,
    parse_body_media_type,
    read_cafe_body,
)
from ..orders import after_order_tx_outcome
from .collect_reply import CollectResultCap, after_collect_commit


@fieldwise_init
struct _CollectBodyCap(Movable, UnsafeAuditedCapture):
    var username: String
    var media: UInt8

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[String, UInt8]:
        return (self.username^, self.media)


def _handle_collect_body(
    var cap: _CollectBodyCap, var body: EncodingBytes, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var uname, media = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var sql_c: EffectConstruction[SqlError, CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
        sql_c = EffectConstruction[SqlError, CafeEnv](
            env.memory().try_clone(), on_sql_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var order_id: Int64
    var item: String
    var note: String
    try:
        var inp = extract_collect_input(
            body.as_slice(),
            media == BODY_MEDIA_JSON,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
        )
        order_id, item, note = inp^.into_parts()
    except werr:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_web(werr)), c.memory())
    if order_id > Int64(0):
        return (
            collect_existing_order(env.sql_client(), sql_c, order_id, uname)
            .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](
                c, 0
            )
            .flat_map_once_with_storage[
                StaticString, MerResponse, after_order_tx_outcome
            ](c, "collected")
        )
    if item.byte_length() == 0:
        item = String("oat-cortado")
    if note.byte_length() == 0:
        note = String("collected at bar")
    return (
        collect_pickup_order(env.sql_client(), sql_c, uname, item, note)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            CollectResultCap, MerResponse, after_collect_commit
        ](c, CollectResultCap(Int64(0), uname^, item^, note^))
    )


def pickup_collect_view(
    mut req: MerRequest[CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `POST /pickup/collect`."""
    guard case .some(scope) = req.scope() else:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(400), "invalid_request")
        )
    var grant_opt = req.identity_grant()
    if not grant_opt:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(401), "unauthorized")
        )
    var sg = grant_opt.take()
    if not sg.csrf_verified:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(403), "csrf_required")
        )
    var media = parse_body_media_type(scope)
    if media == BODY_MEDIA_UNSUPPORTED:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(415), "unsupported_media_type")
        )
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = req.effect_construction[CafeError]()
    except mem_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    var body_eff = read_cafe_body(req).flat_map_once_with_storage[
        _CollectBodyCap, MerResponse, _handle_collect_body
    ](c, _CollectBodyCap(sg.username.copy(), media))
    return enforce_cafe_rate_limit(
        req, String("collect:") + sg.username, body_eff^
    )
