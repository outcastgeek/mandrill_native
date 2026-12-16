"""Operator Barista Queue advancement view (`POST /dashboard/orders/advance`: `placed -> preparing -> ready`)."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect.encoding.owned import EncodingBytes
from effect_sql import SqlError
from mer import MerError, MerRequest, MerResponse
from ...database import advance_barista_order, on_sql_mem
from ...env import CafeEnv
from ...schemas import extract_order_id_field
from ..errors import CafeError, mer_http_err, on_mer_cafe_mem, sql_err_to_mer
from ..http import (
    BODY_MEDIA_JSON,
    BODY_MEDIA_UNSUPPORTED,
    parse_body_media_type,
    read_cafe_body,
)
from .reply import after_order_tx_outcome


@fieldwise_init
struct _AdvanceBodyCap(Movable, UnsafeAuditedCapture):
    var operator_username: String
    var media: UInt8

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[String, UInt8]:
        return (self.operator_username^, self.media)


def _handle_advance_body(
    var cap: _AdvanceBodyCap, var body: EncodingBytes, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var op_name, media = cap^.into_parts()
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
    try:
        order_id = extract_order_id_field(
            body.as_slice(),
            media == BODY_MEDIA_JSON,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
        )
    except werr:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_web(werr)), c.memory())
    return (
        advance_barista_order(env.sql_client(), sql_c, order_id, op_name)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            StaticString, MerResponse, after_order_tx_outcome
        ](c, "advanced")
    )


def advance_order_view(
    mut req: MerRequest[CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `POST /dashboard/orders/advance`."""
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
    var is_op = sg.authenticated and (
        sg.has_role("operator") or sg.has_role("OPERATOR")
    )
    if not is_op:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(403), "operator_required")
        )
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
    return read_cafe_body(req).flat_map_once_with_storage[
        _AdvanceBodyCap, MerResponse, _handle_advance_body
    ](c, _AdvanceBodyCap(sg.username.copy(), media))
