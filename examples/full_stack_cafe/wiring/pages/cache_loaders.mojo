"""Real `ReadThrough` (singleflight) & `DependentReadThrough` (order-invalidated) SQL cache loaders."""

from std.collections.string import StringSpan
from effect import Effect, EffectConstruction
from asgi import AsgiBytes, AsgiScope
from effect_sql import SqlError, SqlRowSet
from effect_server_web import (
    OutputHeader,
    OutputPartition,
    WebError,
    read_through_load_effect,
)
from mer import MerError, MerRequest, param, resolve_url_origin
from ...database import (
    count_pickup_orders,
    on_sql_mem,
    query_featured_menu_item,
)
from ...env import CafeEnv
from ...routes import CAFE_ROUTES
from ..errors import (
    CafeError,
    clock_ms,
    on_mer_cafe_mem,
    on_web_mem,
    sql_err_to_mer,
    web_err_to_mer_cap,
)


def request_origin(req: MerRequest[CafeEnv]) -> String:
    """Derive `scheme://host[:port][root_path]` for SEO canonical & `hreflang` `<link>` tags.
    """
    var host = req.host()
    if host.byte_length() == 0:
        return String("")
    var root_path = String("")
    if case .some(sc) = req.scope():
        root_path = sc.root_path_string()
    return resolve_url_origin(req.scheme(), host, root_path)


def _sql_err_to_web(cap: Int, var err: SqlError) -> WebError:
    _ = cap
    if err.is_memory():
        return WebError.memory_code_error(
            err.memory_code, String("SQL cache loader memory error")
        )
    return WebError.sql_failed(String("SQL cache loader query failed"))


def _format_roast_batch(cap: Int, var rows: SqlRowSet) -> String:
    _ = cap
    var featured = String("House Blend")
    if rows.len() > 0:
        try:
            featured = String(rows.row(0).get_text(0))
        except sql_err:
            _ = sql_err
    _ = rows^
    return String("Roast 2026 · Featured: ") + featured


def _roast_batch_loader(
    key: StringSpan,
    web_c: EffectConstruction[WebError, CafeEnv],
    mut env: CafeEnv,
) -> Effect[String, WebError, CafeEnv]:
    _ = key
    var sql_c: EffectConstruction[SqlError, CafeEnv]
    try:
        sql_c = EffectConstruction[SqlError, CafeEnv](
            env.memory().try_clone(), on_sql_mem
        )
    except mem_err:
        return Effect[String, WebError, CafeEnv].refused(mem_err^, on_web_mem)
    return (
        query_featured_menu_item(env.sql_client(), sql_c)
        .map_error_with_storage[Int, WebError, _sql_err_to_web](web_c, 0)
        .map_with_storage[Int, String, _format_roast_batch](web_c, 0)
    )


def load_roast_batch_effect(
    c: EffectConstruction[MerError[CafeError], CafeEnv], mut env: CafeEnv
) -> Effect[String, MerError[CafeError], CafeEnv]:
    """Load seasonal roast summary through singleflight `ReadThrough` (`read_through_load_effect`).
    """
    var web_c: EffectConstruction[WebError, CafeEnv]
    try:
        web_c = EffectConstruction[WebError, CafeEnv](
            env.memory().try_clone(), on_web_mem
        )
    except mem_err:
        return Effect[String, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    try:
        return read_through_load_effect[CafeEnv, _roast_batch_loader](
            web_c, env.app_state().read_through, String("cafe:roast_batch")
        ).map_error_with_storage[Int, MerError[CafeError], web_err_to_mer_cap](
            c, 0
        )
    except web_err:
        return Effect[String, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_web(web_err)), env.memory())


def _store_orders_summary(
    var dep_ep: UInt64, var order_count: Int64, mut env: CafeEnv
) -> Effect[String, MerError[CafeError], CafeEnv]:
    var summary = String(order_count) + " orders poured"
    var now_ms = clock_ms(env.clock())
    var deps = List[String](capacity=1)
    deps.append(String("dep:orders"))
    try:
        _ = env.app_state().dep_cache.put_with_dependencies(
            StringSpan("cafe:orders_summary"),
            StringSpan(summary),
            deps^,
            now_ms,
            dep_ep,
        )
    except werr:
        return Effect[String, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_web(werr)), env.memory())
    return Effect[String, MerError[CafeError], CafeEnv].succeed_once[
        on_mer_cafe_mem
    ](summary^, env.memory())


def load_orders_summary_effect(
    c: EffectConstruction[MerError[CafeError], CafeEnv], mut env: CafeEnv
) -> Effect[String, MerError[CafeError], CafeEnv]:
    """Read `DependentReadThrough` (`dep:orders`) or reload count from SQL on miss/invalidation.
    """
    var now_ms = clock_ms(env.clock())
    var hit = env.app_state().dep_cache.get(
        StringSpan("cafe:orders_summary"), now_ms
    )
    if case .some(cached) = hit:
        return Effect[String, MerError[CafeError], CafeEnv].succeed_once[
            on_mer_cafe_mem
        ](cached.copy(), env.memory())
    var dep_ep = env.app_state().dep_cache.current_epoch()
    var sql_c: EffectConstruction[SqlError, CafeEnv]
    try:
        sql_c = EffectConstruction[SqlError, CafeEnv](
            env.memory().try_clone(), on_sql_mem
        )
    except mem_err:
        return Effect[String, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    return (
        count_pickup_orders(env.sql_client(), sql_c)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[UInt64, String, _store_orders_summary](
            c, dep_ep
        )
    )


def store_menu_in_output_cache(
    mut env: CafeEnv, scope: AsgiScope, lang_out: String, body: AsgiBytes
) raises WebError:
    """Store rendered non-nonced `/{lang}/menu` HTML and lowercase headers in `OutputCache`.
    """
    var req_hdrs = List[OutputHeader]()
    for i in range(scope.header_count()):
        if case .some(h) = scope.header_at(i):
            req_hdrs.append(OutputHeader(h.name_string(), h.value_string()))
    var resp_hdrs = List[OutputHeader]()
    resp_hdrs.append(OutputHeader(String("vary"), String("Accept-Language")))
    resp_hdrs.append(OutputHeader(String("content-language"), lang_out.copy()))
    var menu_path = CAFE_ROUTES.path["menu"](param["lang"](lang_out))
    _ = env.output_cache().store(
        gate_allowed=env.app_state().maintenance.traffic_ready(),
        method=StringSpan("GET"),
        request_headers=req_hdrs,
        authenticated=False,
        partition=OutputPartition(String("menu")),
        path=StringSpan(menu_path),
        query=None,
        status=200,
        content_type=StringSpan("text/html; charset=utf-8"),
        response_headers=resp_hdrs,
        body=body.as_span(),
        now_ms=clock_ms(env.clock()),
    )
