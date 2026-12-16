"""Async SQL resource traversal (`SqlCmsRootFactory`), signed-cookie ACL security policy
(`CmsSecurityPolicy`), and embedded Vite static asset source (`CmsStaticAssets`).
"""

from std.collections.string import StringSpan
from effect import Effect, EffectConstruction, Outcome
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiScope, HasAsgiPayloadMemory, HasAsgiRequest
from effect_sql import OneShotStatement, SqlError, SqlRowSet
from mer import (
    ACLHelper,
    ALL_PERMISSIONS,
    Authenticated,
    DENY_ALL,
    EmbeddedViteAssets,
    Everyone,
    MerAclAce,
    MerEffectCallableRootFactory,
    MerError,
    MerIdentity,
    MerPermissionResult,
    MerRequest,
    MerResponse,
    MerSecurityPolicy,
    MerSession,
    MerStaticAssetSource,
    SAMESITE_LAX,
    SignedCookieSessionCodec,
    SignedCookieSessionConfig,
    ViteAssetPolicy,
    mer_on_asgi_error,
    mer_on_memory_error,
    serve_vite_effect,
)
from mer.session.signed_cookie import base64url_encode, hmac_sha256
from mer.traversal import (
    VH_ROOT_HEADER,
    extract_hybrid_traverse_path_from_request,
)
from .db import (
    CmsEnv,
    CmsNode,
    build_node_lineage,
    cms_sql_construction,
    decode_nodes,
    find_child_by_slug,
    lift_sql_effect,
    sql_err_to_mer,
    stmt_list_all_nodes,
)

comptime CMS_SESSION_COOKIE_NAME: StaticString = StaticString("mer_cms_session")
comptime CMS_SESSION_SECRET: StaticString = StaticString(
    "mer-traversal-cms-hmac-sha256-session-key-v1"
)
comptime CMS_MAX_COOKIE_BYTES: Int = 4096
comptime CMS_VITE_LOOKUP_SYMBOL: StaticString = StaticString(
    "cms_vite_asset_lookup"
)
comptime CMS_STATIC_PREFIX: StaticString = StaticString("/static/")
comptime CMS_STATIC_LOGICAL_CC: StaticString = StaticString(
    "public, max-age=3600"
)
comptime CMS_STATIC_IMMUTABLE_CC: StaticString = StaticString(
    "public, max-age=31536000, immutable"
)
comptime CMS_NODE_ID_KEY: StaticString = StaticString("_cms_node_id")


def _static_secret_bytes() -> List[UInt8]:
    var raw = CMS_SESSION_SECRET.as_bytes()
    var out = List[UInt8](capacity=len(raw))
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def cms_session_codec() -> SignedCookieSessionCodec:
    var cfg = SignedCookieSessionConfig(
        cookie_name=String(CMS_SESSION_COOKIE_NAME),
        secret_key=_static_secret_bytes(),
        max_cookie_bytes=CMS_MAX_COOKIE_BYTES,
        path=String("/"),
        secure=False,
        http_only=True,
        same_site=SAMESITE_LAX,
    )
    return SignedCookieSessionCodec(cfg^)


def derive_cms_csrf_token(subject: String) -> String:
    var key = _static_secret_bytes()
    var msg = String("cms-csrf-v1:") + subject
    var mac = hmac_sha256(Span(key), msg.as_bytes())
    return base64url_encode(Span(mac))


def load_cms_session(req: MerRequest[CmsEnv]) -> MerSession:
    return cms_session_codec().load_from_request(req)


def save_cms_session(
    session: MerSession, mut resp: MerResponse
) raises MerError[NoneType]:
    cms_session_codec().save_to_response[NoneType](session, resp)


def authenticate_demo_user(
    username: String, password: String
) -> Optional[Tuple[String, String]]:
    if username == "editor" and password == "editor-demo":
        return (String("editor"), String("editor"))
    if username == "admin" and password == "admin-demo":
        return (String("admin"), String("admin,editor"))
    if username == "viewer" and password == "viewer-demo":
        return (String("viewer"), String("viewer"))
    return None


def split_csv_roles(roles_csv: String) -> List[String]:
    var out = List[String]()
    var raw = roles_csv.as_bytes()
    var start = 0
    for i in range(len(raw) + 1):
        if i == len(raw) or raw[i] == UInt8(ord(",")):
            if i > start:
                out.append(String(StringSpan(unsafe_from_utf8=raw[start:i])))
            start = i + 1
    return out^


