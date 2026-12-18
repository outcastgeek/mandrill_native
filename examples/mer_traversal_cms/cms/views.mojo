"""Async Turso MVCC views, Pyramid 2.0 `IdentitySecurityPolicy` auth/CSRF workflows,
env-first outer headers tween, native `BeforeRender` subscriber, lossless `EXCVIEW`
404/403 views, and live SQL HTML5 DSD Suspense stream for `examples/mer_traversal_cms`.
"""

from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    Outcome,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import FieldBounds, FormPolicy, HttpPhase, HttpResponseHandle
from effect_html import HtmlNode, frag, h1, thread
from effect_sql import SqlBatch, SqlError, SqlRowSet
from effect_server_identity import (
    AntiforgeryBundle,
    CompletedLogin,
    HttpHeader,
    IdentityError,
    LoginResult,
    SecretBytes,
)
from mer import (
    BeforeRenderEvent,
    HttpError,
    MerAuthHeaders,
    MerConfigSpec,
    MerEnvHandler,
    MerError,
    MerFormParams,
    MerIdentity,
    MerRequest,
    MerResponse,
    MerSubscriberRegistry,
    mer_on_memory_error,
    notify_configured_before_render,
    render_html_response,
    render_writable_json,
)
from mer.renderers import (
    render_to_response_for_config,
    stream_suspense_dsd_slot_response,
)
from mer.security import forget, remember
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
    cms_identity_construction,
    cms_sql_construction,
    decode_nodes,
    decode_recent_revisions,
    decode_revisions,
    find_child_by_slug,
    find_node_by_id,
    is_valid_acl_preset,
    is_valid_kind,
    is_valid_slug,
    lift_identity_effect,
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
    build_acl_lineage_child_to_root,
    can_identity_view_node,
    identity_has_role,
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
# 1. Shared Captures, Identity/CSRF Helpers & Async DB Pipelines
# ---------------------------------------------------------------------------


@fieldwise_init
struct _CsrfBundle(Copyable, Movable, UnsafeAuditedCapture):
    var token: String
    var set_cookie: String

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct _FormFields(Copyable, Movable, UnsafeAuditedCapture):
    var csrf_token: String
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


struct _QueryCsrfCap(Movable, UnsafeAuditedCapture):
    var search_query: String
    var csrf: _CsrfBundle

    @staticmethod
    def audit_capture():
        _CsrfBundle.audit_capture()

    def __init__(out self, search_query: String, var csrf: _CsrfBundle):
        self.search_query = search_query.copy()
        self.csrf = csrf^

    def into_parts(deinit self) -> Tuple[String, _CsrfBundle]:
        return (self.search_query^, self.csrf^)


struct _NodesCsrfCap(Movable, UnsafeAuditedCapture):
    var search_query: String
    var csrf: _CsrfBundle
    var all_nodes: List[CmsNode]

    @staticmethod
    def audit_capture():
        _CsrfBundle.audit_capture()
        CmsNode.audit_capture()

    def __init__(
        out self,
        search_query: String,
        var csrf: _CsrfBundle,
        var all_nodes: List[CmsNode],
    ):
        self.search_query = search_query.copy()
        self.csrf = csrf^
        self.all_nodes = all_nodes^

    def into_parts(deinit self) -> Tuple[String, _CsrfBundle, List[CmsNode]]:
        return (self.search_query^, self.csrf^, self.all_nodes^)


struct _RedirectCap(Movable, UnsafeAuditedCapture):
    var location: String
    var flash_msg: String

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, location: String, flash_msg: String):
        self.location = location.copy()
        self.flash_msg = flash_msg.copy()

    def into_parts(deinit self) -> Tuple[String, String]:
        return (self.location^, self.flash_msg^)


struct _RestoreCap(Movable, UnsafeAuditedCapture):
    var node: CmsNode
    var dest: String
    var target_rev: Int64

    @staticmethod
    def audit_capture():
        CmsNode.audit_capture()

    def __init__(out self, node: CmsNode, dest: String, target_rev: Int64):
        self.node = node.copy()
        self.dest = dest.copy()
        self.target_rev = target_rev

    def into_parts(deinit self) -> Tuple[CmsNode, String, Int64]:
        return (self.node^, self.dest^, self.target_rev)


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


def _resolve_max_render_bytes(
    req: MerRequest,
) raises MerError[NoneType] -> Int:
    if req.max_render_bytes <= 0:
        raise MerError[NoneType].config(
            String("CMS views require strictly positive req.max_render_bytes")
        )
    return req.max_render_bytes


def _current_node_id(req: MerRequest) -> Int64:
    return _parse_i64_or(
        req.matchdict_or(CMS_NODE_ID_KEY, String("0")), Int64(0)
    )


def _filter_visible(
    req: MerRequest, all_nodes: List[CmsNode]
) -> List[CmsNode]:
    var out = List[CmsNode]()
    for i in range(len(all_nodes)):
        var acl_lineage = build_acl_lineage_child_to_root(
            build_node_lineage(all_nodes[i].id, all_nodes)
        )
        if req.has_permission(String("view"), acl_lineage).is_allowed():
            out.append(all_nodes[i].copy())
    return out^


def _can_req_view_node(
    req: MerRequest, node_id: Int64, all_nodes: List[CmsNode]
) -> Bool:
    var acl_lineage = build_acl_lineage_child_to_root(
        build_node_lineage(node_id, all_nodes)
    )
    return req.has_permission(String("view"), acl_lineage).is_allowed()


