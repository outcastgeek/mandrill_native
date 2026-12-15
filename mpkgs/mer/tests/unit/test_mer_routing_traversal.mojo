"""Pure-Mojo Phase 3 unit tests for `@mpkgs/mer` URL Dispatch, Route Predicates, Reverse URLs,
Resource-Tree Traversal (`@@view`, `X-VHM-Root`, lineage), Hybrid Dispatch (`*traverse` & `traverse=`),
and WebSocket config registration.
"""

from std.collections import List
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    Partition,
    RegionAllocator,
    RegionKey,
)
from asgi import ASGI_METHOD_GET, ASGI_METHOD_POST
from mer.config import (
    EmptyPath,
    MER_EXT_NONE,
    MerConfig,
    PushPath,
)
from mer.http import MerError, MerRequest
from mer.routing import (
    AcceptRoutePredicate,
    HeaderRoutePredicate,
    MerUrlDispatcher,
    MerUrlParam,
    NotRoutePredicate,
    RequestMethodRoutePredicate,
    UrlCaptures0,
    UrlCaptures1,
    UrlCaptures2,
    XhrRoutePredicate,
    format_allow_header,
    match_route_pattern,
    not_route_predicate,
    parse_route_pattern,
    route_path,
    route_url,
)
from mer.traversal import (
    ACL_ALLOW,
    ACL_DENY,
    ALL_PERMISSIONS,
    Authenticated,
    Everyone,
    Locatable,
    MerAclAce,
    MerResourceRecord,
    SyncTraversable,
    AclProvider,
    apply_traversal_to_request,
    extract_hybrid_traverse_path,
    find_resource,
    find_root,
    inside,
    lineage,
    resource_path,
    resource_path_tuple,
    resource_url,
    split_traversal_path,
    traverse_sync,
)


struct _DummySeg:
    pass


struct _DummyPayloadSeg:
    pass


struct _DummyEnv(HasMemory, Movable):
    var mem: PreparedMemory

    def __init__(out self, var mem: PreparedMemory):
        self.mem = mem^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


from effect import HasMemory, PreparedMemory


@fieldwise_init
struct _TreeNode(
    AclProvider, Copyable, Equatable, Locatable, Movable, SyncTraversable
):
    var name: String
    var kind: String
    var parent_segments: List[String]

    def resource_name(self) -> String:
        return self.name.copy()

    def has_parent(self) -> Bool:
        return len(self.parent_segments) > 0

    def parent_path(self) -> List[String]:
        return self.parent_segments.copy()

    def resource_acl(self) -> List[MerAclAce]:
        var acl = List[MerAclAce]()
        if self.kind == "root":
            acl.append(MerAclAce(ACL_ALLOW, String(Everyone), String("view")))
        elif self.kind == "admin":
            acl.append(
                MerAclAce(
                    ACL_ALLOW, String("role:admin"), String(ALL_PERMISSIONS)
                )
            )
            acl.append(
                MerAclAce(ACL_DENY, String(Everyone), String(ALL_PERMISSIONS))
            )
        else:
            acl.append(
                MerAclAce(ACL_ALLOW, String(Authenticated), String("edit"))
            )
        return acl^

    def lookup_child(self, segment: String) -> Optional[Self]:
        if self.kind == "root" and segment == "docs":
            var p = List[String]()
            return _TreeNode(String("docs"), String("folder"), p^)
        if self.kind == "root" and segment == "admin":
            var p = List[String]()
            return _TreeNode(String("admin"), String("admin"), p^)
        if self.kind == "folder" and segment == "guide":
            var p = List[String]()
            p.append(String("docs"))
            return _TreeNode(String("guide"), String("page"), p^)
        return None


struct _WsDummy:
    pass


