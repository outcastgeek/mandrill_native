"""CSRF-protected pickup order collection view (`POST /pickup/collect`) running inside `mer_tm` `dbsession`."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect.encoding.owned import EncodingBytes
from effect_sql import SqlError
from mer import MerDbSession, MerError, MerRequest, MerResponse
from ...database import (
    build_insert_pickup_order_stmt,
    build_last_insert_rowid_stmt,
    collect_existing_order_in_session,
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


def _fetch_last_rowid_in_session(
    var dbsess: MerDbSession, var affected: UInt64, mut env: CafeEnv
) -> Effect[Int64, SqlError, CafeEnv]:
    _ = affected
    var sql_c: EffectConstruction[SqlError, CafeEnv]
    try:
        sql_c = EffectConstruction[SqlError, CafeEnv](
            env.memory().try_clone(), on_sql_mem
        )
    except err:
        return Effect[Int64, SqlError, CafeEnv].refused(err^, on_sql_mem)
    return dbsess.scalar_i64(sql_c, build_last_insert_rowid_stmt())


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
    var dbsess: MerDbSession
    try:
        dbsess = env.dbsession().copy()
    except tm_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].config(tm_err.detail_message()), c.memory())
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
        env.doom_dbsession()
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_web(werr)), c.memory())
    if order_id > Int64(0):
        return (
            collect_existing_order_in_session(dbsess, sql_c, order_id, uname)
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
    var insert_stmt = build_insert_pickup_order_stmt(
        uname, item, String("collected"), note
    )
    return (
        dbsess.execute(sql_c, insert_stmt^)
        .flat_map_once_with_storage[
            MerDbSession, Int64, _fetch_last_rowid_in_session
        ](sql_c, dbsess^)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            CollectResultCap, MerResponse, after_collect_commit
        ](c, CollectResultCap(Int64(0), uname^, item^, note^))
    )


def pickup_collect_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `POST /pickup/collect` (permission `"orders.collect"` + CSRF enforced by derivers)."""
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
        _CollectBodyCap, MerResponse, _handle_collect_body
    ](c, _CollectBodyCap(uname.copy(), media))
    return enforce_cafe_rate_limit(req, String("collect:") + uname, body_eff^)