def _collect_antiforgery_headers(
    req: MerRequest,
    include_csrf_header: Bool = False,
    override_csrf_token: String = String(""),
) -> List[HttpHeader]:
    var hdrs = List[HttpHeader]()
    if case .some(ref cookie_val) = req.header("cookie"):
        if cookie_val.byte_length() > 0:
            hdrs.append(HttpHeader(String("cookie"), cookie_val.copy()))
    if case .some(ref origin_val) = req.header("origin"):
        if origin_val.byte_length() > 0:
            hdrs.append(HttpHeader(String("origin"), origin_val.copy()))
    if case .some(ref sfs_val) = req.header("sec-fetch-site"):
        if sfs_val.byte_length() > 0:
            hdrs.append(HttpHeader(String("sec-fetch-site"), sfs_val.copy()))
    if override_csrf_token.byte_length() > 0:
        hdrs.append(
            HttpHeader(String("x-csrf-token"), override_csrf_token.copy())
        )
    elif include_csrf_header:
        if case .some(ref tok) = req.header(DEFAULT_CSRF_HEADER):
            if tok.byte_length() > 0:
                hdrs.append(HttpHeader(String("x-csrf-token"), tok.copy()))
        elif case .some(ref native_tok) = req.header("x-identity-csrf"):
            if native_tok.byte_length() > 0:
                hdrs.append(
                    HttpHeader(String("x-identity-csrf"), native_tok.copy())
                )
    return hdrs^


def _antiforgery_bundle_to_csrf(
    cap: NoneType, var bundle: AntiforgeryBundle
) -> _CsrfBundle:
    _ = cap
    var tok = bundle.token.copy_to_string()
    var sc = bundle.set_cookie_header.copy_to_string()
    _ = bundle^
    return _CsrfBundle(tok^, sc^)


