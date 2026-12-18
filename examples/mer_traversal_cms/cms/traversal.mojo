"""Async SQL resource traversal (`SqlCmsRootFactory`), child-to-root Pyramid ACL lineage
helpers, and pure-Mojo `EmbeddedViteAssets["public/static"]` static asset source
(`CmsStaticAssets`) for `examples/mer_traversal_cms`.
"""

from std.collections.string import StringSpan
from effect import Effect, EffectConstruction, Outcome
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiScope, HasAsgiPayloadMemory, HasAsgiRequest
from effect_sql import SqlError, SqlRowSet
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
    MerRequest,
    MerStaticAssetSource,
    ViteAssetPolicy,
    mer_on_asgi_error,
    mer_on_memory_error,
    serve_vite_effect,
)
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

comptime CMS_STATIC_DIR: StaticString = StaticString("public/static")
comptime CMS_STATIC_PREFIX: StaticString = StaticString("/static/")
comptime CMS_STATIC_LOGICAL_CC: StaticString = StaticString(
    "public, max-age=3600"
)
comptime CMS_STATIC_IMMUTABLE_CC: StaticString = StaticString(
    "public, max-age=31536000, immutable"
)
comptime CMS_VITE_ASSETS = EmbeddedViteAssets[
    CMS_STATIC_DIR, CMS_STATIC_PREFIX
]
comptime CMS_NODE_ID_KEY: StaticString = StaticString("_cms_node_id")


def identity_has_role(id: MerIdentity, role: String) -> Bool:
    return id.has_role(role)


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
    var req: MerRequest
    var trav_path: String
    var vhm_root: String

    @staticmethod
    def audit_capture():
        MerRequest.audit_capture()

    def __init__(
        out self,
        var req: MerRequest,
        trav_path: String,
        vhm_root: String,
    ):
        self.req = req^
        self.trav_path = trav_path.copy()
        self.vhm_root = vhm_root.copy()

    def into_parts(deinit self) -> Tuple[MerRequest, String, String]:
        return (self.req^, self.trav_path^, self.vhm_root^)


def _succeed_request(
    var req: MerRequest,
) -> Effect[MerRequest, MerError[NoneType], CmsEnv]:
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mer_c = req.effect_construction[NoneType, CmsEnv]()
    except mem_err:
        _ = req^
        return Effect[MerRequest, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return Effect[
        MerRequest, MerError[NoneType], CmsEnv
    ].from_result_once_with_storage(
        mer_c, Outcome[MerRequest, MerError[NoneType]].success(req^)
    )


def _finish_sql_traversal(
    var cap: _TraverseResolveCap, var rows: SqlRowSet, mut env: CmsEnv
) -> Effect[MerRequest, MerError[NoneType], CmsEnv]:
    _ = env
    var req, trav_path, vhm_root = cap^.into_parts()
    var all_nodes: List[CmsNode]
    try:
        all_nodes = decode_nodes(rows)
    except sql_err:
        _ = rows^
        return req.fail[MerRequest, NoneType, CmsEnv](
            sql_err_to_mer(NoneType(), sql_err)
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
            return req.fail[MerRequest, NoneType, CmsEnv](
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
) -> Effect[MerRequest, MerError[NoneType], CmsEnv]:
    _ = unused
    var req, trav_path, vhm_root = cap^.into_parts()
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = req.effect_construction[NoneType, CmsEnv]()
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        return req.fail[MerRequest, NoneType, CmsEnv](
            MerError[NoneType].from_memory(mem_err)
        )
    var stmt = stmt_list_all_nodes()
    var next_cap = _TraverseResolveCap(req^, trav_path, vhm_root)
    return lift_sql_effect(
        env.sql_client().query_rows(sql_c, stmt^), mer_c
    ).flat_map_once_with_storage[
        _TraverseResolveCap, MerRequest, _finish_sql_traversal
    ](
        mer_c, next_cap^
    )


struct SqlCmsRootFactory(MerEffectCallableRootFactory):
    comptime Err = NoneType
    comptime Env = CmsEnv

    @staticmethod
    def traverse_request(
        var req: MerRequest,
    ) -> Effect[MerRequest, MerError[NoneType], CmsEnv]:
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
                NoneType
            ](StaticString("/wiki/*traverse"), req)
            if case .some(ref p) = maybe_path:
                trav_path = p.copy()
            else:
                trav_path = req.path()
        except mer_err:
            return req.fail[MerRequest, NoneType, CmsEnv](mer_err^)

        var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
        try:
            mer_c = req.effect_construction[NoneType, CmsEnv]()
        except mem_err:
            return Effect[MerRequest, MerError[NoneType], CmsEnv].refused(
                mem_err^, mer_on_memory_error[NoneType]
            )
        var cap = _TraverseResolveCap(req^, trav_path, vhm_root)
        return (
            Effect[NoneType, MerError[NoneType], CmsEnv]
            .from_result_once_with_storage(
                mer_c, Outcome[NoneType, MerError[NoneType]].success(NoneType())
            )
            .flat_map_once_with_storage[
                _TraverseResolveCap,
                MerRequest,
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
        var assets = CMS_VITE_ASSETS(
            ViteAssetPolicy(
                CMS_STATIC_PREFIX,
                CMS_STATIC_LOGICAL_CC,
                CMS_STATIC_IMMUTABLE_CC,
            )
        )
        if not assets.matches_scope(scope):
            return None
        return serve_vite_effect[
            CMS_STATIC_DIR,
            CMS_STATIC_PREFIX,
            MerError[E],
            R,
            mer_on_asgi_error[E],
        ](c, scope, assets)
