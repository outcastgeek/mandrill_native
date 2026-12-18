"""Concurrent out-of-order DSD Suspense SSR view (`GET /{lang}/pickup/stream`) with bounded `SessionAdmission`."""

from effect import (
    Duration,
    Effect,
    EffectConstruction,
    PreparedValues,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiBytes, HttpPhase, HttpResponseHandle
from effect_sql import SqlError, SqlRowSet
from effect_server_identity import read_scope_identity_grant
from effect_html import HtmlError, thread
from effect_html.asgi import (
    SuspenseBoundary,
    SuspenseStreamPlan,
    make_suspense_boundary,
    make_suspense_boundary_with_timeout,
    render_html_bytes,
    stream_html_suspense,
)
from effect_server_web import SessionPermit, read_scope_web_nonce
from mer import (
    MerError,
    MerLocalizer,
    MerRequest,
    MerResponse,
    make_translator,
    resolve_url_origin,
    validate_matchdict_locale,
)
from ...database import (
    MenuItem,
    PickupOrder,
    count_open_barista_orders,
    decode_menu_items,
    decode_pickup_orders,
    list_menu_items,
    list_pickup_orders_for_user,
    on_sql_mem,
)
from ...env import CafeEnv
from ...i18n import CafeI18n
from ...pages import (
    CafeDocHead,
    CafeStreamBaristaSlotNode,
    CafeStreamOrdersSlotNode,
    CafeStreamSlotFallbackNode,
    CafeStreamSpecialsSlotNode,
    PickupStreamView,
    cafe_document,
    pickup_stream_js_src,
    stream_group,
)
from ...routes import CafeRouteCfg
from ...schemas import encode_page_bootstrap_json
from ..errors import (
    CafeError,
    html_err_to_mer,
    mer_http_err,
    on_mer_asgi_err,
    on_mer_cafe_mem,
)
from ..http import run_with_env


struct _StreamReqCap(Movable, UnsafeAuditedCapture):
    var canon_lang: StaticString
    var req_origin: String
    var current_path: String

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        canon_lang: StaticString,
        var req_origin: String,
        var current_path: String,
    ):
        self.canon_lang = canon_lang
        self.req_origin = req_origin^
        self.current_path = current_path^

    def into_parts(deinit self) -> Tuple[StaticString, String, String]:
        return (self.canon_lang, self.req_origin^, self.current_path^)


struct _OrdersSlotCtx(Movable, UnsafeAuditedCapture):
    var localizer: MerLocalizer

    @staticmethod
    def audit_capture():
        MerLocalizer.audit_capture()

    def __init__(out self, var localizer: MerLocalizer):
        self.localizer = localizer^


struct _LocaleSlotCtx(Movable, UnsafeAuditedCapture):
    var localizer: MerLocalizer

    @staticmethod
    def audit_capture():
        MerLocalizer.audit_capture()

    def __init__(out self, var localizer: MerLocalizer):
        self.localizer = localizer^