def roles_for_userid(userid: String) -> List[String]:
    if userid == "admin":
        return split_csv_roles(String("admin,editor"))
    if userid == "editor":
        return split_csv_roles(String("editor"))
    if userid == "viewer":
        return split_csv_roles(String("viewer"))
    return List[String]()


def identity_from_session(session: MerSession) -> MerIdentity:
    var uid_opt = session.principal_id()
    guard case .some(ref uid) = uid_opt else:
        return MerIdentity.anonymous()
    if uid.byte_length() == 0:
        return MerIdentity.anonymous()
    var roles_csv = session.get_or(String("roles"), String(""))
    var roles = split_csv_roles(
        roles_csv
    ) if roles_csv.byte_length() > 0 else roles_for_userid(uid)
    return MerIdentity.authenticated_user(uid, roles=roles^)


def identity_has_role(id: MerIdentity, role: String) -> Bool:
    var target = String("role:") + role
    var principals = id.effective_principals()
    for i in range(len(principals)):
        if principals[i] == target:
            return True
    return False


def root_cms_acl() -> List[MerAclAce]:
    var acl = List[MerAclAce](capacity=3)
    acl.append(MerAclAce.allow(String(Everyone), String("view")))
    acl.append(MerAclAce.allow(String("role:editor"), String("edit")))
    acl.append(MerAclAce.allow(String("role:admin"), String(ALL_PERMISSIONS)))
    return acl^


def acl_for_preset(preset: String) -> List[MerAclAce]:
    var acl = List[MerAclAce]()
    if preset == "admin_only":
        acl.append(
            MerAclAce.allow(String("role:admin"), String(ALL_PERMISSIONS))
        )
        acl.append(DENY_ALL)
    elif preset == "members":
        acl.append(MerAclAce.allow(String(Authenticated), String("view")))
        acl.append(MerAclAce.allow(String("role:editor"), String("edit")))
        acl.append(
            MerAclAce.allow(String("role:admin"), String(ALL_PERMISSIONS))
        )
        acl.append(DENY_ALL)
    return acl^


def build_acl_lineage_child_to_root(
    lineage_root_to_child: List[CmsNode],
) -> List[List[MerAclAce]]:
    var out = List[List[MerAclAce]](capacity=len(lineage_root_to_child) + 1)
    var i = len(lineage_root_to_child)
    while i > 0:
        i -= 1
        var preset_acl = acl_for_preset(lineage_root_to_child[i].acl_preset)
        if len(preset_acl) > 0:
            out.append(preset_acl^)
    out.append(root_cms_acl())
    return out^


def can_identity_view_node(
    id: MerIdentity, node_id: Int64, all_nodes: List[CmsNode]
) -> Bool:
    var acl_lineage = build_acl_lineage_child_to_root(
        build_node_lineage(node_id, all_nodes)
    )
    return ACLHelper.permits(
        acl_lineage, id.effective_principals(), String("view")
    ).is_allowed()


