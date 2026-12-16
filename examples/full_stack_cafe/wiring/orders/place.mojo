"""Customer coffee order placement view (`POST /orders`) with CSRF, rate limiting, and server pricing."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect.encoding.owned import EncodingBytes
from effect_sql import SqlError
from mer import MerError, MerRequest, MerResponse
from ...database import (
    on_sql_mem,
    place_coffee_order,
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
            return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
                on_mer_cafe_mem
            ](mer_http_err(UInt16(400), v_err), c.memory())
        return (
            place_coffee_order(env.sql_client(), sql_c, uname, slug, custom)
            .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](
                c, 0
            )
            .flat_map_once_with_storage[
                StaticString, MerResponse, after_order_tx_outcome
            ](c, "placed")
        )
    except werr:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_web(werr)), c.memory())


def place_order_view(
    mut req: MerRequest[CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `POST /orders`."""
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
        _PlaceBodyCap, MerResponse, _handle_place_body
    ](c, _PlaceBodyCap(sg.username.copy(), media))
    return enforce_cafe_rate_limit(
        req, String("order:") + sg.username, body_eff^
    )
