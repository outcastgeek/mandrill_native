"""Authenticated order listing view (`GET /orders` for customer orders or `?scope=barista` for operators)."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import SqlError, SqlRowSet
from mer import MerError, MerRequest, MerResponse
from ...database import (
    decode_pickup_orders,
    list_active_orders_for_barista,
    list_pickup_orders_for_user,
    on_sql_mem,
)
from ...env import CafeEnv
from ...schemas import OrderListResponse
from ..errors import CafeError, mer_http_err, on_mer_cafe_mem, sql_err_to_mer
from ..http import render_json_dto_response, run_with_env


@fieldwise_init
struct _ListOrdersCap(Movable, UnsafeAuditedCapture):
    var username: String
    var wants_barista: Bool

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[String, Bool]:
        return (self.username^, self.wants_barista)


def _send_orders_from_rows(
    var cap: Int, var rows: SqlRowSet, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = cap
    try:
        var orders = decode_pickup_orders(rows)
        _ = rows^
        return render_json_dto_response(
            OrderListResponse(orders^), env, UInt16(200)
        )
    except sql_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_sql(sql_err)), env.memory())


def _start_list_orders(
    var cap: _ListOrdersCap, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var username, wants_barista = cap^.into_parts()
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
    if wants_barista:
        return (
            list_active_orders_for_barista(env.sql_client(), sql_c)
            .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](
                c, 0
            )
            .flat_map_once_with_storage[
                Int, MerResponse, _send_orders_from_rows
            ](c, 0)
        )
    return (
        list_pickup_orders_for_user(env.sql_client(), sql_c, username)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[Int, MerResponse, _send_orders_from_rows](
            c, 0
        )
    )


def list_orders_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `GET /orders`."""
    guard case .some(var uname) = req.authenticated_userid() else:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(401), "unauthorized")
        )
    var wants_barista = "scope=barista" in req.query_string()
    if wants_barista:
        if not req.has_permission(String("dashboard.view")).is_allowed():
            return req.fail[MerResponse, CafeError, CafeEnv](
                mer_http_err(UInt16(403), "operator_required")
            )
    return run_with_env[_ListOrdersCap, _start_list_orders](
        req, _ListOrdersCap(uname^, wants_barista)
    )
