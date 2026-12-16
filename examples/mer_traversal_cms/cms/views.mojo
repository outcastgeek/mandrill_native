"""Async SQL views, auth/CSRF mutations, outer headers tween, `BeforeRender` subscriber,
custom 404/403 exception views, and live SQL HTML5 DSD Suspense stream for
`examples/mer_traversal_cms`.
"""

from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    Outcome,
    PreparedMemory,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import FieldBounds, FormPolicy, HTTP_UNSTARTED, HttpResponseHandle
from effect_html import HtmlNode, frag, h1, thread
from effect_sql import OneShotStatement, SqlBatch, SqlError, SqlRowSet
from mer import (
    BeforeRenderEvent,
    DefaultCsrfOptions,
    HttpError,
    MerError,
    MerFormParams,
    MerHandler,
    MerIdentity,
    MerRequest,
    MerResponse,
    MerSession,
    mer_on_memory_error,
    render_html_response,
    render_writable_json,
    verify_csrf_or_raise,
)
from mer.renderers import stream_suspense_dsd_slot_response
from mer.security.csrf import DEFAULT_CSRF_HEADER
from .db import (
    CMS_DASHBOARD_RECENT_LIMIT,
    CMS_STREAM_FEED_LIMIT,
    CmsEnv,
    CmsNode,
    CmsPageJson,
    CmsRecentRev,
    CmsRevision,
    CmsSearchHit,
    CmsSearchJson,
    build_create_node_batch,
    build_delete_subtree_batch,
    build_node_lineage,
    build_restore_revision_batch,
    build_update_node_batch,
    cms_sql_construction,
    decode_nodes,
    decode_recent_revisions,
    decode_revisions,
    find_child_by_slug,
    find_node_by_id,
    is_valid_acl_preset,
    is_valid_kind,
    is_valid_slug,
    lift_sql_effect,
    list_children_of,
    sql_err_to_mer,
    stmt_list_all_nodes,
    stmt_recent_revisions,
    stmt_revision_by_num,
    stmt_revisions_for_node,
    stmt_search_nodes,
)
from .pages import (
    CMS_SUSPENSE_SLOT_NAME,
    CmsEditBodyNode,
    CmsErrorBodyNode,
    CmsHistoryBodyNode,
    CmsHomeBodyNode,
    CmsLoginBodyNode,
    CmsMarkdownDoc,
    CmsSearchBodyNode,
    CmsStreamFeedSlotNode,
    CmsStreamSuspenseHost,
    CmsWikiIndexBodyNode,
    CmsWikiNodeBodyNode,
    MarkdownRenderer,
    cms_document,
    cms_stream_shell,
    cms_workspace,
)
from .routes import (
    CMS_ROUTES,
    cms_child_path,
    cms_node_path,
    cms_node_view_path,
    cms_rel_path_from_lineage,
)
from .traversal import (
    CMS_NODE_ID_KEY,
    authenticate_demo_user,
    can_identity_view_node,
    derive_cms_csrf_token,
    identity_from_session,
    identity_has_role,
    load_cms_session,
    save_cms_session,
)

comptime CMS_FORM_POLICY = FormPolicy.bytes(
    max_body_bytes=65536,
    max_fields=16,
    max_values_per_field=2,
    max_value_len=32768,
)
comptime CMS_QUERY_BOUNDS = FieldBounds.bytes(1, 256)
comptime CMS_MAX_STREAM_PREFIX_BYTES: Int = 16384
comptime CMS_MAX_STREAM_SLOT_BYTES: Int = 16384
comptime CMS_MAX_STREAM_SUFFIX_BYTES: Int = 4096


# ---------------------------------------------------------------------------
# 1. Shared Request Snapshot, CSRF/Session Helpers & Async Pipelines
# ---------------------------------------------------------------------------


struct _CmsReqSnap(Movable, UnsafeAuditedCapture):
    var construction: PreparedMemory
    var payload_alloc: RegionAllocator
    var max_render_bytes: Int
    var node_id: Int64
    var path: String
    var route_name: String
    var view_name: String
    var virtual_root: String
    var nonce: String
    var search_query: String
    var csrf_header: String
    var scheme: String
    var host: String
    var origin_hdr: String
    var referer_hdr: String
    var session: MerSession

    @staticmethod
    def audit_capture():
        MerSession.audit_capture()

    def __init__(
        out self,
        var construction: PreparedMemory,
        var payload_alloc: RegionAllocator,
        max_render_bytes: Int,
        node_id: Int64,
        path: String,
        route_name: String,
        view_name: String,
        virtual_root: String,
        nonce: String,
        search_query: String,
        csrf_header: String,
        scheme: String,
        host: String,
        origin_hdr: String,
        referer_hdr: String,
        var session: MerSession,
    ):
        self.construction = construction^
        self.payload_alloc = payload_alloc^
        self.max_render_bytes = max_render_bytes
        self.node_id = node_id
        self.path = path.copy()
        self.route_name = route_name.copy()
        self.view_name = view_name.copy()
        self.virtual_root = virtual_root.copy()
        self.nonce = nonce.copy()
        self.search_query = search_query.copy()
        self.csrf_header = csrf_header.copy()
        self.scheme = scheme.copy()
        self.host = host.copy()
        self.origin_hdr = origin_hdr.copy()
        self.referer_hdr = referer_hdr.copy()
        self.session = session^

    def mer_c(
        self,
    ) raises MerError[NoneType] -> EffectConstruction[
        MerError[NoneType], CmsEnv
    ]:
        try:
            return EffectConstruction[MerError[NoneType], CmsEnv](
                self.construction.try_clone(), mer_on_memory_error[NoneType]
            )
        except mem_err:
            raise MerError[NoneType].from_memory(mem_err)


@fieldwise_init
struct _FormFields(Copyable, UnsafeAuditedCapture):
    var title: String
    var summary: String
    var body_md: String
    var slug: String
    var kind: String
    var acl_preset: String
    var published_str: String
    var note: String
    var rev_num_str: String

    @staticmethod
    def audit_capture():
        pass


struct _FormCap(Movable, UnsafeAuditedCapture):
    var snap: _CmsReqSnap
    var fields: _FormFields

    @staticmethod
    def audit_capture():
        _CmsReqSnap.audit_capture()
        _FormFields.audit_capture()

    def __init__(out self, var snap: _CmsReqSnap, var fields: _FormFields):
        self.snap = snap^
        self.fields = fields^

    def into_parts(deinit self) -> Tuple[_CmsReqSnap, _FormFields]:
        return (self.snap^, self.fields^)