def test_url_dispatch_regex_captures_405_and_reverse_url() raises:
    comptime CFG = (
        MerConfig()
        .add_route["home", "/", ASGI_METHOD_GET, fast_sync=True]()
        .add_route["order_detail", "/orders/{id:\\d+}", ASGI_METHOD_GET]()
        .add_route[
            "order_item",
            "/orgs/{org}/items/{item}",
            ASGI_METHOD_GET | ASGI_METHOD_POST,
        ]()
        .add_route["files", "/files/*rest", ASGI_METHOD_GET]()
        .add_route["ws_chat", "/ws/chat", ASGI_METHOD_GET]()
        .add_websocket_view[_WsDummy, route="ws_chat"]()
        .commit()
    )

    var plan = MemoryPlan(256 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var ctrl_reg = plan.partition(
        Partition[_DummySeg](16, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var pay_reg = plan.partition(
        Partition[_DummyPayloadSeg](16, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    var ctrl = ctrl_reg.select(RegionKey[_DummySeg]()).try_clone()
    var pay = RegionAllocator(
        pay_reg.select(RegionKey[_DummyPayloadSeg]()).try_clone()
    )

    var dispatcher = MerUrlDispatcher.from_config[type_of(CFG)]()
    assert_equal(dispatcher.route_count(), 5)

    # 1. Numeric capture match
    var req1 = MerRequest[_DummyEnv].dummy(
        String("GET"), String("/orders/42"), ctrl.try_clone(), pay.try_clone()
    )
    var m1 = dispatcher.dispatch_request(req1)
    assert_true(m1.matched)
    assert_equal(m1.route_name, "order_detail")
    var id_val = req1.matchdict("id")
    assert_true(Bool(id_val))
    assert_equal(id_val.value(), "42")

    # 2. Non-numeric fails `\d+` constraint
    var req_bad = MerRequest[_DummyEnv].dummy(
        String("GET"), String("/orders/abc"), ctrl.try_clone(), pay.try_clone()
    )
    var m_bad = dispatcher.dispatch_request(req_bad)
    assert_false(m_bad.matched)
    assert_false(m_bad.method_not_allowed)

    # 3. Wrong method on valid path triggers 405 with exact Allow header
    var req_405 = MerRequest[_DummyEnv].dummy(
        String("DELETE"),
        String("/orders/42"),
        ctrl.try_clone(),
        pay.try_clone(),
    )
    var m_405 = dispatcher.dispatch_request(req_405)
    assert_false(m_405.matched)
    assert_true(m_405.method_not_allowed)
    assert_equal(format_allow_header(m_405.allow_mask), "GET, HEAD")

    # 4. HEAD falls back to GET route cleanly
    var req_head = MerRequest[_DummyEnv].dummy(
        String("HEAD"), String("/orders/42"), ctrl.try_clone(), pay.try_clone()
    )
    var m_head = dispatcher.dispatch_request(req_head)
    assert_true(m_head.matched)
    assert_equal(m_head.route_name, "order_detail")

    # 5. Terminal catch-all `*rest`
    var req_star = MerRequest[_DummyEnv].dummy(
        String("GET"),
        String("/files/a/b/c.txt"),
        ctrl.try_clone(),
        pay.try_clone(),
    )
    var m_star = dispatcher.dispatch_request(req_star)
    assert_true(m_star.matched)
    assert_equal(req_star.matchdict("rest").value(), "a/b/c.txt")

    # 6. Compile-time-verified reverse URL generation + percent encoding
    var params = List[MerUrlParam]()
    params.append(MerUrlParam(String("org"), String("acme corp")))
    params.append(MerUrlParam(String("item"), String("espresso/double")))
    var query = List[MerUrlParam]()
    query.append(MerUrlParam(String("lang"), String("fr-CA")))
    var path_str = route_path[
        type_of(CFG), "order_item", UrlCaptures2["org", "item"]
    ](dispatcher, params, query, String("top"))
    assert_equal(
        path_str, "/orgs/acme%20corp/items/espresso%2Fdouble?lang=fr-CA#top"
    )
    var full_url = route_url[
        type_of(CFG), "order_item", UrlCaptures2["org", "item"]
    ](req1, dispatcher, params, query, String("top"))
    assert_equal(
        full_url,
        "http://localhost/orgs/acme%20corp/items/espresso%2Fdouble?lang=fr-CA#top",
    )

    # 7. Route predicates + NotRoutePredicate
    var xhr_pred = XhrRoutePredicate()
    var not_xhr = not_route_predicate(xhr_pred)
    assert_false(xhr_pred.matches(req1, m1))
    assert_true(not_xhr.matches(req1, m1))
    req1.set_dummy_header(String("X-Requested-With"), String("XMLHttpRequest"))
    assert_true(xhr_pred.matches(req1, m1))
    assert_false(not_xhr.matches(req1, m1))

    _ = sealed^


def test_traversal_at_at_view_vhm_lineage_and_hybrid() raises:
    var root = _TreeNode(String(""), String("root"), List[String]())

    # 1. Deep traversal resolving child + view_name + subpath
    var res1 = traverse_sync(root, String("/docs/guide/edit/extra/1"))
    assert_equal(res1.context.kind, "page")
    assert_equal(res1.view_name, "edit")
    assert_equal(len(res1.traversed), 2)
    assert_equal(res1.traversed[0], "docs")
    assert_equal(res1.traversed[1], "guide")
    assert_equal(len(res1.subpath), 2)
    assert_equal(res1.subpath[0], "extra")
    assert_equal(res1.subpath[1], "1")

    # 2. Explicit `@@` view selector stops traversal immediately even if a child has that name!
    var res2 = traverse_sync(root, String("/@@docs/sub"))
    assert_equal(res2.context.kind, "root")
    assert_equal(res2.view_name, "docs")
    assert_equal(len(res2.traversed), 0)
    assert_equal(len(res2.subpath), 1)
    assert_equal(res2.subpath[0], "sub")

    # 3. X-VHM-Root virtual host root rebasing + resource_path stripping
    #    Under Pyramid's `ResourceTreeTraverser`, `X-VHM-Root: /docs` prepends `["docs"]`
    #    before the virtual-hosted request path `"/guide"`, resolving `/docs/guide` -> `"page"`.
    var res3 = traverse_sync(root, String("/guide"), vhm_root=String("/docs"))
    assert_equal(res3.context.kind, "page")
    assert_equal(len(res3.virtual_root_path), 1)
    assert_equal(res3.virtual_root_path[0], "docs")
    var elems = List[String]()
    elems.append(String("@@edit"))
    var rpath = resource_path(res3.traversed, res3.virtual_root_path, elems)
    assert_equal(rpath, "/guide/@@edit")

    # 4. Lineage, inside, find_root, find_resource
    var (_, chain) = find_resource(root, String("/docs/guide"))
    var rev = lineage(chain)
    assert_equal(len(rev), 3)
    assert_equal(rev[0].kind, "page")
    assert_equal(rev[1].kind, "folder")
    assert_equal(rev[2].kind, "root")
    var r_root = find_root(chain)
    assert_equal(r_root.kind, "root")
    var p_docs = List[String]()
    p_docs.append(String("docs"))
    var p_guide = List[String]()
    p_guide.append(String("docs"))
    p_guide.append(String("guide"))
    assert_true(inside(p_docs, p_guide))
    assert_false(inside(p_guide, p_docs))

    # 5. Hybrid dispatch: `*traverse` and `traverse="/{org}/{repo}"` template expansion
    var mkeys = List[String]()
    mkeys.append(String("org"))
    mkeys.append(String("repo"))
    var mvals = List[String]()
    mvals.append(String("ogtech"))
    mvals.append(String("mer"))
    var tpath = extract_hybrid_traverse_path(
        StaticString("/{org}/{repo}"), mkeys, mvals, None
    )
    assert_true(Bool(tpath))
    assert_equal(tpath.value(), "/ogtech/mer")

    var wkeys = List[String]()
    wkeys.append(String("traverse"))
    var wvals = List[String]()
    wvals.append(String("docs/guide/@@edit"))
    var wtpath = extract_hybrid_traverse_path(
        StaticString(""), wkeys, wvals, None
    )
    assert_true(Bool(wtpath))
    assert_equal(wtpath.value(), "/docs/guide/@@edit")


def main() raises:
    test_url_dispatch_regex_captures_405_and_reverse_url()
    test_traversal_at_at_view_vhm_lineage_and_hybrid()
    print("test_mer_routing_traversal: ALL PASSED")