def _render_active_orders_ok(
    ctx: _OrdersSlotCtx,
    var rows: SqlRowSet,
    ref env: CafeEnv,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> AsgiBytes:
    _ = env
    var orders: List[PickupOrder]
    try:
        orders = decode_pickup_orders(rows)
    except sql_err:
        _ = sql_err
        orders = List[PickupOrder]()
    _ = rows^
    var tr = make_translator[CafeI18n, CafeRouteCfg](ctx.localizer)
    var node = CafeStreamOrdersSlotNode(tr, orders^)
    return render_html_bytes(node, alloc, max_bytes)


def _render_active_orders_fallback(
    ctx: _OrdersSlotCtx,
    var err: Optional[SqlError],
    timed_out: Bool,
    ref env: CafeEnv,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> AsgiBytes:
    _ = err^
    _ = timed_out
    _ = env
    var tr = make_translator[CafeI18n, CafeRouteCfg](ctx.localizer)
    var msg = (
        tr.str["stream_orders_heading"]()
        + String(" · ")
        + tr.str["stream_fallback_badge"]()
    )
    var node = CafeStreamSlotFallbackNode(tr, String("active-orders"), msg^)
    return render_html_bytes(node, alloc, max_bytes)


def _render_menu_specials_ok(
    ctx: _LocaleSlotCtx,
    var rows: SqlRowSet,
    ref env: CafeEnv,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> AsgiBytes:
    _ = env
    var items: List[MenuItem]
    try:
        items = decode_menu_items(rows)
    except sql_err:
        _ = sql_err
        items = List[MenuItem]()
    _ = rows^
    var tr = make_translator[CafeI18n, CafeRouteCfg](ctx.localizer)
    var node = CafeStreamSpecialsSlotNode(tr, items^)
    return render_html_bytes(node, alloc, max_bytes)


def _render_menu_specials_fallback(
    ctx: _LocaleSlotCtx,
    var err: Optional[SqlError],
    timed_out: Bool,
    ref env: CafeEnv,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> AsgiBytes:
    _ = err^
    _ = timed_out
    _ = env
    var tr = make_translator[CafeI18n, CafeRouteCfg](ctx.localizer)
    var msg = (
        tr.str["stream_specials_heading"]()
        + String(" · ")
        + tr.str["stream_fallback_badge"]()
    )
    var node = CafeStreamSlotFallbackNode(tr, String("menu-specials"), msg^)
    return render_html_bytes(node, alloc, max_bytes)


def _render_barista_queue_ok(
    ctx: _LocaleSlotCtx,
    var open_count: Int64,
    ref env: CafeEnv,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> AsgiBytes:
    _ = env
    var tr = make_translator[CafeI18n, CafeRouteCfg](ctx.localizer)
    var node = CafeStreamBaristaSlotNode(tr, open_count)
    return render_html_bytes(node, alloc, max_bytes)


def _render_barista_queue_fallback(
    ctx: _LocaleSlotCtx,
    var err: Optional[SqlError],
    timed_out: Bool,
    ref env: CafeEnv,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> AsgiBytes:
    _ = err^
    _ = timed_out
    _ = env
    var tr = make_translator[CafeI18n, CafeRouteCfg](ctx.localizer)
    var msg = (
        tr.str["stream_barista_heading"]()
        + String(" · ")
        + tr.str["stream_fallback_badge"]()
    )
    var node = CafeStreamSlotFallbackNode(tr, String("barista-queue"), msg^)
    return render_html_bytes(node, alloc, max_bytes)


def _release_stream_permit(
    var permit: SessionPermit,
    var done: HttpResponseHandle[HttpPhase.complete, False, True],
    mut env: CafeEnv,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    permit^.release()
    _ = done^
    return Effect[MerResponse, MerError[CafeError], CafeEnv].succeed_once[
        on_mer_cafe_mem
    ](MerResponse.already_committed(), env.memory())


def _start_pickup_stream(
    var cap: _StreamReqCap, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var canon_lang, req_origin, current_path = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(401), "unauthorized"), c.memory())
    var scope = conn.scope()
    var grant_opt = read_scope_identity_grant(scope)
    if not grant_opt:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(401), "unauthorized"), c.memory())
    var sg = grant_opt.take()
    var permit: SessionPermit
    try:
        permit = env.app_state().stream_admission.try_acquire()
    except web_err:
        _ = web_err^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(503), "stream_session_limit"), c.memory())
    var sql_c: EffectConstruction[SqlError, CafeEnv]
    try:
        sql_c = EffectConstruction[SqlError, CafeEnv](
            env.memory().try_clone(), on_sql_mem
        )
    except err:
        permit^.release()
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var localizer: MerLocalizer
    try:
        localizer = MerLocalizer.from_catalog(env.catalog(), String(canon_lang))
    except loc_err:
        _ = loc_err^
        permit^.release()
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(500), "pickup_stream_locale_failed"), c.memory())
    var tr = make_translator[CafeI18n, CafeRouteCfg](localizer)
    var lang_out = tr.lang()
    var title = tr.str["pickup_stream_title"]()
    var bootstrap_json: String
    try:
        bootstrap_json = encode_page_bootstrap_json(
            env.sql_control_memory(), "pickup_stream", lang_out, sg.username
        )
    except web_err:
        permit^.release()
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_web(web_err)), env.memory())
    var nonce = read_scope_web_nonce(scope).or_else(String(""))
    ref st = env.app_state().stats
    var head = CafeDocHead(
        lang_out^,
        title^,
        nonce^,
        bootstrap_json^,
        pickup_stream_js_src(),
        origin=req_origin^,
        current_path=current_path.copy(),
    )
    var page = thread(
        cafe_document(head^),
        stream_group(
            tr,
            current_path,
            "pickup_stream",
            st.memory_mb,
            st.metrics_port(),
        ),
        PickupStreamView(tr, sg.username.copy()),
    )
    var boundaries: PreparedValues[
        SuspenseBoundary[MerError[CafeError], CafeEnv]
    ]
    try:
        var orders_loc = localizer.try_clone()
        var specials_loc = localizer.try_clone()
        var barista_loc = localizer.try_clone()
        boundaries = PreparedValues[
            SuspenseBoundary[MerError[CafeError], CafeEnv]
        ](c.memory(), 3)
        boundaries.append(
            make_suspense_boundary[
                SqlRowSet,
                SqlError,
                _OrdersSlotCtx,
                MerError[CafeError],
                CafeEnv,
                _render_active_orders_ok,
                _render_active_orders_fallback,
                html_err_to_mer,
                on_mer_cafe_mem,
            ](
                c,
                list_pickup_orders_for_user(
                    env.sql_client(), sql_c, sg.username
                ),
                _OrdersSlotCtx(orders_loc^),
                16384,
            )
        )
        boundaries.append(
            make_suspense_boundary[
                SqlRowSet,
                SqlError,
                _LocaleSlotCtx,
                MerError[CafeError],
                CafeEnv,
                _render_menu_specials_ok,
                _render_menu_specials_fallback,
                html_err_to_mer,
                on_mer_cafe_mem,
            ](
                c,
                list_menu_items(env.sql_client(), sql_c),
                _LocaleSlotCtx(specials_loc^),
                8192,
            )
        )
        boundaries.append(
            make_suspense_boundary_with_timeout[
                Int64,
                SqlError,
                _LocaleSlotCtx,
                MerError[CafeError],
                CafeEnv,
                _render_barista_queue_ok,
                _render_barista_queue_fallback,
                html_err_to_mer,
                on_mer_cafe_mem,
            ](
                c,
                count_open_barista_orders(env.sql_client(), sql_c),
                _LocaleSlotCtx(barista_loc^),
                4096,
                Duration.from_milliseconds(UInt64(1500)),
            )
        )
    except mem_err:
        permit^.release()
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )

    var plan = SuspenseStreamPlan(max_prefix_bytes=32768, max_suffix_bytes=4096)
    return stream_html_suspense[
        type_of(page),
        MerError[CafeError],
        CafeEnv,
        on_mer_asgi_err,
        html_err_to_mer,
        on_mer_cafe_mem,
    ](
        HttpResponseHandle.begin(conn),
        c,
        env.asgi_payload_allocator(),
        plan,
        page,
        boundaries^,
        content_language=canon_lang,
        vary=MerLocalizer.vary_header(),
    ).flat_map_once_with_storage[
        SessionPermit, MerResponse, _release_stream_permit
    ](
        c, permit^
    )


def pickup_stream_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `GET /{lang}/pickup/stream` (out-of-order DSD Suspense SSR).
    """
    guard case .some(canon_lang) = validate_matchdict_locale[CafeI18n](
        req
    ) else:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(404), "not_found")
        )
    var req_root_path = String("")
    if case .some(sc) = req.scope():
        req_root_path = sc.root_path_string()
    var req_origin = resolve_url_origin(req.scheme(), req.host(), req_root_path)
    var current_path = req.path()
    return run_with_env[_StreamReqCap, _start_pickup_stream](
        req, _StreamReqCap(canon_lang, req_origin^, current_path^)
    )