struct CmsSecurityPolicy(
    Copyable, Defaultable, MerSecurityPolicy, Movable, UnsafeAuditedCapture
):
    comptime Env = CmsEnv

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def __init__(out self, *, copy: Self):
        pass

    def identity(self, req: MerRequest[Self.Env]) -> MerIdentity:
        return identity_from_session(load_cms_session(req))

    def authenticated_userid(
        self, req: MerRequest[Self.Env]
    ) -> Optional[String]:
        return self.identity(req).userid

    def permits(
        self,
        req: MerRequest[Self.Env],
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> MerPermissionResult:
        return ACLHelper.permits(
            acl_lineage, self.identity(req).effective_principals(), permission
        )

    def remember(self, mut resp: MerResponse, userid: String):
        var session = MerSession.empty()
        session.set_principal_id(Optional(userid.copy()))
        var roles = roles_for_userid(userid)
        var csv = String("")
        for i in range(len(roles)):
            if i > 0:
                csv += ","
            csv += roles[i]
        session.set(String("roles"), csv)
        session.set_csrf_token(derive_cms_csrf_token(userid))
        try:
            save_cms_session(session, resp)
        except:
            pass

    def forget(self, mut resp: MerResponse):
        var session = MerSession.empty()
        session.invalidate()
        try:
            save_cms_session(session, resp)
        except:
            pass


def _split_path_segments(path: String) -> List[String]:
    var out = List[String]()
    var raw = path.as_bytes()
    var start = 0
    for i in range(len(raw) + 1):
        if i == len(raw) or raw[i] == UInt8(ord("/")):
            if i > start:
                out.append(String(StringSpan(unsafe_from_utf8=raw[start:i])))
            start = i + 1
    return out^


def _normalize_vhm_root(raw: String) -> String:
    var b = raw.as_bytes()
    var s = 0
    var e = len(b)
    while s < e and (b[s] == UInt8(32) or b[s] == UInt8(9)):
        s += 1
    while e > s and (b[e - 1] == UInt8(32) or b[e - 1] == UInt8(9)):
        e -= 1
    while e > s + 1 and b[e - 1] == UInt8(ord("/")):
        e -= 1
    if s >= e:
        return String("")
    var trimmed = String(StringSpan(unsafe_from_utf8=b[s:e]))
    return trimmed^ if b[s] == UInt8(ord("/")) else String("/") + trimmed


struct _TraverseResolveCap(Movable, UnsafeAuditedCapture):
    var req: MerRequest[CmsEnv]
    var trav_path: String
    var vhm_root: String

    @staticmethod
    def audit_capture():
        MerRequest[CmsEnv].audit_capture()

    def __init__(
        out self,
        var req: MerRequest[CmsEnv],
        trav_path: String,
        vhm_root: String,
    ):
        self.req = req^
        self.trav_path = trav_path.copy()
        self.vhm_root = vhm_root.copy()

    def into_parts(deinit self) -> Tuple[MerRequest[CmsEnv], String, String]:
        return (self.req^, self.trav_path^, self.vhm_root^)


def _succeed_request(
    var req: MerRequest[CmsEnv],
) -> Effect[MerRequest[CmsEnv], MerError[NoneType], CmsEnv]:
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mer_c = req.effect_construction[NoneType]()
    except mem_err:
        _ = req^
        return Effect[MerRequest[CmsEnv], MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return Effect[
        MerRequest[CmsEnv], MerError[NoneType], CmsEnv
    ].from_result_once_with_storage(
        mer_c, Outcome[MerRequest[CmsEnv], MerError[NoneType]].success(req^)
    )


def _finish_sql_traversal(
    var cap: _TraverseResolveCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerRequest[CmsEnv], MerError[NoneType], CmsEnv]:
    _ = env
    var req, trav_path, vhm_root = cap^.into_parts()
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return req.fail[MerRequest[CmsEnv], NoneType](
            sql_err_to_mer(NoneType(), sql_err^)
        )
    _ = rows^

    var segs = _split_path_segments(trav_path)
    var idx = 1 if (len(segs) > 0 and segs[0] == "wiki") else 0
    var cur_parent = Int64(0)
    var lineage = List[CmsNode]()
    var traversed = List[String]()
    var view_name = String("")
    var subpath = List[String]()

    while idx < len(segs):
        var seg = segs[idx].copy()
        var sb = seg.as_bytes()
        if (
            len(sb) >= 2
            and sb[0] == UInt8(ord("@"))
            and sb[1] == UInt8(ord("@"))
        ):
            view_name = String(StringSpan(unsafe_from_utf8=sb[2:]))
            idx += 1
            while idx < len(segs):
                subpath.append(segs[idx].copy())
                idx += 1
            break
        var child_opt = find_child_by_slug(cur_parent, seg, all_nodes)
        guard case .some(ref child) = child_opt else:
            return req.fail[MerRequest[CmsEnv], NoneType](
                MerError[NoneType].not_found(
                    String("Wiki page not found: ") + seg
                )
            )
        cur_parent = child.id
        lineage.append(child.copy())
        traversed.append(child.slug.copy())
        idx += 1

    req.traversed = traversed^
    req.view_name = view_name^
    req.subpath = subpath^
    req.virtual_root_path = vhm_root^
    req.context_type_name = String("CmsNode")
    req.set_context_acl_lineage(build_acl_lineage_child_to_root(lineage))
    req.set_matchdict_entry(String(CMS_NODE_ID_KEY), String(cur_parent))
    return _succeed_request(req^)


def _run_sql_traversal_with_env(
    var cap: _TraverseResolveCap, var unused: NoneType, mut env: CmsEnv
) -> Effect[MerRequest[CmsEnv], MerError[NoneType], CmsEnv]:
    _ = unused
    var req, trav_path, vhm_root = cap^.into_parts()
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = req.effect_construction[NoneType]()
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        return req.fail[MerRequest[CmsEnv], NoneType](
            MerError[NoneType].from_memory(mem_err)
        )
    var stmt: OneShotStatement
    try:
        stmt = stmt_list_all_nodes()
    except sql_err:
        return req.fail[MerRequest[CmsEnv], NoneType](
            sql_err_to_mer(NoneType(), sql_err^)
        )
    var next_cap = _TraverseResolveCap(req^, trav_path, vhm_root)
    return lift_sql_effect(
        env.sql_client().query_rows(sql_c, stmt^), mer_c
    ).flat_map_once_with_storage[
        _TraverseResolveCap, MerRequest[CmsEnv], _finish_sql_traversal
    ](
        mer_c, next_cap^
    )


struct SqlCmsRootFactory(MerEffectCallableRootFactory):
    comptime Err = NoneType
    comptime Env = CmsEnv

    @staticmethod
    def traverse_request(
        var req: MerRequest[CmsEnv],
    ) -> Effect[MerRequest[CmsEnv], MerError[NoneType], CmsEnv]:
        var session = load_cms_session(req)
        var uid_opt = session.principal_id()
        if case .some(ref uid) = uid_opt:
            if uid.byte_length() > 0:
                req.principal_id = uid.copy()
        if session.has_csrf_token():
            req.set_expected_csrf_token(session.csrf_token())

        var vhm_root = String("")
        if case .some(ref vh) = req.header(VH_ROOT_HEADER):
            vhm_root = _normalize_vhm_root(vh)
        req.virtual_root_path = vhm_root.copy()

        if req.matched_route_name() != "wiki_traverse":
            var root_lineage = List[List[MerAclAce]](capacity=1)
            root_lineage.append(root_cms_acl())
            req.set_context_acl_lineage(root_lineage^)
            req.set_matchdict_entry(String(CMS_NODE_ID_KEY), String("0"))
            return _succeed_request(req^)

        var trav_path: String
        try:
            var maybe_path = extract_hybrid_traverse_path_from_request[
                CmsEnv, NoneType
            ](StaticString("/wiki/*traverse"), req)
            if case .some(ref p) = maybe_path:
                trav_path = p.copy()
            else:
                trav_path = req.path()
        except mer_err:
            return req.fail[MerRequest[CmsEnv], NoneType](mer_err^)

        var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
        try:
            mer_c = req.effect_construction[NoneType]()
        except mem_err:
            return Effect[
                MerRequest[CmsEnv], MerError[NoneType], CmsEnv
            ].refused(mem_err^, mer_on_memory_error[NoneType])
        var cap = _TraverseResolveCap(req^, trav_path, vhm_root)
        return (
            Effect[NoneType, MerError[NoneType], CmsEnv]
            .from_result_once_with_storage(
                mer_c, Outcome[NoneType, MerError[NoneType]].success(NoneType())
            )
            .flat_map_once_with_storage[
                _TraverseResolveCap,
                MerRequest[CmsEnv],
                _run_sql_traversal_with_env,
            ](mer_c, cap^)
        )


struct CmsStaticAssets(MerStaticAssetSource):
    @staticmethod
    def try_serve[
        E: Movable & Deinitable,
        R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    ](scope: AsgiScope, c: EffectConstruction[MerError[E], R]) -> Optional[
        Effect[NoneType, MerError[E], R]
    ]:
        var assets = EmbeddedViteAssets[CMS_VITE_LOOKUP_SYMBOL](
            ViteAssetPolicy(
                CMS_STATIC_PREFIX,
                CMS_STATIC_LOGICAL_CC,
                CMS_STATIC_IMMUTABLE_CC,
            )
        )
        if not assets.matches_scope(scope):
            return None
        return serve_vite_effect[
            CMS_VITE_LOOKUP_SYMBOL, MerError[E], R, mer_on_asgi_error[E]
        ](c, scope, assets)
