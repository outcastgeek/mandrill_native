"""Localized Coffeehouse Menu view (`GET`/`HEAD /{lang}/menu`) composing SQL + `ReadThrough`/`DependentReadThrough`."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import SqlError, SqlRowSet
from mer import (
    HttpError,
    MerError,
    MerRequest,
    MerResponse,
    validate_matchdict_locale,
)
from ...database import MenuItem, decode_menu_items, list_menu_items, on_sql_mem
from ...env import CafeEnv
from ...i18n import CafeI18n
from ..errors import CafeError, on_mer_cafe_mem, sql_err_to_mer
from ..http import run_with_env
from .cache_loaders import (
    load_orders_summary_effect,
    load_roast_batch_effect,
    request_origin,
)
from .menu_render import MenuCacheCap, render_menu_with_caches


@fieldwise_init
struct _MenuReqCap(Movable, UnsafeAuditedCapture):
    var lang: StaticString
    var origin: String
    var current_path: String

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[StaticString, String, String]:
        return (self.lang, self.origin^, self.current_path^)


@fieldwise_init
struct _MenuItemsCap(Movable, UnsafeAuditedCapture):
    var items: List[MenuItem]
    var lang: StaticString
    var origin: String
    var current_path: String

    @staticmethod
    def audit_capture():
        pass

    def into_parts(
        deinit self,
    ) -> Tuple[List[MenuItem], StaticString, String, String]:
        return (self.items^, self.lang, self.origin^, self.current_path^)


def _after_menu_roast(
    var cap: _MenuItemsCap, var roast_batch: String, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var items, req_lang, req_origin, req_path = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return load_orders_summary_effect(c, env).flat_map_once_with_storage[
        MenuCacheCap, MerResponse, render_menu_with_caches
    ](c, MenuCacheCap(items^, roast_batch^, req_lang, req_origin^, req_path^))


def _after_menu_rows(
    var cap: _MenuReqCap, var rows: SqlRowSet, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var req_lang, req_origin, req_path = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var items: List[MenuItem]
    try:
        items = decode_menu_items(rows)
        _ = rows^
    except sql_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_sql(sql_err)), c.memory())
    return load_roast_batch_effect(c, env).flat_map_once_with_storage[
        _MenuItemsCap, MerResponse, _after_menu_roast
    ](c, _MenuItemsCap(items^, req_lang, req_origin^, req_path^))


def _start_menu(
    var cap: _MenuReqCap, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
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
        _ = cap^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return (
        list_menu_items(env.sql_client(), sql_c)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[_MenuReqCap, MerResponse, _after_menu_rows](
            c, cap^
        )
    )


def menu_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `GET /{lang}/menu` and `HEAD /{lang}/menu` (Tier-2 cache miss path).
    """
    var lang_opt = validate_matchdict_locale[CafeI18n](req)
    guard case .some(canonical_lang) = lang_opt else:
        return req.http_error[MerResponse, CafeError, CafeEnv](
            HttpError.not_found(String("Unsupported locale"))
        )
    var req_origin = request_origin(req)
    var current_path = req.path()
    return run_with_env[_MenuReqCap, _start_menu](
        req, _MenuReqCap(canonical_lang, req_origin^, current_path^)
    )
