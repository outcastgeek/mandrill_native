"""Customer coffee order placement view (`POST /orders`) running inside `mer_tm` `dbsession`."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect.encoding.owned import EncodingBytes
from effect_sql import SqlError
from mer import MerDbSession, MerError, MerRequest, MerResponse
from ...database import (
    on_sql_mem,
    place_coffee_order_in_session,
    validate_order_customization,
)
from ...env import CafeEnv
from ...schemas import extract_place_order_input
from ..errors import CafeError, mer_http_err, on_mer_cafe_mem, sql_err_to_mer
from ..http import (
    BODY_MEDIA_JSON,
    BODY_MEDIA_UNSUPPORTED,
    enforce_cafe_rate_limit,
    parse_body_media_type,
    read_cafe_body,
)
from .reply import after_order_tx_outcome


@fieldwise_init
struct _PlaceBodyCap(Movable, UnsafeAuditedCapture):
    var username: String
    var media: UInt8

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[String, UInt8]:
        return (self.username^, self.media)


def _handle_place_body(
    var cap: _PlaceBodyCap, var body: EncodingBytes, mut env: CafeEnv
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
    try:
        var inp = extract_place_order_input(
            body.as_slice(),
            media == BODY_MEDIA_JSON,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
        )
        var slug, custom = inp^.into_parts()
        var v_err = validate_order_customization(slug, custom)
        if len(v_err.as_bytes()) > 0:
            env.doom_dbsession()
            return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
                on_mer_cafe_mem
            ](mer_http_err(UInt16(400), v_err), c.memory())
        return (
            place_coffee_order_in_session(dbsess, sql_c, uname, slug, custom)
            .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](
                c, 0
            )
            .flat_map_once_with_storage[
                StaticString, MerResponse, after_order_tx_outcome
            ](c, "placed")
        )
    except werr:
        env.doom_dbsession()
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_web(werr)), c.memory())


def place_order_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `POST /orders` (permission `"orders.place"` + CSRF enforced by derivers)."""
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
    var body_eff = read_cafe_body(req).flat_map_once_with_storage[
        _PlaceBodyCap, MerResponse, _handle_place_body
    ](c, _PlaceBodyCap(uname.copy(), media))
    return enforce_cafe_rate_limit(req, String("order:") + uname, body_eff^)