struct _NodesSnapCap(Movable, UnsafeAuditedCapture):
    var snap: _CmsReqSnap
    var all_nodes: List[CmsNode]

    @staticmethod
    def audit_capture():
        _CmsReqSnap.audit_capture()
        CmsNode.audit_capture()

    def __init__(out self, var snap: _CmsReqSnap, var all_nodes: List[CmsNode]):
        self.snap = snap^
        self.all_nodes = all_nodes^

    def into_parts(deinit self) -> Tuple[_CmsReqSnap, List[CmsNode]]:
        return (self.snap^, self.all_nodes^)


struct _RedirectCap(Movable, UnsafeAuditedCapture):
    var snap: _CmsReqSnap
    var location: String
    var flash_msg: String

    @staticmethod
    def audit_capture():
        _CmsReqSnap.audit_capture()

    def __init__(
        out self, var snap: _CmsReqSnap, location: String, flash_msg: String
    ):
        self.snap = snap^
        self.location = location.copy()
        self.flash_msg = flash_msg.copy()

    def into_parts(deinit self) -> Tuple[_CmsReqSnap, String, String]:
        return (self.snap^, self.location^, self.flash_msg^)


def _parse_i64_or(text: String, default: Int64) -> Int64:
    if text.byte_length() == 0:
        return default
    try:
        return Int64(Int(text))
    except:
        return default


def _opt_str(opt: Optional[String]) -> String:
    if case .some(ref val) = opt:
        return val.copy()
    return String("")


def _trim_ws(s: String) -> String:
    var b = s.as_bytes()
    var st = 0
    var en = len(b)
    while st < en and (
        b[st] == UInt8(32)
        or b[st] == UInt8(9)
        or b[st] == UInt8(10)
        or b[st] == UInt8(13)
    ):
        st += 1
    while en > st and (
        b[en - 1] == UInt8(32)
        or b[en - 1] == UInt8(9)
        or b[en - 1] == UInt8(10)
        or b[en - 1] == UInt8(13)
    ):
        en -= 1
    return String(StringSpan(unsafe_from_utf8=b[st:en])) if st < en else String(
        ""
    )


def _snapshot_request(
    req: MerRequest[CmsEnv], search_query: String = String("")
) raises MerError[NoneType] -> _CmsReqSnap:
    if req.max_render_bytes <= 0:
        raise MerError[NoneType].config(
            String("CMS views require strictly positive req.max_render_bytes")
        )
    var c_mem: PreparedMemory
    var p_alloc: RegionAllocator
    try:
        c_mem = req.construction_memory().try_clone()
        p_alloc = req.payload_allocator().try_clone()
    except mem_err:
        raise MerError[NoneType].from_memory(mem_err)
    return _CmsReqSnap(
        c_mem^,
        p_alloc^,
        req.max_render_bytes,
        _parse_i64_or(req.matchdict_or(CMS_NODE_ID_KEY, String("0")), Int64(0)),
        req.path(),
        req.matched_route_name(),
        req.view_name.copy(),
        req.virtual_root_path.copy(),
        _opt_str(req.nonce()),
        search_query,
        _opt_str(req.header(DEFAULT_CSRF_HEADER)),
        req.scheme(),
        req.host(),
        _opt_str(req.header("origin")),
        _opt_str(req.header("referer")),
        load_cms_session(req),
    )