def _issue_csrf_if_authenticated(
    mut env: CmsEnv,
) -> Effect[_CsrfBundle, MerError[NoneType], CmsEnv]:
    if not env.mer_request().is_authenticated():
        return env.succeed[_CsrfBundle, NoneType](
            _CsrfBundle(String(""), String(""))
        )
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var id_c: EffectConstruction[IdentityError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        id_c = cms_identity_construction(env.memory())
    except mem_err:
        return Effect[_CsrfBundle, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var hdrs = _collect_antiforgery_headers(
        env.mer_request(), include_csrf_header=False
    )
    var csrf_eff = env.identity().issue_antiforgery(id_c, hdrs^)
    var mapped = csrf_eff^.map_with_storage[
        NoneType, _CsrfBundle, _antiforgery_bundle_to_csrf
    ](id_c, NoneType())
    return lift_identity_effect(mapped^, mer_c)


def _render_shell_for_request[
    Body: HtmlNode
](
    req: MerRequest,
    page_name: String,
    page_title: String,
    active_rel: String,
    var visible: List[CmsNode],
    var body: Body,
    csrf: _CsrfBundle,
    search_query: String = String(""),
    status_code: UInt16 = UInt16(200),
) raises MerError[NoneType] -> MerResponse:
    var max_rb = _resolve_max_render_bytes(req)
    var id = req.identity()
    var username = _opt_str(req.authenticated_userid())
    var is_admin = identity_has_role(id, String("admin"))
    var is_editor = identity_has_role(id, String("editor"))
    var primary_role = String("admin") if is_admin else (
        String("editor") if is_editor else (
            String("viewer") if req.is_authenticated() else String("guest")
        )
    )
    var roles_label = String(
        "admin, editor"
    ) if is_admin else primary_role.copy()
    var flash_msg = req.query_param("flash")
    var flash_tone = String("success") if flash_msg.byte_length() > 0 else String(
        "info"
    )
    var page = thread(
        cms_document(
            page_title.copy(),
            _opt_str(req.nonce()),
            page_id=page_name.copy(),
            csrf_token=csrf.token.copy(),
            flash_msg=flash_msg.copy(),
            flash_tone=flash_tone^,
        ),
        cms_workspace(
            username^,
            roles_label^,
            primary_role^,
            csrf.token.copy(),
            active_rel.copy(),
            flash_msg^,
            search_query.copy(),
            req.virtual_root_path.copy(),
            visible^,
        ),
        body^,
    )
    var resp = render_html_response[type_of(page)](
        page,
        req.payload_allocator(),
        max_rb,
        status_code=status_code,
    )
    if csrf.set_cookie.byte_length() > 0:
        resp = resp^.add_header(String("set-cookie"), csrf.set_cookie.copy())
    return resp^.set_header(String("X-Mer-Renderer"), String("html"))


def _finish_batch_redirect(
    var cap: _RedirectCap, var affected: UInt64, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    _ = affected
    var loc, flash_msg = cap^.into_parts()
    var resp = MerResponse.redirect(loc, status_code=UInt16(303))
    if flash_msg.byte_length() > 0:
        resp = resp^.set_header(String("X-Mer-Flash"), flash_msg)
    return env.succeed[MerResponse, NoneType](resp^)


def _run_dbsession_batch_redirect(
    var batch: SqlBatch,
    dest: String,
    flash_msg: String,
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    """Execute write batch inside the active `mer_tm` Turso MVCC `BEGIN CONCURRENT` transaction."""
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        _ = batch^
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var batch_eff: Effect[UInt64, SqlError, CmsEnv]
    try:
        batch_eff = env.dbsession().batch(sql_c, batch^)
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)
    return lift_sql_effect(batch_eff^, mer_c).flat_map_once_with_storage[
        _RedirectCap, MerResponse, _finish_batch_redirect
    ](mer_c, _RedirectCap(dest, flash_msg))


def _query_all_nodes_after_csrf[
    Cont: def(var _QueryCsrfCap, var SqlRowSet, mut CmsEnv) thin -> Effect[
        MerResponse, MerError[NoneType], CmsEnv
    ]
](var search_query: String, var csrf: _CsrfBundle, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var stmt = stmt_list_all_nodes()
    return lift_sql_effect(
        env.sql_client().query_rows(sql_c, stmt^), mer_c
    ).flat_map_once_with_storage[_QueryCsrfCap, MerResponse, Cont](
        mer_c, _QueryCsrfCap(search_query, csrf^)
    )


def _with_csrf_and_all_nodes[
    Cont: def(var _QueryCsrfCap, var SqlRowSet, mut CmsEnv) thin -> Effect[
        MerResponse, MerError[NoneType], CmsEnv
    ]
](mut env: CmsEnv, search_query: String = String("")) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return _issue_csrf_if_authenticated(env).flat_map_once_with_storage[
        String, MerResponse, _query_all_nodes_after_csrf[Cont]
    ](mer_c, search_query.copy())


def _with_all_nodes_no_csrf[
    Cont: def(var String, var SqlRowSet, mut CmsEnv) thin -> Effect[
        MerResponse, MerError[NoneType], CmsEnv
    ]
](mut env: CmsEnv, search_query: String = String("")) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var stmt = stmt_list_all_nodes()
    return lift_sql_effect(
        env.sql_client().query_rows(sql_c, stmt^), mer_c
    ).flat_map_once_with_storage[String, MerResponse, Cont](
        mer_c, search_query.copy()
    )


def _validate_csrf_result_then_nodes[
    Apply: def(var _FormFields, var SqlRowSet, mut CmsEnv) thin -> Effect[
        MerResponse, MerError[NoneType], CmsEnv
    ]
](var fields: _FormFields, var valid: Bool, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    if not valid:
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].csrf_rejected(
                String("Antiforgery CSRF token verification failed")
            )
        )
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var stmt = stmt_list_all_nodes()
    var q_eff: Effect[SqlRowSet, SqlError, CmsEnv]
    try:
        q_eff = env.dbsession().query_rows(sql_c, stmt^)
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)
    return lift_sql_effect(q_eff^, mer_c).flat_map_once_with_storage[
        _FormFields, MerResponse, Apply
    ](mer_c, fields^)


def _csrf_form_then_nodes[
    Apply: def(var _FormFields, var SqlRowSet, mut CmsEnv) thin -> Effect[
        MerResponse, MerError[NoneType], CmsEnv
    ]
](var unused: NoneType, var form: MerFormParams, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    _ = unused
    var fields = _FormFields(
        _trim_ws(_opt_str(form.get_string("csrf_token"))),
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
    # Honor Layer-1 `identity_rs` `ProtectedRequestGrant` directly when minted!
    if env.mer_request().antiforgery_verified():
        return _validate_csrf_result_then_nodes[Apply](fields^, True, env)
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var id_c: EffectConstruction[IdentityError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        id_c = cms_identity_construction(env.memory())
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var hdrs = _collect_antiforgery_headers(
        env.mer_request(),
        include_csrf_header=True,
        override_csrf_token=fields.csrf_token,
    )
    return lift_identity_effect(
        env.identity().validate_antiforgery(id_c, hdrs^), mer_c
    ).flat_map_once_with_storage[
        _FormFields, MerResponse, _validate_csrf_result_then_nodes[Apply]
    ](
        mer_c, fields^
    )


def _with_csrf_form_and_nodes[
    Apply: def(var _FormFields, var SqlRowSet, mut CmsEnv) thin -> Effect[
        MerResponse, MerError[NoneType], CmsEnv
    ]
](mut env: CmsEnv) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return env.mer_request().read_form[NoneType, CmsEnv](
        CMS_FORM_POLICY
    ).flat_map_once_with_storage[
        NoneType, MerResponse, _csrf_form_then_nodes[Apply]
    ](
        mer_c, NoneType()
    )


# ---------------------------------------------------------------------------
# 2. Subscriber, Lazy Env-First Outer Tween & Lossless EXCVIEW (`404` & `403`)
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
    mut env: CmsEnv, next: MerEnvHandler[NoneType, CmsEnv]
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    """Lazy env-first Pyramid tween anchored under `INGRESS`, over `mer.retry`."""
    var inner = next(env)
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
    except mem_err:
        _ = inner^
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return inner^.map_with_storage[
        NoneType, MerResponse, _attach_cms_tween_header
    ](mer_c, NoneType())


def _render_error_view(
    mut req: MerRequest,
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
        var title = String(Int(code)) + String(" ") + String(heading)
        var body = CmsErrorBodyNode(
            code, String(heading), detail^, req.path()
        )
        var resp = _render_shell_for_request(
            req,
            String("error"),
            title,
            String(""),
            List[CmsNode](),
            body^,
            _CsrfBundle(String(""), String("")),
            status_code=code,
        )
        return req.succeed[MerResponse, NoneType, CmsEnv](
            resp^.set_header(String("X-Mer-Exception-View"), String(tag))
        )
    except mer_err:
        return req.fail[MerResponse, NoneType, CmsEnv](mer_err^)


def cms_notfound_view(
    mut req: MerRequest, var err: MerError[NoneType]
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _render_error_view(
        req, err^, UInt16(404), "Page Not Found", "notfound"
    )


def cms_forbidden_view(
    mut req: MerRequest, var err: MerError[NoneType]
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _render_error_view(
        req, err^, UInt16(403), "Access Forbidden", "forbidden"
    )


# ---------------------------------------------------------------------------
# 3. Home, Pyramid 2.0 Identity Auth (`remember`/`forget`) & Search Views
# ---------------------------------------------------------------------------


def _finish_home(
    var cap: _NodesCsrfCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var _q, csrf, all_nodes = cap^.into_parts()
    _ = _q^
    var recent_all: List[CmsRecentRev]
    try:
        recent_all = decode_recent_revisions(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var visible = _filter_visible(env.mer_request(), all_nodes)
    var top_nodes = list_children_of(Int64(0), visible)
    var vroot = env.mer_request().virtual_root_path.copy()
    var vis_recent = List[CmsRecentRev]()
    for i in range(len(recent_all)):
        if _can_req_view_node(
            env.mer_request(), recent_all[i].node_id, all_nodes
        ):
            var rv = recent_all[i].copy()
            rv.node_path = cms_node_path(rv.node_id, all_nodes, vroot)
            vis_recent.append(rv^)
    try:
        var body = CmsHomeBodyNode(
            top_nodes^, visible.copy(), vis_recent^, vroot^
        )
        var resp = _render_shell_for_request(
            env.mer_request(),
            String("home"),
            String("Workspace"),
            String(""),
            visible^,
            body^,
            csrf,
        )
        return env.succeed[MerResponse, NoneType](resp^)
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)


def _home_after_nodes(
    var cap: _QueryCsrfCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var q, csrf = cap^.into_parts()
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var stmt = stmt_recent_revisions(CMS_DASHBOARD_RECENT_LIMIT)
    return lift_sql_effect(
        env.sql_client().query_rows(sql_c, stmt^), mer_c
    ).flat_map_once_with_storage[_NodesCsrfCap, MerResponse, _finish_home](
        mer_c, _NodesCsrfCap(q, csrf^, all_nodes^)
    )


def home_view(
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_and_all_nodes[_home_after_nodes](env)


def _login_after_nodes(
    var cap: _QueryCsrfCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var _q, csrf = cap^.into_parts()
    _ = _q^
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var visible = _filter_visible(env.mer_request(), all_nodes)
    try:
        var resp = _render_shell_for_request(
            env.mer_request(),
            String("login"),
            String("Sign In"),
            String(""),
            visible^,
            CmsLoginBodyNode(),
            csrf,
        )
        return env.succeed[MerResponse, NoneType](resp^)
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)


def login_page_view(
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_and_all_nodes[_login_after_nodes](env)


def _render_invalid_login(
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    try:
        var resp = _render_shell_for_request(
            env.mer_request(),
            String("login"),
            String("Sign In"),
            String(""),
            List[CmsNode](),
            CmsLoginBodyNode(String("Invalid username or password.")),
            _CsrfBundle(String(""), String("")),
            status_code=UInt16(401),
        )
        return env.succeed[MerResponse, NoneType](resp^)
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)


def _login_after_remember(
    var user: String, var auth_headers: MerAuthHeaders, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var resp = MerResponse.redirect(
        String(CMS_ROUTES.path["wiki_index"]()), status_code=UInt16(303)
    )
    resp = auth_headers.apply_to(resp^).set_header(
        String("X-Mer-Flash"), String("Signed in as ") + user
    )
    return env.succeed[MerResponse, NoneType](resp^)


def _login_after_auth[
    Cfg: MerConfigSpec
](var user: String, var login_res: LoginResult, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    if not login_res.is_completed():
        _ = login_res^
        return _render_invalid_login(env)
    var completed = login_res.take_completed()
    _ = login_res^
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
    except mem_err:
        completed^.discard()
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return remember[Cfg, NoneType, CmsEnv, CompletedLogin](
        env, completed^
    ).flat_map_once_with_storage[String, MerResponse, _login_after_remember](
        mer_c, user^
    )


def _login_on_identity_error(
    cap: NoneType, var err: MerError[NoneType], mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    _ = cap
    var status = err.to_http_error().status_code
    if status == UInt16(400) or status == UInt16(401) or status == UInt16(403):
        _ = err^
        return _render_invalid_login(env)
    return env.fail[MerResponse, NoneType](err^)


def _login_after_form[
    Cfg: MerConfigSpec
](var unused: NoneType, var form: MerFormParams, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    _ = unused
    var user = _trim_ws(_opt_str(form.get_string("username")))
    var pw = _opt_str(form.get_string("password"))
    _ = form^
    if user.byte_length() == 0 or pw.byte_length() == 0:
        return _render_invalid_login(env)
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var id_c: EffectConstruction[IdentityError, CmsEnv]
    var secret_pw: SecretBytes
    try:
        mer_c = env.effect_construction[NoneType]()
        id_c = cms_identity_construction(env.memory())
        secret_pw = SecretBytes.from_region_str(
            env.mer_request().payload_allocator(), pw
        )
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var login_eff = lift_identity_effect(
        env.identity().login(id_c, user, secret_pw^), mer_c
    )
    return (
        login_eff^.flat_map_once_with_storage[
            String, MerResponse, _login_after_auth[Cfg]
        ](mer_c, user^)
        .catch_all_with_storage[NoneType, _login_on_identity_error](
            mer_c, NoneType()
        )
    )


def login_submit_view[
    Cfg: MerConfigSpec
](mut env: CmsEnv) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return env.mer_request().read_form[NoneType, CmsEnv](
        CMS_FORM_POLICY
    ).flat_map_once_with_storage[NoneType, MerResponse, _login_after_form[Cfg]](
        mer_c, NoneType()
    )


def _logout_after_forget(
    var cap: NoneType, var auth_headers: MerAuthHeaders, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    _ = cap
    var resp = MerResponse.redirect(
        String(CMS_ROUTES.path["login"]()), status_code=UInt16(303)
    )
    resp = auth_headers.apply_to(resp^)
    return env.succeed[MerResponse, NoneType](resp^)


def _logout_after_csrf[
    Cfg: MerConfigSpec
](var cap: NoneType, var valid: Bool, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    _ = cap
    if not valid:
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].csrf_rejected(
                String("Antiforgery CSRF token verification failed")
            )
        )
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return forget[Cfg, NoneType, CmsEnv](env).flat_map_once_with_storage[
        NoneType, MerResponse, _logout_after_forget
    ](mer_c, NoneType())


def _logout_after_form[
    Cfg: MerConfigSpec
](var cap: NoneType, var form: MerFormParams, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    _ = cap
    var form_csrf = _trim_ws(_opt_str(form.get_string("csrf_token")))
    _ = form^
    if env.mer_request().antiforgery_verified():
        return _logout_after_csrf[Cfg](NoneType(), True, env)
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var id_c: EffectConstruction[IdentityError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        id_c = cms_identity_construction(env.memory())
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var hdrs = _collect_antiforgery_headers(
        env.mer_request(),
        include_csrf_header=True,
        override_csrf_token=form_csrf,
    )
    return lift_identity_effect(
        env.identity().validate_antiforgery(id_c, hdrs^), mer_c
    ).flat_map_once_with_storage[
        NoneType, MerResponse, _logout_after_csrf[Cfg]
    ](
        mer_c, NoneType()
    )


def logout_submit_view[
    Cfg: MerConfigSpec
](mut env: CmsEnv) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return env.mer_request().read_form[NoneType, CmsEnv](
        CMS_FORM_POLICY
    ).flat_map_once_with_storage[
        NoneType, MerResponse, _logout_after_form[Cfg]
    ](
        mer_c, NoneType()
    )


def _finish_search[
    AsJson: Bool
](var cap: _NodesCsrfCap, var rows: SqlRowSet, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    var query, csrf, all_nodes = cap^.into_parts()
    var matched: List[CmsNode]
    try:
        matched = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var visible = _filter_visible(env.mer_request(), all_nodes)
    var vroot = env.mer_request().virtual_root_path.copy()
    var hits = List[CmsSearchHit]()
    for i in range(len(matched)):
        if _can_req_view_node(env.mer_request(), matched[i].id, all_nodes):
            hits.append(
                CmsSearchHit(
                    matched[i].copy(),
                    cms_node_path(matched[i].id, all_nodes, vroot),
                )
            )
    try:
        comptime if AsJson:
            var max_rb = _resolve_max_render_bytes(env.mer_request())
            var resp = render_writable_json[CmsSearchJson, NoneType](
                CmsSearchJson(query.copy(), hits^),
                env.mer_request().construction_memory(),
                env.mer_request().payload_allocator(),
                max_rb,
            )
            return env.succeed[MerResponse, NoneType](
                resp^.set_header(String("X-Mer-Renderer"), String("json"))
            )
        else:
            var body = CmsSearchBodyNode(query.copy(), hits^)
            var resp = _render_shell_for_request(
                env.mer_request(),
                String("search"),
                String("Search"),
                String(""),
                visible^,
                body^,
                csrf,
                search_query=query,
            )
            return env.succeed[MerResponse, NoneType](resp^)
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)


def _search_html_after_nodes(
    var cap: _QueryCsrfCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var query, csrf = cap^.into_parts()
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var stmt = (
        stmt_search_nodes(query) if query.byte_length()
        > 0 else stmt_list_all_nodes()
    )
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        _ = stmt^
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return lift_sql_effect(
        env.sql_client().query_rows(sql_c, stmt^), mer_c
    ).flat_map_once_with_storage[
        _NodesCsrfCap, MerResponse, _finish_search[False]
    ](
        mer_c, _NodesCsrfCap(query, csrf^, all_nodes^)
    )


def _search_json_after_nodes(
    var query: String, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var stmt = (
        stmt_search_nodes(query) if query.byte_length()
        > 0 else stmt_list_all_nodes()
    )
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        _ = stmt^
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return lift_sql_effect(
        env.sql_client().query_rows(sql_c, stmt^), mer_c
    ).flat_map_once_with_storage[
        _NodesCsrfCap, MerResponse, _finish_search[True]
    ](
        mer_c,
        _NodesCsrfCap(query, _CsrfBundle(String(""), String("")), all_nodes^),
    )


def _extract_q(req: MerRequest) raises MerError[NoneType] -> String:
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
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var q: String
    try:
        q = _extract_q(env.mer_request())
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)
    return _with_csrf_and_all_nodes[_search_html_after_nodes](env, q)


def search_json_view(
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var q: String
    try:
        q = _extract_q(env.mer_request())
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)
    return _with_all_nodes_no_csrf[_search_json_after_nodes](env, q)


# ---------------------------------------------------------------------------
# 4. Wiki Read MultiViews (`index`, `HTML`, `Markdown`, `JSON`, `@@edit`, `@@history`)
# ---------------------------------------------------------------------------


def _wiki_index_after_nodes(
    var cap: _QueryCsrfCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var _q, csrf = cap^.into_parts()
    _ = _q^
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var visible = _filter_visible(env.mer_request(), all_nodes)
    var can_edit = env.mer_request().has_permission(String("edit")).is_allowed()
    var vroot = env.mer_request().virtual_root_path.copy()
    try:
        var body = CmsWikiIndexBodyNode(
            list_children_of(Int64(0), visible),
            visible.copy(),
            vroot^,
            can_edit,
            csrf.token.copy(),
        )
        var resp = _render_shell_for_request(
            env.mer_request(),
            String("wiki"),
            String("Wiki"),
            String(""),
            visible^,
            body^,
            csrf,
        )
        return env.succeed[MerResponse, NoneType](resp^)
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)


def wiki_index_view(
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_and_all_nodes[_wiki_index_after_nodes](env)


def _wiki_html_or_edit_after_nodes[
    IsEdit: Bool
](var cap: _QueryCsrfCap, var rows: SqlRowSet, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    var _q, csrf = cap^.into_parts()
    _ = _q^
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var node_id = _current_node_id(env.mer_request())
    var node_opt = find_node_by_id(node_id, all_nodes)
    guard case .some(ref node) = node_opt else:
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].not_found(String("Wiki page not found"))
        )
    var vroot = env.mer_request().virtual_root_path.copy()
    var path = cms_node_path(node.id, all_nodes, vroot)
    var visible = _filter_visible(env.mer_request(), all_nodes)
    var lineage = build_node_lineage(node.id, all_nodes)
    var rel = cms_rel_path_from_lineage(lineage)
    try:
        comptime if IsEdit:
            var edit_action = cms_node_view_path(
                node.id, all_nodes, "@@edit", vroot
            )
            var edit_body = CmsEditBodyNode(
                node.copy(), path^, edit_action^, csrf.token.copy()
            )
            var resp = _render_shell_for_request(
                env.mer_request(),
                String("edit"),
                String("Edit ") + node.title,
                rel,
                visible^,
                edit_body^,
                csrf,
            )
            return env.succeed[MerResponse, NoneType](
                resp^.set_header(String("X-Mer-View"), String("edit"))
            )
        else:
            var node_acl = build_acl_lineage_child_to_root(lineage)
            var can_edit = env.mer_request().has_permission(
                String("edit"), node_acl
            ).is_allowed()
            var can_del = env.mer_request().has_permission(
                String("delete"), node_acl
            ).is_allowed()
            var body = CmsWikiNodeBodyNode(
                node.copy(),
                path^,
                lineage^,
                list_children_of(node.id, visible),
                visible.copy(),
                vroot^,
                can_edit,
                can_del,
                csrf.token.copy(),
            )
            var resp = _render_shell_for_request(
                env.mer_request(),
                String("wiki"),
                node.title,
                rel,
                visible^,
                body^,
                csrf,
            )
            return env.succeed[MerResponse, NoneType](resp^)
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)


def _wiki_markdown_after_nodes[
    Cfg: MerConfigSpec
](var _q: String, var rows: SqlRowSet, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    _ = _q^
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var node_id = _current_node_id(env.mer_request())
    var node_opt = find_node_by_id(node_id, all_nodes)
    guard case .some(ref node) = node_opt else:
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].not_found(String("Wiki page not found"))
        )
    var vroot = env.mer_request().virtual_root_path.copy()
    var path = cms_node_path(node.id, all_nodes, vroot)
    try:
        var max_rb = _resolve_max_render_bytes(env.mer_request())
        var resp = render_to_response_for_config[
            Cfg, "markdown", MarkdownRenderer
        ](
            MarkdownRenderer(),
            CmsMarkdownDoc(node.copy(), path^),
            env.mer_request(),
            MerSubscriberRegistry(),
            max_rb,
            node.kind,
        )
        return env.succeed[MerResponse, NoneType](resp^)
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)


def _wiki_json_after_nodes[
    Cfg: MerConfigSpec
](var _q: String, var rows: SqlRowSet, mut env: CmsEnv) -> Effect[
    MerResponse, MerError[NoneType], CmsEnv
]:
    _ = _q^
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var node_id = _current_node_id(env.mer_request())
    var node_opt = find_node_by_id(node_id, all_nodes)
    guard case .some(ref node) = node_opt else:
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].not_found(String("Wiki page not found"))
        )
    var vroot = env.mer_request().virtual_root_path.copy()
    var path = cms_node_path(node.id, all_nodes, vroot)
    try:
        var max_rb = _resolve_max_render_bytes(env.mer_request())
        var ev = BeforeRenderEvent(
            renderer_name=String("json"),
            route_name=env.mer_request().matched_route_name(),
            view_name=env.mer_request().view_name,
            context_kind=node.kind,
        )
        notify_configured_before_render[Cfg](ev)
        var site = String("Mer Traversal CMS")
        if case .some(ref s) = ev.globals.get(String("site_name")):
            site = s.copy()
        var resp = render_writable_json[CmsPageJson, NoneType](
            CmsPageJson(node.copy(), path^, vroot^, site^),
            env.mer_request().construction_memory(),
            env.mer_request().payload_allocator(),
            max_rb,
        )
        return env.succeed[MerResponse, NoneType](
            resp^.set_header(String("X-Mer-Renderer"), String("json"))
        )
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)


def wiki_html_view(
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_and_all_nodes[_wiki_html_or_edit_after_nodes[False]](env)


def wiki_markdown_view[
    Cfg: MerConfigSpec
](mut env: CmsEnv) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_all_nodes_no_csrf[_wiki_markdown_after_nodes[Cfg]](env)


def wiki_json_view[
    Cfg: MerConfigSpec
](mut env: CmsEnv) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_all_nodes_no_csrf[_wiki_json_after_nodes[Cfg]](env)


def wiki_edit_get_view(
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_and_all_nodes[_wiki_html_or_edit_after_nodes[True]](env)


def _finish_history(
    var cap: _NodesCsrfCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var _q, csrf, all_nodes = cap^.into_parts()
    _ = _q^
    var revs: List[CmsRevision]
    try:
        revs = decode_revisions(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var node_id = _current_node_id(env.mer_request())
    var node_opt = find_node_by_id(node_id, all_nodes)
    guard case .some(ref node) = node_opt else:
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].not_found(String("Wiki page not found"))
        )
    var visible = _filter_visible(env.mer_request(), all_nodes)
    var lineage = build_node_lineage(node.id, all_nodes)
    var rel = cms_rel_path_from_lineage(lineage)
    var vroot = env.mer_request().virtual_root_path.copy()
    var path = cms_node_path(node.id, all_nodes, vroot)
    var restore_action = cms_node_view_path(
        node.id, all_nodes, "@@restore", vroot
    )
    var node_acl = build_acl_lineage_child_to_root(lineage)
    var can_edit = env.mer_request().has_permission(
        String("edit"), node_acl
    ).is_allowed()
    try:
        var hist_body = CmsHistoryBodyNode(
            node.copy(),
            path^,
            restore_action^,
            revs^,
            can_edit,
            csrf.token.copy(),
        )
        var resp = _render_shell_for_request(
            env.mer_request(),
            String("history"),
            String("History: ") + node.title,
            rel,
            visible^,
            hist_body^,
            csrf,
        )
        return env.succeed[MerResponse, NoneType](resp^)
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)


def _history_after_nodes(
    var cap: _QueryCsrfCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var q, csrf = cap^.into_parts()
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var stmt = stmt_revisions_for_node(_current_node_id(env.mer_request()))
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        _ = stmt^
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return lift_sql_effect(
        env.sql_client().query_rows(sql_c, stmt^), mer_c
    ).flat_map_once_with_storage[_NodesCsrfCap, MerResponse, _finish_history](
        mer_c, _NodesCsrfCap(q, csrf^, all_nodes^)
    )


def wiki_history_view(
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_and_all_nodes[_history_after_nodes](env)


# ---------------------------------------------------------------------------
# 5. CSRF-Protected `mer_tm` (`env.dbsession()`) Turso MVCC Mutations
# ---------------------------------------------------------------------------


def _apply_edit(
    var f: _FormFields, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var node_id = _current_node_id(env.mer_request())
    var node_opt = find_node_by_id(node_id, all_nodes)
    guard case .some(ref node) = node_opt else:
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].not_found(String("Wiki page not found"))
        )
    var title = (
        f.title.copy() if f.title.byte_length() > 0 else node.title.copy()
    )
    var acl = (
        f.acl_preset.copy() if f.acl_preset.byte_length()
        > 0 else node.acl_preset.copy()
    )
    if not is_valid_acl_preset(acl):
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].http(
                HttpError.bad_request(String("Invalid acl_preset"))
            )
        )
    var published = node.published if f.published_str.byte_length() == 0 else (
        f.published_str == "1"
        or f.published_str == "true"
        or f.published_str == "on"
    )
    var author = _opt_str(env.mer_request().authenticated_userid())
    if author.byte_length() == 0:
        author = String("editor")
    var note = f.note.copy() if f.note.byte_length() > 0 else String(
        "Updated via editor"
    )
    var next_rev = node.current_rev + Int64(1)
    var dest = cms_node_path(
        node.id, all_nodes, env.mer_request().virtual_root_path
    )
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
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    return _run_dbsession_batch_redirect(
        batch^, dest, String("Saved rev #") + String(next_rev), env
    )


def _apply_new(
    var f: _FormFields, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    if not is_valid_slug(f.slug):
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].http(
                HttpError.bad_request(String("Invalid slug"))
            )
        )
    if f.title.byte_length() == 0:
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].http(
                HttpError.bad_request(String("Title is required"))
            )
        )
    var kind = f.kind.copy() if f.kind.byte_length() > 0 else String("page")
    if not is_valid_kind(kind):
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].http(
                HttpError.bad_request(String("Invalid kind"))
            )
        )
    var acl = f.acl_preset.copy() if f.acl_preset.byte_length() > 0 else String(
        "public"
    )
    if not is_valid_acl_preset(acl):
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].http(
                HttpError.bad_request(String("Invalid acl_preset"))
            )
        )
    var parent_id = _current_node_id(env.mer_request())
    if Bool(find_child_by_slug(parent_id, f.slug, all_nodes)):
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].http(
                HttpError.conflict(String("Duplicate sibling slug"))
            )
        )
    var author = _opt_str(env.mer_request().authenticated_userid())
    if author.byte_length() == 0:
        author = String("editor")
    var body_md = f.body_md.copy() if f.body_md.byte_length() > 0 else String(
        "# "
    ) + f.title + String("\n\nNew wiki content.")
    var summary = (
        f.summary.copy() if f.summary.byte_length() > 0 else f.title.copy()
    )
    var dest = cms_child_path(
        parent_id, f.slug, all_nodes, env.mer_request().virtual_root_path
    )
    var batch: SqlBatch
    try:
        batch = build_create_node_batch(
            parent_id,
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
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    return _run_dbsession_batch_redirect(
        batch^, dest, String("Created ") + f.title, env
    )


def _apply_restore_row(
    var cap: _RestoreCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var node, dest, target_rev = cap^.into_parts()
    var revs: List[CmsRevision]
    try:
        revs = decode_revisions(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    if len(revs) == 0:
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].not_found(String("Revision not found"))
        )
    var author = _opt_str(env.mer_request().authenticated_userid())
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
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    return _run_dbsession_batch_redirect(
        batch^, dest, String("Restored rev #") + String(target_rev), env
    )


def _apply_restore(
    var f: _FormFields, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var node_id = _current_node_id(env.mer_request())
    var node_opt = find_node_by_id(node_id, all_nodes)
    guard case .some(ref node) = node_opt else:
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].not_found(String("Wiki page not found"))
        )
    var target_rev = _parse_i64_or(f.rev_num_str, Int64(0))
    if target_rev <= Int64(0):
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].http(
                HttpError.bad_request(String("Valid rev_num required"))
            )
        )
    var dest = cms_node_path(
        node.id, all_nodes, env.mer_request().virtual_root_path
    )
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var stmt = stmt_revision_by_num(node.id, target_rev)
    var q_eff: Effect[SqlRowSet, SqlError, CmsEnv]
    try:
        q_eff = env.dbsession().query_rows(sql_c, stmt^)
    except mer_err:
        return env.fail[MerResponse, NoneType](mer_err^)
    return lift_sql_effect(q_eff^, mer_c).flat_map_once_with_storage[
        _RestoreCap, MerResponse, _apply_restore_row
    ](mer_c, _RestoreCap(node, dest, target_rev))


def _apply_delete(
    var f: _FormFields, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    _ = f^
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    _ = rows^
    var node_id = _current_node_id(env.mer_request())
    var node_opt = find_node_by_id(node_id, all_nodes)
    guard case .some(ref node) = node_opt else:
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].not_found(String("Wiki page not found"))
        )
    var parent_dest = cms_node_path(
        node.parent_id, all_nodes, env.mer_request().virtual_root_path
    )
    var batch: SqlBatch
    try:
        batch = build_delete_subtree_batch(node.id, all_nodes)
    except sql_err:
        return env.fail[MerResponse, NoneType](
            sql_err_to_mer(NoneType(), sql_err)
        )
    return _run_dbsession_batch_redirect(
        batch^, parent_dest, String("Deleted ") + node.title, env
    )


def wiki_edit_post_view(
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_form_and_nodes[_apply_edit](env)


def wiki_new_post_view(
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_form_and_nodes[_apply_new](env)


def wiki_restore_post_view(
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_form_and_nodes[_apply_restore](env)


def wiki_delete_post_view(
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    return _with_csrf_form_and_nodes[_apply_delete](env)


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
    return env.fail[CmsStreamFeedSlotNode, NoneType](err^)


def _slot_from_recent(
    var cap: _StreamSlotCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv]:
    var id, virtual_root, all_nodes = cap^.into_parts()
    var recent_all: List[CmsRecentRev]
    try:
        recent_all = decode_recent_revisions(rows)
    except sql_err:
        _ = rows^
        return _fail_slot(env, sql_err_to_mer(NoneType(), sql_err))
    _ = rows^
    var vis = List[CmsRecentRev]()
    for i in range(len(recent_all)):
        if can_identity_view_node(id, recent_all[i].node_id, all_nodes):
            var rv = recent_all[i].copy()
            rv.node_path = cms_node_path(rv.node_id, all_nodes, virtual_root)
            vis.append(rv^)
    return env.succeed[CmsStreamFeedSlotNode, NoneType](
        CmsStreamFeedSlotNode(vis^)
    )


def _slot_after_nodes(
    var init_cap: _StreamInitCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv]:
    var id, virtual_root = init_cap^.into_parts()
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return _fail_slot(env, sql_err_to_mer(NoneType(), sql_err))
    _ = rows^
    var stmt = stmt_recent_revisions(CMS_STREAM_FEED_LIMIT)
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        _ = stmt^
        return Effect[
            CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv
        ].refused(mem_err^, mer_on_memory_error[NoneType])
    return lift_sql_effect(
        env.sql_client().query_rows(sql_c, stmt^), mer_c
    ).flat_map_once_with_storage[
        _StreamSlotCap, CmsStreamFeedSlotNode, _slot_from_recent
    ](
        mer_c, _StreamSlotCap(id^, virtual_root, all_nodes^)
    )


def _start_stream_slot(
    var init_cap: _StreamInitCap, var unused: NoneType, mut env: CmsEnv
) -> Effect[CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv]:
    _ = unused
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = env.effect_construction[NoneType]()
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        return Effect[
            CmsStreamFeedSlotNode, MerError[NoneType], CmsEnv
        ].refused(mem_err^, mer_on_memory_error[NoneType])
    var stmt = stmt_list_all_nodes()
    return lift_sql_effect(
        env.sql_client().query_rows(sql_c, stmt^), mer_c
    ).flat_map_once_with_storage[
        _StreamInitCap, CmsStreamFeedSlotNode, _slot_after_nodes
    ](
        mer_c, init_cap^
    )


def stream_view(
    mut env: CmsEnv,
) -> Effect[MerResponse, MerError[NoneType], CmsEnv]:
    guard case .some(conn) = env.mer_request().connection() else:
        return env.fail[MerResponse, NoneType](
            MerError[NoneType].config(
                String("GET /stream requires a live ASGI HTTP connection")
            )
        )
    var eff_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var pay: RegionAllocator
    try:
        eff_c = env.effect_construction[NoneType]()
        pay = env.mer_request().payload_allocator().try_clone()
    except mem_err:
        return Effect[MerResponse, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var id = env.mer_request().identity()
    var page = thread(
        cms_document(
            String("Live SQL Revision Feed"),
            _opt_str(env.mer_request().nonce()),
            page_id=String("stream"),
        ),
        cms_stream_shell,
        frag[
            h1(cls="cms-page-title")["Live SQL Revision Feed"],
            CmsStreamSuspenseHost(),
        ],
    )
    var init_cap = _StreamInitCap(id^, env.mer_request().virtual_root_path)
    var slot_effect = (
        Effect[NoneType, MerError[NoneType], CmsEnv]
        .from_result_once_with_storage(
            eff_c, Outcome[NoneType, MerError[NoneType]].success(NoneType())
        )
        .flat_map_once_with_storage[
            _StreamInitCap, CmsStreamFeedSlotNode, _start_stream_slot
        ](eff_c, init_cap^)
    )
    var handle = HttpResponseHandle[HttpPhase.unstarted].begin(conn)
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
