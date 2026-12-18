"""Customer order cancellation view (`POST /orders/cancel`) running inside `mer_tm` `dbsession`."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect.encoding.owned import EncodingBytes
from effect_sql import SqlError
from mer import MerDbSession, MerError, MerRequest, MerResponse
from ...database import cancel_customer_order_in_session, on_sql_mem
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
struct _CancelBodyCap(Movable, UnsafeAuditedCapture):
    var username: String
    var media: UInt8

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[String, UInt8]:
        return (self.username^, self.media)


def _handle_cancel_body(
    var cap: _CancelBodyCap, var body: EncodingBytes, mut env: CafeEnv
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
    var dbsess: MerDbSession
    try:
        dbsess = env.dbsession().copy()
    except tm_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].config(tm_err.detail_message()), c.memory())
    var order_id: Int64
    try:
        order_id = extract_order_id_field(
            body.as_slice(),
            media == BODY_MEDIA_JSON,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
        )
    except werr:
        env.doom_dbsession()
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_web(werr)), c.memory())
    return (
        cancel_customer_order_in_session(dbsess, sql_c, order_id, uname)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            StaticString, MerResponse, after_order_tx_outcome
        ](c, "cancelled")
    )


def cancel_order_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `POST /orders/cancel` (permission `"orders.cancel"` + CSRF enforced by derivers)."""
    guard case .some(scope) = req.scope() else:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(400), "invalid_request")
        )
    guard case .some(var uname) = req.authenticated_userid() else:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(401), "unauthorized")
        )
    var media = parse_body_media_type(scope)
    if media == BODY_MEDIA_UNSUPPORTED:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(415), "unsupported_media_type")
        )
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = req.effect_construction[CafeError, CafeEnv]()
    except mem_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    return read_cafe_body(req).flat_map_once_with_storage[
        _CancelBodyCap, MerResponse, _handle_cancel_body
    ](c, _CancelBodyCap(uname^, media))