def _snap_succeed(
    snap: _CmsReqSnap, var resp: MerResponse
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mc = EffectConstruction[MerError[NoneType], CmsEnv](
            snap.construction.try_clone(), mer_on_memory_error[NoneType]
        )
    except mem_err:
        _ = resp^
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return Effect[
        MerResponse, MerError[NoneType], CmsEnv
    ].from_result_once_with_storage(
        mc, Outcome[MerResponse, MerError[NoneType]].success(resp^)
    )


def _snap_fail(
    snap: _CmsReqSnap, var err: MerError[NoneType]
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mc = EffectConstruction[MerError[NoneType], CmsEnv](
            snap.construction.try_clone(), mer_on_memory_error[NoneType]
        )
    except mem_err:
        _ = err^
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return Effect[
        MerResponse, MerError[NoneType], CmsEnv
    ].from_result_once_with_storage(
        mc, Outcome[MerResponse, MerError[NoneType]].failure(err^)
    )


def _verify_form_csrf(
    snap: _CmsReqSnap, form: MerFormParams
) raises MerError[NoneType]:
    var check_req: MerRequest[CmsEnv]
    try:
        check_req = MerRequest[CmsEnv].dummy(
            String("POST"),
            snap.path,
            snap.construction,
            snap.payload_alloc,
            scheme=snap.scheme,
            host=snap.host,
        )
    except mem_err:
        raise MerError[NoneType].from_memory(mem_err)
    if snap.csrf_header.byte_length() > 0:
        check_req.set_dummy_header(
            String(DEFAULT_CSRF_HEADER), snap.csrf_header
        )
    if snap.origin_hdr.byte_length() > 0:
        check_req.set_dummy_header(String("origin"), snap.origin_hdr)
    if snap.referer_hdr.byte_length() > 0:
        check_req.set_dummy_header(String("referer"), snap.referer_hdr)
    verify_csrf_or_raise[NoneType, CmsEnv](
        check_req,
        snap.session.csrf_token(),
        DefaultCsrfOptions(),
        form.get_string("csrf_token"),
    )


def _filter_visible(id: MerIdentity, all_nodes: List[CmsNode]) -> List[CmsNode]:
    var out = List[CmsNode]()
    for i in range(len(all_nodes)):
        if can_identity_view_node(id, all_nodes[i].id, all_nodes):
            out.append(all_nodes[i].copy())
    return out^


def _render_shell_snap[
    Body: HtmlNode
](
    mut snap: _CmsReqSnap,
    page_name: String,
    page_title: String,
    active_rel: String,
    var visible: List[CmsNode],
    var body: Body,
    status_code: UInt16 = UInt16(200),
) raises MerError[NoneType] -> MerResponse:
    var id = identity_from_session(snap.session)
    var username = _opt_str(id.userid)
    var is_admin = identity_has_role(id, String("admin"))
    var is_editor = identity_has_role(id, String("editor"))
    var primary_role = String("admin") if is_admin else (
        String("editor") if is_editor else (
            String("viewer") if username.byte_length() > 0 else String("guest")
        )
    )
    var roles_label = String(
        "admin, editor"
    ) if is_admin else primary_role.copy()
    var flashes = snap.session.pop_flash()
    var flash_msg = String("")
    for fi in range(len(flashes)):
        if fi > 0:
            flash_msg += " · "
        flash_msg += flashes[fi]
    var flash_tone = String("success") if len(flashes) > 0 else String("info")
    var csrf_token = snap.session.csrf_token()
    var page = thread(
        cms_document(
            page_title.copy(),
            snap.nonce.copy(),
            page_id=page_name.copy(),
            csrf_token=csrf_token.copy(),
            flash_msg=flash_msg.copy(),
            flash_tone=flash_tone^,
        ),
        cms_workspace(
            username^,
            roles_label^,
            primary_role^,
            csrf_token^,
            active_rel.copy(),
            flash_msg^,
            snap.search_query.copy(),
            snap.virtual_root.copy(),
            visible^,
        ),
        body^,
    )
    var resp = render_html_response[type_of(page)](
        page,
        snap.payload_alloc,
        snap.max_render_bytes,
        status_code=status_code,
    )
    save_cms_session(snap.session, resp)
    return resp^.set_header(String("X-Mer-Renderer"), String("html"))


def _finish_batch_redirect(
    var cap: _RedirectCap, var affected: UInt64, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    _ = affected
    _ = env
    var snap, loc, flash_msg = cap^.into_parts()
    snap.session.flash(flash_msg)
    var resp = MerResponse.redirect(loc, status_code=UInt16(303))
    try:
        save_cms_session(snap.session, resp)
    except mer_err:
        return _snap_fail(snap, mer_err^)
    return _snap_succeed(snap, resp^)


def _run_batch_redirect(
    var snap: _CmsReqSnap,
    var batch: SqlBatch,
    dest: String,
    flash_msg: String,
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = EffectConstruction[MerError[NoneType], CmsEnv](
            snap.construction.try_clone(), mer_on_memory_error[NoneType]
        )
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        _ = batch^
        return _snap_fail(snap, MerError[NoneType].from_memory(mem_err))
    return lift_sql_effect(
        env.sql_client().batch(sql_c, batch^), mer_c
    ).flat_map_once_with_storage[
        _RedirectCap, MerResponse, _finish_batch_redirect
    ](
        mer_c, _RedirectCap(snap^, dest, flash_msg)
    )


def _run_all_nodes_query[
    Cont: def(var _CmsReqSnap, var SqlRowSet, mut CmsEnv) thin -> Effect[
        MerResponse, MerError[NoneType], CmsEnv
    ]
](var s: _CmsReqSnap, var unused: NoneType, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    _ = unused
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    var sc: EffectConstruction[SqlError, CmsEnv]
    try:
        mc = EffectConstruction[MerError[NoneType], CmsEnv](
            s.construction.try_clone(), mer_on_memory_error[NoneType]
        )
        sc = cms_sql_construction(env.memory())
    except mem_err:
        return _snap_fail(s, MerError[NoneType].from_memory(mem_err))
    var stmt: OneShotStatement
    try:
        stmt = stmt_list_all_nodes()
    except sql_err:
        return _snap_fail(s, sql_err_to_mer(NoneType(), sql_err^))
    return lift_sql_effect(
        env.sql_client().query_rows(sc, stmt^), mc
    ).flat_map_once_with_storage[_CmsReqSnap, MerResponse, Cont](mc, s^)


def _with_all_nodes[
    Cont: def(var _CmsReqSnap, var SqlRowSet, mut CmsEnv) thin -> Effect[
        MerResponse, MerError[NoneType], CmsEnv
    ]
](req: MerRequest[CmsEnv], search_query: String = String("")) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    var snap: _CmsReqSnap
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        snap = _snapshot_request(req, search_query)
        mer_c = snap.mer_c()
    except mer_err:
        return req.fail[MerResponse, NoneType](mer_err^)
    return (
        Effect[NoneType, MerError[NoneType], CmsEnv]
        .from_result_once_with_storage(
            mer_c, Outcome[NoneType, MerError[NoneType]].success(NoneType())
        )
        .flat_map_once_with_storage[
            _CmsReqSnap, MerResponse, _run_all_nodes_query[Cont]
        ](mer_c, snap^)
    )


def _csrf_form_then_nodes[
    Apply: def(var _FormCap, var SqlRowSet, mut CmsEnv) thin -> Effect[
        MerResponse, MerError[NoneType], CmsEnv
    ]
](var snap: _CmsReqSnap, var form: MerFormParams, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    try:
        _verify_form_csrf(snap, form)
    except mer_err:
        _ = form^
        return _snap_fail(snap, mer_err^)
    var fields = _FormFields(
        _trim_ws(_opt_str(form.get_string("title"))),
        _trim_ws(_opt_str(form.get_string("summary"))),
        _opt_str(form.get_string("body_md")),
        _trim_ws(_opt_str(form.get_string("slug"))),
        _trim_ws(_opt_str(form.get_string("kind"))),
        _trim_ws(_opt_str(form.get_string("acl_preset"))),
        _trim_ws(_opt_str(form.get_string("published"))),
        _trim_ws(_opt_str(form.get_string("note"))),
        _trim_ws(_opt_str(form.get_string("rev_num"))),
    )
    _ = form^
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    var sc: EffectConstruction[SqlError, CmsEnv]
    try:
        mc = EffectConstruction[MerError[NoneType], CmsEnv](
            snap.construction.try_clone(), mer_on_memory_error[NoneType]
        )
        sc = cms_sql_construction(env.memory())
    except mem_err:
        return _snap_fail(snap, MerError[NoneType].from_memory(mem_err))
    var stmt: OneShotStatement
    try:
        stmt = stmt_list_all_nodes()
    except sql_err:
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    return lift_sql_effect(
        env.sql_client().query_rows(sc, stmt^), mc
    ).flat_map_once_with_storage[_FormCap, MerResponse, Apply](
        mc, _FormCap(snap^, fields^)
    )


def _with_csrf_form_and_nodes[
    Apply: def(var _FormCap, var SqlRowSet, mut CmsEnv) thin -> Effect[
        MerResponse, MerError[NoneType], CmsEnv
    ]
](req: MerRequest[CmsEnv]) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var snap: _CmsReqSnap
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        snap = _snapshot_request(req)
        mer_c = snap.mer_c()
    except mer_err:
        return req.fail[MerResponse, NoneType](mer_err^)
    return req.read_form[NoneType](CMS_FORM_POLICY).flat_map_once_with_storage[
        _CmsReqSnap, MerResponse, _csrf_form_then_nodes[Apply]
    ](mer_c, snap^)


# ---------------------------------------------------------------------------
# 2. Subscriber, Outer Tween & Custom Exception Views (`404` & `403`)
# ---------------------------------------------------------------------------


def cms_before_render_subscriber(mut ev: BeforeRenderEvent):
    ev.set(String("site_name"), String("Mer Traversal CMS"))
    ev.set(String("renderer_name"), ev.renderer_name.copy())
    ev.set(String("route_name"), ev.route_name.copy())


def _attach_cms_tween_header(
    cap: NoneType, var resp: MerResponse
) -> MerResponse:
    _ = cap
    if resp.is_already_committed():
        return resp^
    return resp^.set_header(String("X-Mer-Cms-Tween"), String("active"))


def cms_headers_tween(
    mut req: MerRequest[CmsEnv], next: MerHandler[NoneType, CmsEnv]
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var inner = next(req)
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mer_c = req.effect_construction[NoneType]()
    except mem_err:
        _ = inner^
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return inner^.map_with_storage[
        NoneType, MerResponse, _attach_cms_tween_header
    ](mer_c, NoneType())


def _render_error_view(
    mut req: MerRequest[CmsEnv],
    var err: MerError[NoneType],
    code: UInt16,
    heading: StaticString,
    tag: StaticString,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var http_err = err.to_http_error()
    var detail = (
        http_err.detail.copy() if http_err.detail.byte_length()
        > 0 else String(http_err.title)
    )
    _ = err^
    try:
        var snap = _snapshot_request(req)
        var title = String(Int(code)) + String(" ") + String(heading)
        var body = CmsErrorBodyNode(
            code, String(heading), detail^, snap.path.copy()
        )
        var resp = _render_shell_snap(
            snap,
            String("error"),
            title,
            String(""),
            List[CmsNode](),
            body^,
            status_code=code,
        )
        return req.succeed[MerResponse, NoneType](
            resp^.set_header(String("X-Mer-Exception-View"), String(tag))
        )
    except mer_err:
        return req.fail[MerResponse, NoneType](mer_err^)


def cms_notfound_view(
    mut req: MerRequest[CmsEnv], var err: MerError[NoneType]
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _render_error_view(
        req, err^, UInt16(404), "Page Not Found", "notfound"
    )


def cms_forbidden_view(
    mut req: MerRequest[CmsEnv], var err: MerError[NoneType]
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _render_error_view(
        req, err^, UInt16(403), "Access Forbidden", "forbidden"
    )


# ---------------------------------------------------------------------------
# 3. Home, Auth & Search Views
# ---------------------------------------------------------------------------


def _finish_home(
    var cap: _NodesSnapCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    _ = env
    var snap, all_nodes = cap^.into_parts()
    var recent_all: List[CmsRecentRev]
    try:
        recent_all = decode_recent_revisions(rows)
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var id = identity_from_session(snap.session)
    var visible = _filter_visible(id, all_nodes)
    var top_nodes = list_children_of(Int64(0), visible)
    var vis_recent = List[CmsRecentRev]()
    for i in range(len(recent_all)):
        if can_identity_view_node(id, recent_all[i].node_id, all_nodes):
            var rv = recent_all[i].copy()
            rv.node_path = cms_node_path(
                rv.node_id, all_nodes, snap.virtual_root
            )
            vis_recent.append(rv^)
    try:
        var body = CmsHomeBodyNode(
            top_nodes^, visible.copy(), vis_recent^, snap.virtual_root.copy()
        )
        var resp = _render_shell_snap(
            snap,
            String("home"),
            String("Workspace"),
            String(""),
            visible^,
            body^,
        )
        return _snap_succeed(snap, resp^)
    except mer_err:
        return _snap_fail(snap, mer_err^)


def _home_after_nodes(
    var snap: _CmsReqSnap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var all_nodes: List[CmsNode]
    var stmt: OneShotStatement
    try:
        all_nodes = decode_nodes(rows)
        stmt = stmt_recent_revisions(CMS_DASHBOARD_RECENT_LIMIT)
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    var sc: EffectConstruction[SqlError, CmsEnv]
    try:
        mc = EffectConstruction[MerError[NoneType], CmsEnv](
            snap.construction.try_clone(), mer_on_memory_error[NoneType]
        )
        sc = cms_sql_construction(env.memory())
    except mem_err:
        _ = stmt^
        return _snap_fail(snap, MerError[NoneType].from_memory(mem_err))
    return lift_sql_effect(
        env.sql_client().query_rows(sc, stmt^), mc
    ).flat_map_once_with_storage[_NodesSnapCap, MerResponse, _finish_home](
        mc, _NodesSnapCap(snap^, all_nodes^)
    )


def home_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_all_nodes[_home_after_nodes](req)


def _login_after_nodes(
    var snap: _CmsReqSnap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    _ = env
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var visible = _filter_visible(
        identity_from_session(snap.session), all_nodes
    )
    try:
        var resp = _render_shell_snap(
            snap,
            String("login"),
            String("Sign In"),
            String(""),
            visible^,
            CmsLoginBodyNode(),
        )
        return _snap_succeed(snap, resp^)
    except mer_err:
        return _snap_fail(snap, mer_err^)


def login_page_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_all_nodes[_login_after_nodes](req)


def _finish_login_submit(
    var snap: _CmsReqSnap, var form: MerFormParams, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    _ = env
    var user = _trim_ws(_opt_str(form.get_string("username")))
    var pw = _opt_str(form.get_string("password"))
    _ = form^
    var auth_opt = authenticate_demo_user(user, pw)
    guard case .some(ref creds) = auth_opt else:
        try:
            var resp = _render_shell_snap(
                snap,
                String("login"),
                String("Sign In"),
                String(""),
                List[CmsNode](),
                CmsLoginBodyNode(String("Invalid username or password.")),
                status_code=UInt16(401),
            )
            return _snap_succeed(snap, resp^)
        except mer_err:
            return _snap_fail(snap, mer_err^)
    var uid = creds[0].copy()
    var roles_csv = creds[1].copy()
    var sess = MerSession.empty()
    sess.set_principal_id(Optional(uid.copy()))
    sess.set(String("roles"), roles_csv.copy())
    sess.set_csrf_token(derive_cms_csrf_token(uid + String(":") + roles_csv))
    sess.flash(String("Signed in as ") + uid)
    var resp = MerResponse.redirect(
        String(CMS_ROUTES.path["wiki_index"]()), status_code=UInt16(303)
    )
    try:
        save_cms_session(sess, resp)
    except mer_err:
        return _snap_fail(snap, mer_err^)
    return _snap_succeed(snap, resp^)


def login_submit_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var snap: _CmsReqSnap
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        snap = _snapshot_request(req)
        mc = snap.mer_c()
    except mer_err:
        return req.fail[MerResponse, NoneType](mer_err^)
    return req.read_form[NoneType](CMS_FORM_POLICY).flat_map_once_with_storage[
        _CmsReqSnap, MerResponse, _finish_login_submit
    ](mc, snap^)


def _finish_logout(
    var snap: _CmsReqSnap, var form: MerFormParams, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    _ = env
    try:
        _verify_form_csrf(snap, form)
    except mer_err:
        _ = form^
        return _snap_fail(snap, mer_err^)
    _ = form^
    snap.session.invalidate()
    var resp = MerResponse.redirect(
        String(CMS_ROUTES.path["login"]()), status_code=UInt16(303)
    )
    try:
        save_cms_session(snap.session, resp)
    except mer_err:
        return _snap_fail(snap, mer_err^)
    return _snap_succeed(snap, resp^)


def logout_submit_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var snap: _CmsReqSnap
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        snap = _snapshot_request(req)
        mc = snap.mer_c()
    except mer_err:
        return req.fail[MerResponse, NoneType](mer_err^)
    return req.read_form[NoneType](CMS_FORM_POLICY).flat_map_once_with_storage[
        _CmsReqSnap, MerResponse, _finish_logout
    ](mc, snap^)


def _finish_search[
    AsJson: Bool
](var cap: _NodesSnapCap, var rows: SqlRowSet, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    _ = env
    var snap, all_nodes = cap^.into_parts()
    var matched: List[CmsNode]
    try:
        matched = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var id = identity_from_session(snap.session)
    var visible = _filter_visible(id, all_nodes)
    var hits = List[CmsSearchHit]()
    for i in range(len(matched)):
        if can_identity_view_node(id, matched[i].id, all_nodes):
            hits.append(
                CmsSearchHit(
                    matched[i].copy(),
                    cms_node_path(matched[i].id, all_nodes, snap.virtual_root),
                )
            )
    try:
        comptime if AsJson:
            var resp = render_writable_json[CmsSearchJson, NoneType](
                CmsSearchJson(snap.search_query.copy(), hits^),
                snap.construction,
                snap.payload_alloc,
                snap.max_render_bytes,
            )
            return _snap_succeed(
                snap, resp^.set_header(String("X-Mer-Renderer"), String("json"))
            )
        else:
            var body = CmsSearchBodyNode(snap.search_query.copy(), hits^)
            var resp = _render_shell_snap(
                snap,
                String("search"),
                String("Search"),
                String(""),
                visible^,
                body^,
            )
            return _snap_succeed(snap, resp^)
    except mer_err:
        return _snap_fail(snap, mer_err^)


def _search_after_nodes[
    AsJson: Bool
](var snap: _CmsReqSnap, var rows: SqlRowSet, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    var all_nodes: List[CmsNode]
    var stmt: OneShotStatement
    try:
        all_nodes = decode_nodes(rows)
        stmt = (
            stmt_search_nodes(
                snap.search_query
            ) if snap.search_query.byte_length()
            > 0 else stmt_list_all_nodes()
        )
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    var sc: EffectConstruction[SqlError, CmsEnv]
    try:
        mc = EffectConstruction[MerError[NoneType], CmsEnv](
            snap.construction.try_clone(), mer_on_memory_error[NoneType]
        )
        sc = cms_sql_construction(env.memory())
    except mem_err:
        _ = stmt^
        return _snap_fail(snap, MerError[NoneType].from_memory(mem_err))
    return lift_sql_effect(
        env.sql_client().query_rows(sc, stmt^), mc
    ).flat_map_once_with_storage[
        _NodesSnapCap, MerResponse, _finish_search[AsJson]
    ](
        mc, _NodesSnapCap(snap^, all_nodes^)
    )


def _extract_q(req: MerRequest[CmsEnv]) raises MerError[NoneType] -> String:
    try:
        var q_opt = req.query_optional("q", CMS_QUERY_BOUNDS)
        if case .some(ref alloc) = q_opt:
            return _trim_ws(
                String(StringSpan(unsafe_from_utf8=alloc.as_span()))
            )
    except asgi_err:
        raise MerError[NoneType].from_asgi(asgi_err)
    return String("")


def search_html_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    try:
        return _with_all_nodes[_search_after_nodes[False]](req, _extract_q(req))
    except mer_err:
        return req.fail[MerResponse, NoneType](mer_err^)


def search_json_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    try:
        return _with_all_nodes[_search_after_nodes[True]](req, _extract_q(req))
    except mer_err:
        return req.fail[MerResponse, NoneType](mer_err^)


# ---------------------------------------------------------------------------
# 4. Wiki Read MultiViews (`index`, `HTML`, `Markdown`, `JSON`, `@@edit`, `@@history`)
# ---------------------------------------------------------------------------


def _wiki_index_after_nodes(
    var snap: _CmsReqSnap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    _ = env
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var id = identity_from_session(snap.session)
    var visible = _filter_visible(id, all_nodes)
    var can_edit = identity_has_role(id, String("admin")) or identity_has_role(
        id, String("editor")
    )
    try:
        var body = CmsWikiIndexBodyNode(
            list_children_of(Int64(0), visible),
            visible.copy(),
            snap.virtual_root.copy(),
            can_edit,
            snap.session.csrf_token(),
        )
        var resp = _render_shell_snap(
            snap, String("wiki"), String("Wiki"), String(""), visible^, body^
        )
        return _snap_succeed(snap, resp^)
    except mer_err:
        return _snap_fail(snap, mer_err^)


def wiki_index_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_all_nodes[_wiki_index_after_nodes](req)


def _wiki_read_after_nodes[
    Mode: Int
](var snap: _CmsReqSnap, var rows: SqlRowSet, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    """Mode 0 = HTML, 1 = Markdown, 2 = JSON, 3 = Edit form."""
    _ = env
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var node_opt = find_node_by_id(snap.node_id, all_nodes)
    guard case .some(ref node) = node_opt else:
        return _snap_fail(
            snap, MerError[NoneType].not_found(String("Wiki page not found"))
        )
    var path = cms_node_path(node.id, all_nodes, snap.virtual_root)
    try:
        comptime if Mode == 1:
            var ev = BeforeRenderEvent(
                renderer_name=String("markdown"),
                route_name=snap.route_name,
                view_name=snap.view_name,
                context_kind=node.kind,
            )
            cms_before_render_subscriber(ev)
            var resp = MarkdownRenderer().render(
                CmsMarkdownDoc(node.copy(), path^),
                ev.globals,
                snap.payload_alloc,
                snap.max_render_bytes,
            )
            return _snap_succeed(snap, resp^)
        elif Mode == 2:
            var ev = BeforeRenderEvent(
                renderer_name=String("json"),
                route_name=snap.route_name,
                view_name=snap.view_name,
                context_kind=node.kind,
            )
            cms_before_render_subscriber(ev)
            var site = String("Mer Traversal CMS")
            if case .some(ref s) = ev.globals.get(String("site_name")):
                site = s.copy()
            var resp = render_writable_json[CmsPageJson, NoneType](
                CmsPageJson(
                    node.copy(), path^, snap.virtual_root.copy(), site^
                ),
                snap.construction,
                snap.payload_alloc,
                snap.max_render_bytes,
            )
            return _snap_succeed(
                snap, resp^.set_header(String("X-Mer-Renderer"), String("json"))
            )
        else:
            var id = identity_from_session(snap.session)
            var visible = _filter_visible(id, all_nodes)
            var lineage = build_node_lineage(node.id, all_nodes)
            var rel = cms_rel_path_from_lineage(lineage)
            comptime if Mode == 3:
                var edit_action = cms_node_view_path(
                    node.id, all_nodes, "@@edit", snap.virtual_root
                )
                var edit_body = CmsEditBodyNode(
                    node.copy(), path^, edit_action^, snap.session.csrf_token()
                )
                var resp = _render_shell_snap(
                    snap,
                    String("edit"),
                    String("Edit ") + node.title,
                    rel,
                    visible^,
                    edit_body^,
                )
                return _snap_succeed(
                    snap, resp^.set_header(String("X-Mer-View"), String("edit"))
                )
            else:
                var can_del = identity_has_role(id, String("admin"))
                var can_edit = can_del or identity_has_role(
                    id, String("editor")
                )
                var body = CmsWikiNodeBodyNode(
                    node.copy(),
                    path^,
                    lineage^,
                    list_children_of(node.id, visible),
                    visible.copy(),
                    snap.virtual_root.copy(),
                    can_edit,
                    can_del,
                    snap.session.csrf_token(),
                )
                var resp = _render_shell_snap(
                    snap, String("wiki"), node.title, rel, visible^, body^
                )
                return _snap_succeed(snap, resp^)
    except mer_err:
        return _snap_fail(snap, mer_err^)


def wiki_html_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_all_nodes[_wiki_read_after_nodes[0]](req)


def wiki_markdown_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_all_nodes[_wiki_read_after_nodes[1]](req)


def wiki_json_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_all_nodes[_wiki_read_after_nodes[2]](req)


def wiki_edit_get_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_all_nodes[_wiki_read_after_nodes[3]](req)


def _finish_history(
    var cap: _NodesSnapCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    _ = env
    var snap, all_nodes = cap^.into_parts()
    var revs: List[CmsRevision]
    try:
        revs = decode_revisions(rows)
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var node_opt = find_node_by_id(snap.node_id, all_nodes)
    guard case .some(ref node) = node_opt else:
        return _snap_fail(
            snap, MerError[NoneType].not_found(String("Wiki page not found"))
        )
    var id = identity_from_session(snap.session)
    var visible = _filter_visible(id, all_nodes)
    var rel = cms_rel_path_from_lineage(build_node_lineage(node.id, all_nodes))
    var path = cms_node_path(node.id, all_nodes, snap.virtual_root)
    var restore_action = cms_node_view_path(
        node.id, all_nodes, "@@restore", snap.virtual_root
    )
    var can_edit = identity_has_role(id, String("admin")) or identity_has_role(
        id, String("editor")
    )
    try:
        var hist_body = CmsHistoryBodyNode(
            node.copy(),
            path^,
            restore_action^,
            revs^,
            can_edit,
            snap.session.csrf_token(),
        )
        var resp = _render_shell_snap(
            snap,
            String("history"),
            String("History: ") + node.title,
            rel,
            visible^,
            hist_body^,
        )
        return _snap_succeed(snap, resp^)
    except mer_err:
        return _snap_fail(snap, mer_err^)


def _history_after_nodes(
    var snap: _CmsReqSnap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var all_nodes: List[CmsNode]
    var stmt: OneShotStatement
    try:
        all_nodes = decode_nodes(rows)
        stmt = stmt_revisions_for_node(snap.node_id)
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    var sc: EffectConstruction[SqlError, CmsEnv]
    try:
        mc = EffectConstruction[MerError[NoneType], CmsEnv](
            snap.construction.try_clone(), mer_on_memory_error[NoneType]
        )
        sc = cms_sql_construction(env.memory())
    except mem_err:
        _ = stmt^
        return _snap_fail(snap, MerError[NoneType].from_memory(mem_err))
    return lift_sql_effect(
        env.sql_client().query_rows(sc, stmt^), mc
    ).flat_map_once_with_storage[_NodesSnapCap, MerResponse, _finish_history](
        mc, _NodesSnapCap(snap^, all_nodes^)
    )


def wiki_history_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_all_nodes[_history_after_nodes](req)


# ---------------------------------------------------------------------------
# 5. CSRF-Protected SQL Mutations (`@@edit`, `@@new`, `@@restore`, `@@delete`)
# ---------------------------------------------------------------------------


def _apply_edit(
    var cap: _FormCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var snap, f = cap^.into_parts()
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var node_opt = find_node_by_id(snap.node_id, all_nodes)
    guard case .some(ref node) = node_opt else:
        return _snap_fail(
            snap, MerError[NoneType].not_found(String("Wiki page not found"))
        )
    var title = (
        f.title.copy() if f.title.byte_length() > 0 else node.title.copy()
    )
    var acl = (
        f.acl_preset.copy() if f.acl_preset.byte_length()
        > 0 else node.acl_preset.copy()
    )
    if not is_valid_acl_preset(acl):
        return _snap_fail(
            snap,
            MerError[NoneType].http(
                HttpError.bad_request(String("Invalid acl_preset"))
            ),
        )
    var published = node.published if f.published_str.byte_length() == 0 else (
        f.published_str == "1"
        or f.published_str == "true"
        or f.published_str == "on"
    )
    var author = _opt_str(snap.session.principal_id())
    if author.byte_length() == 0:
        author = String("editor")
    var note = f.note.copy() if f.note.byte_length() > 0 else String(
        "Updated via editor"
    )
    var next_rev = node.current_rev + Int64(1)
    var dest = cms_node_path(node.id, all_nodes, snap.virtual_root)
    var batch: SqlBatch
    try:
        batch = build_update_node_batch(
            node.id,
            next_rev,
            title,
            f.summary,
            f.body_md,
            acl,
            published,
            author,
            note,
        )
    except sql_err:
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    return _run_batch_redirect(
        snap^, batch^, dest, String("Saved rev #") + String(next_rev), env
    )


def _apply_new(
    var cap: _FormCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var snap, f = cap^.into_parts()
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    if not is_valid_slug(f.slug):
        return _snap_fail(
            snap,
            MerError[NoneType].http(
                HttpError.bad_request(String("Invalid slug"))
            ),
        )
    if f.title.byte_length() == 0:
        return _snap_fail(
            snap,
            MerError[NoneType].http(
                HttpError.bad_request(String("Title is required"))
            ),
        )
    var kind = f.kind.copy() if f.kind.byte_length() > 0 else String("page")
    if not is_valid_kind(kind):
        return _snap_fail(
            snap,
            MerError[NoneType].http(
                HttpError.bad_request(String("Invalid kind"))
            ),
        )
    var acl = f.acl_preset.copy() if f.acl_preset.byte_length() > 0 else String(
        "public"
    )
    if not is_valid_acl_preset(acl):
        return _snap_fail(
            snap,
            MerError[NoneType].http(
                HttpError.bad_request(String("Invalid acl_preset"))
            ),
        )
    if Bool(find_child_by_slug(snap.node_id, f.slug, all_nodes)):
        return _snap_fail(
            snap,
            MerError[NoneType].http(
                HttpError.conflict(String("Duplicate sibling slug"))
            ),
        )
    var author = _opt_str(snap.session.principal_id())
    if author.byte_length() == 0:
        author = String("editor")
    var body_md = f.body_md.copy() if f.body_md.byte_length() > 0 else String(
        "# "
    ) + f.title + String("\n\nNew wiki content.")
    var summary = (
        f.summary.copy() if f.summary.byte_length() > 0 else f.title.copy()
    )
    var dest = cms_child_path(
        snap.node_id, f.slug, all_nodes, snap.virtual_root
    )
    var batch: SqlBatch
    try:
        batch = build_create_node_batch(
            snap.node_id,
            f.slug,
            kind,
            f.title,
            summary,
            body_md,
            acl,
            True,
            author,
            String("Initial creation"),
        )
    except sql_err:
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    return _run_batch_redirect(
        snap^, batch^, dest, String("Created ") + f.title, env
    )


struct _RestoreCap(Movable, UnsafeAuditedCapture):
    var snap: _CmsReqSnap
    var node: CmsNode
    var dest: String
    var target_rev: Int64

    @staticmethod
    def audit_capture():
        _CmsReqSnap.audit_capture()
        CmsNode.audit_capture()

    def __init__(
        out self,
        var snap: _CmsReqSnap,
        node: CmsNode,
        dest: String,
        target_rev: Int64,
    ):
        self.snap = snap^
        self.node = node.copy()
        self.dest = dest.copy()
        self.target_rev = target_rev

    def into_parts(deinit self) -> Tuple[_CmsReqSnap, CmsNode, String, Int64]:
        return (self.snap^, self.node^, self.dest^, self.target_rev)


def _apply_restore_row(
    var cap: _RestoreCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var snap, node, dest, target_rev = cap^.into_parts()
    var revs: List[CmsRevision]
    try:
        revs = decode_revisions(rows)
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    if len(revs) == 0:
        return _snap_fail(
            snap, MerError[NoneType].not_found(String("Revision not found"))
        )
    var author = _opt_str(snap.session.principal_id())
    if author.byte_length() == 0:
        author = String("editor")
    var batch: SqlBatch
    try:
        batch = build_restore_revision_batch(
            node.id,
            node.current_rev + Int64(1),
            revs[0].title,
            revs[0].body_md,
            author,
            target_rev,
        )
    except sql_err:
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    return _run_batch_redirect(
        snap^, batch^, dest, String("Restored rev #") + String(target_rev), env
    )


def _apply_restore(
    var cap: _FormCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var snap, f = cap^.into_parts()
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var node_opt = find_node_by_id(snap.node_id, all_nodes)
    guard case .some(ref node) = node_opt else:
        return _snap_fail(
            snap, MerError[NoneType].not_found(String("Wiki page not found"))
        )
    var target_rev = _parse_i64_or(f.rev_num_str, Int64(0))
    if target_rev <= Int64(0):
        return _snap_fail(
            snap,
            MerError[NoneType].http(
                HttpError.bad_request(String("Valid rev_num required"))
            ),
        )
    var dest = cms_node_path(node.id, all_nodes, snap.virtual_root)
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    var sc: EffectConstruction[SqlError, CmsEnv]
    try:
        mc = EffectConstruction[MerError[NoneType], CmsEnv](
            snap.construction.try_clone(), mer_on_memory_error[NoneType]
        )
        sc = cms_sql_construction(env.memory())
    except mem_err:
        return _snap_fail(snap, MerError[NoneType].from_memory(mem_err))
    var stmt: OneShotStatement
    try:
        stmt = stmt_revision_by_num(node.id, target_rev)
    except sql_err:
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    return lift_sql_effect(
        env.sql_client().query_rows(sc, stmt^), mc
    ).flat_map_once_with_storage[_RestoreCap, MerResponse, _apply_restore_row](
        mc, _RestoreCap(snap^, node, dest, target_rev)
    )


def _apply_delete(
    var cap: _FormCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var snap, _ = cap^.into_parts()
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var node_opt = find_node_by_id(snap.node_id, all_nodes)
    guard case .some(ref node) = node_opt else:
        return _snap_fail(
            snap, MerError[NoneType].not_found(String("Wiki page not found"))
        )
    var parent_dest = cms_node_path(
        node.parent_id, all_nodes, snap.virtual_root
    )
    var batch: SqlBatch
    try:
        batch = build_delete_subtree_batch(node.id, all_nodes)
    except sql_err:
        return _snap_fail(snap, sql_err_to_mer(NoneType(), sql_err^))
    return _run_batch_redirect(
        snap^, batch^, parent_dest, String("Deleted ") + node.title, env
    )


def wiki_edit_post_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_form_and_nodes[_apply_edit](req)


def wiki_new_post_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_form_and_nodes[_apply_new](req)


def wiki_restore_post_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_form_and_nodes[_apply_restore](req)


def wiki_delete_post_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_form_and_nodes[_apply_delete](req)


# ---------------------------------------------------------------------------
# 6. Live SQL HTML5 Declarative Shadow DOM Suspense (`GET /stream`)
# ---------------------------------------------------------------------------


struct _StreamInitCap(Movable, UnsafeAuditedCapture):
    var identity: MerIdentity
    var virtual_root: String

    @staticmethod
    def audit_capture():
        MerIdentity.audit_capture()

    def __init__(out self, var identity: MerIdentity, virtual_root: String):
        self.identity = identity^
        self.virtual_root = virtual_root.copy()

    def into_parts(deinit self) -> Tuple[MerIdentity, String]:
        return (self.identity^, self.virtual_root^)


struct _StreamSlotCap(Movable, UnsafeAuditedCapture):
    var identity: MerIdentity
    var virtual_root: String
    var all_nodes: List[CmsNode]

    @staticmethod
    def audit_capture():
        MerIdentity.audit_capture()
        CmsNode.audit_capture()

    def __init__(
        out self,
        var identity: MerIdentity,
        virtual_root: String,
        var all_nodes: List[CmsNode],
    ):
        self.identity = identity^
        self.virtual_root = virtual_root.copy()
        self.all_nodes = all_nodes^

    def into_parts(deinit self) -> Tuple[MerIdentity, String, List[CmsNode]]:
        return (self.identity^, self.virtual_root^, self.all_nodes^)


def _fail_slot(
    mut env: CmsEnv, var err: MerError[NoneType]
) -> Effect[CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv]:
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mc = EffectConstruction[MerError[NoneType], CmsEnv](
            env.memory().try_clone(), mer_on_memory_error[NoneType]
        )
    except mem_err:
        _ = err^
        return Effect[
            CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv
        ].refused(mem_err^, mer_on_memory_error[NoneType])
    return Effect[
        CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv
    ].from_result_once_with_storage(
        mc, Outcome[CmsStreamFeedSlotNode, MerError[NoneType]].failure(err^)
    )


def _slot_from_recent(
    var cap: _StreamSlotCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv]:
    var id, virtual_root, all_nodes = cap^.into_parts()
    var recent_all: List[CmsRecentRev]
    try:
        recent_all = decode_recent_revisions(rows)
    except sql_err:
        _ = rows^
        return _fail_slot(env, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var vis = List[CmsRecentRev]()
    for i in range(len(recent_all)):
        if can_identity_view_node(id, recent_all[i].node_id, all_nodes):
            var rv = recent_all[i].copy()
            rv.node_path = cms_node_path(rv.node_id, all_nodes, virtual_root)
            vis.append(rv^)
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mc = EffectConstruction[MerError[NoneType], CmsEnv](
            env.memory().try_clone(), mer_on_memory_error[NoneType]
        )
    except mem_err:
        return Effect[
            CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv
        ].refused(mem_err^, mer_on_memory_error[NoneType])
    return Effect[
        CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv
    ].from_result_once_with_storage(
        mc,
        Outcome[CmsStreamFeedSlotNode, MerError[NoneType]].success(
            CmsStreamFeedSlotNode(vis^)
        ),
    )


def _slot_after_nodes(
    var init_cap: _StreamInitCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv]:
    var id, virtual_root = init_cap^.into_parts()
    var all_nodes: List[CmsNode]
    var stmt: OneShotStatement
    try:
        all_nodes = decode_nodes(rows)
        stmt = stmt_recent_revisions(CMS_STREAM_FEED_LIMIT)
    except sql_err:
        _ = rows^
        return _fail_slot(env, sql_err_to_mer(NoneType(), sql_err^))
    _ = rows^
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    var sc: EffectConstruction[SqlError, CmsEnv]
    try:
        mc = EffectConstruction[MerError[NoneType], CmsEnv](
            env.memory().try_clone(), mer_on_memory_error[NoneType]
        )
        sc = cms_sql_construction(env.memory())
    except mem_err:
        _ = stmt^
        return Effect[
            CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv
        ].refused(mem_err^, mer_on_memory_error[NoneType])
    return lift_sql_effect(
        env.sql_client().query_rows(sc, stmt^), mc
    ).flat_map_once_with_storage[
        _StreamSlotCap, CmsStreamFeedSlotNode, _slot_from_recent
    ](
        mc, _StreamSlotCap(id^, virtual_root, all_nodes^)
    )


def _start_stream_slot(
    var init_cap: _StreamInitCap, var unused: NoneType, mut env: CmsEnv
) -> Effect[CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv]:
    _ = unused
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    var sc: EffectConstruction[SqlError, CmsEnv]
    try:
        mc = EffectConstruction[MerError[NoneType], CmsEnv](
            env.memory().try_clone(), mer_on_memory_error[NoneType]
        )
        sc = cms_sql_construction(env.memory())
    except mem_err:
        return Effect[
            CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv
        ].refused(mem_err^, mer_on_memory_error[NoneType])
    var stmt: OneShotStatement
    try:
        stmt = stmt_list_all_nodes()
    except sql_err:
        return _fail_slot(env, sql_err_to_mer(NoneType(), sql_err^))
    return lift_sql_effect(
        env.sql_client().query_rows(sc, stmt^), mc
    ).flat_map_once_with_storage[
        _StreamInitCap, CmsStreamFeedSlotNode, _slot_after_nodes
    ](
        mc, init_cap^
    )


def stream_view(
    mut req: MerRequest[CmsEnv],
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    guard case .some(conn) = req.connection() else:
        return req.fail[MerResponse, NoneType](
            MerError[NoneType].config(
                String("GET /stream requires a live ASGI HTTP connection")
            )
        )
    var eff_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var pay: RegionAllocator
    try:
        eff_c = req.effect_construction[NoneType]()
        pay = req.payload_allocator().try_clone()
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var id = identity_from_session(load_cms_session(req))
    var page = thread(
        cms_document(
            String("Live SQL Revision Feed"),
            _opt_str(req.nonce()),
            page_id=String("stream"),
        ),
        cms_stream_shell,
        frag[
            h1(cls="cms-page-title")["Live SQL Revision Feed"],
            CmsStreamSuspenseHost(),
        ],
    )
    var init_cap = _StreamInitCap(id^, req.virtual_root_path)
    var slot_effect = (
        Effect[NoneType, MerError[NoneType], CmsEnv]
        .from_result_once_with_storage(
            eff_c, Outcome[NoneType, MerError[NoneType]].success(NoneType())
        )
        .flat_map_once_with_storage[
            _StreamInitCap, CmsStreamFeedSlotNode, _start_stream_slot
        ](eff_c, init_cap^)
    )
    var handle = HttpResponseHandle[HTTP_UNSTARTED].begin(conn)
    return stream_suspense_dsd_slot_response[
        NoneType, CmsEnv, type_of(page), CmsStreamFeedSlotNode
    ](
        handle^,
        eff_c,
        pay,
        CMS_MAX_STREAM_PREFIX_BYTES,
        CMS_MAX_STREAM_SLOT_BYTES,
        CMS_MAX_STREAM_SUFFIX_BYTES,
        page,
        CMS_SUSPENSE_SLOT_NAME,
        slot_effect^,
    )
