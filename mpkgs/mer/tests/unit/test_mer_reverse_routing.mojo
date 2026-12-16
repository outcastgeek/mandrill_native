"""Phase G1-B positive unit & live `AsgiRouteTable` tests for first-class Pyramid
reverse routing (`MerRoutes`, `MerBoundUrls`, `MerRequest` URL methods, RFC 3986
encoding, Pyramid origin overrides, VHM `resource_path`/`resource_url`, traversal-safe
`static_path`/`static_url`, `redirect_route`/`see_other_route`, and zero-leak live
Phase 0A `AsgiRouteTable.build_path` execution).
"""

from std.collections.string import StringSpan
from std.ffi import c_size_t
from std.math import align_up
from std.sys import size_of
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    MemoryLayout,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionAllocationDemand,
    RegionAllocator,
    RegionKey,
)
from asgi import AsgiExtensions
from mer import (
    Configurator,
    GET,
    MerError,
    MerRequest,
    MerResponse,
    MerUrlDispatcher,
    POST,
    QueryParam,
    active_route_full_pattern,
    active_route_index,
    active_static_view_prefix,
    has_active_static_view,
    mount_asgi_table,
    param,
    qparam,
    resolve_url_origin,
    routes,
)
from mer.testing import DummyTestEnv, MerDummyMemory


# ---------------------------------------------------------------------------
# Internal Fixtures & Helpers (Prefixed with `_` for TestSuite Discovery)
# ---------------------------------------------------------------------------


struct _LiveRouteCtrlSeg:
    """Regional test partition holding live `AsgiExtensions` and `AsgiRouteTable` owners.
    """

    pass


struct _LiveRoutePaySeg:
    """Regional test partition backing `AsgiRouteTable.build_path` output allocations.
    """

    pass


comptime _API_V1_CFG = (
    Configurator()
    .add_route["api_health", "/health", GET]()
    .add_route["api_item", "/items/{slug}", GET]()
    .add_static_view["api_docs", "/docs"]()
)

comptime _APP_CFG = (
    Configurator()
    .add_static_view["static", "/static", is_vite=True]()
    .add_route["home", "/", GET]()
    .add_route["login", "/login", GET | POST]()
    .add_route["order_detail", "/orders/{id:\\d+}", GET]()
    .add_route["org_item", "/orgs/{org}/items/{slug}", GET | POST]()
    .add_route["wiki_index", "/wiki/", GET]()
    .add_route[
        "wiki_traverse",
        "/wiki/*traverse",
        GET | POST,
        traverse="/wiki/*traverse",
    ]()
    .include["api", route_prefix="/api/v1"](_API_V1_CFG)
    .commit()
)

comptime _APP_ROUTES = _APP_CFG.routes()


def _header_eq(resp: MerResponse, name: StaticString, expected: String) -> Bool:
    var maybe = resp.header(name)
    if case .some(ref val) = maybe:
        return val == expected
    return False


def _assert_static_traversal_rejected(
    req: MerRequest[DummyTestEnv], subpath: StringSpan
) raises:
    var req_failed = False
    try:
        _ = req.static_path[_APP_CFG, "static"](subpath)
    except err:
        assert_true(err.is_http())
        assert_equal(err.to_http_error().status_code, UInt16(400))
        req_failed = True
    assert_true(req_failed)

    var urls = _APP_ROUTES.bind(req)
    var bound_failed = False
    try:
        _ = urls.static_path["static"](subpath)
    except err:
        assert_true(err.is_http())
        assert_equal(err.to_http_error().status_code, UInt16(400))
        bound_failed = True
    assert_true(bound_failed)

    var routes_failed = False
    try:
        _ = _APP_ROUTES.static_path["static"](subpath)
    except err:
        assert_true(err.is_http())
        assert_equal(err.to_http_error().status_code, UInt16(400))
        routes_failed = True
    assert_true(routes_failed)


# ---------------------------------------------------------------------------
# 1. Comptime Static Routes & Nested Prefix Introspection
# ---------------------------------------------------------------------------


def test_comptime_static_routes_and_nested_prefixes() raises:
    comptime _home_check: StaticString = _APP_ROUTES.path["home"]()
    comptime _login_check: StaticString = _APP_ROUTES.path["login"]()
    comptime _wiki_check: StaticString = _APP_ROUTES.path["wiki_index"]()
    comptime _check: StaticString = _APP_ROUTES.path["api_health"]()

    assert_equal(String(_home_check), "/")
    assert_equal(String(_login_check), "/login")
    assert_equal(String(_wiki_check), "/wiki/")
    assert_equal(String(_check), "/api/v1/health")

    # Free constructors `routes(cfg)` and `routes[Cfg]()` match `cfg.routes()`.
    comptime _free_val_routes = routes(_APP_CFG)
    comptime _free_type_routes = routes[type_of(_APP_CFG)]()
    comptime _free_check_1: StaticString = _free_val_routes.path["api_health"]()
    comptime _free_check_2: StaticString = _free_type_routes.path[
        "api_health"
    ]()
    assert_equal(String(_free_check_1), "/api/v1/health")
    assert_equal(String(_free_check_2), "/api/v1/health")

    # Introspector comptime queries: route indices, full patterns, static views.
    comptime Actions = type_of(_APP_CFG).ActionsType
    comptime assert active_route_index[Actions, "home"]() == 0
    comptime assert active_route_index[Actions, "login"]() == 1
    comptime assert active_route_index[Actions, "order_detail"]() == 2
    comptime assert active_route_index[Actions, "org_item"]() == 3
    comptime assert active_route_index[Actions, "wiki_index"]() == 4
    comptime assert active_route_index[Actions, "wiki_traverse"]() == 5
    comptime assert active_route_index[Actions, "api_health"]() == 6
    comptime assert active_route_index[Actions, "api_item"]() == 7
    comptime assert active_route_index[Actions, "nonexistent"]() == -1

    assert_equal(active_route_index[Actions, "home"](), 0)
    assert_equal(active_route_index[Actions, "api_health"](), 6)
    assert_equal(active_route_index[Actions, "nonexistent"](), -1)

    comptime _pat_home: StaticString = active_route_full_pattern[
        Actions, "home"
    ]()
    comptime _pat_api_health: StaticString = active_route_full_pattern[
        Actions, "api_health"
    ]()
    comptime _pat_api_item: StaticString = active_route_full_pattern[
        Actions, "api_item"
    ]()
    comptime _pat_missing: StaticString = active_route_full_pattern[
        Actions, "nonexistent"
    ]()
    assert_equal(String(_pat_home), "/")
    assert_equal(String(_pat_api_health), "/api/v1/health")
    assert_equal(String(_pat_api_item), "/api/v1/items/{slug}")
    assert_equal(String(_pat_missing), "")

    comptime assert has_active_static_view[Actions, "static"]()
    comptime assert has_active_static_view[Actions, "api_docs"]()
    comptime assert not has_active_static_view[Actions, "missing_static"]()
    assert_true(has_active_static_view[Actions, "static"]())
    assert_true(has_active_static_view[Actions, "api_docs"]())
    assert_false(has_active_static_view[Actions, "missing_static"]())

    comptime _static_prefix: StaticString = active_static_view_prefix[
        Actions, "static"
    ]()
    comptime _api_docs_prefix: StaticString = active_static_view_prefix[
        Actions, "api_docs"
    ]()
    comptime _missing_static_prefix: StaticString = active_static_view_prefix[
        Actions, "missing_static"
    ]()
    assert_equal(String(_static_prefix), "/static")
    assert_equal(String(_api_docs_prefix), "/api/v1/docs")
    assert_equal(String(_missing_static_prefix), "")


# ---------------------------------------------------------------------------
# 2. Parameterized Routes, Capture Overloads & RFC 3986 Encoding
# ---------------------------------------------------------------------------


def test_parameterized_routes_and_rfc3986_encoding() raises:
    # StringLiteral, StaticString, owned String, Int, Int64, UInt64 overloads.
    var my_str = String("77")
    assert_equal(
        _APP_ROUTES.path["order_detail"](param["id"]("42")), "/orders/42"
    )
    assert_equal(
        _APP_ROUTES.path["order_detail"](param["id"](StaticString("42"))),
        "/orders/42",
    )
    assert_equal(
        _APP_ROUTES.path["order_detail"](param["id"](my_str)), "/orders/77"
    )
    assert_equal(
        _APP_ROUTES.path["order_detail"](param["id"](42)), "/orders/42"
    )
    assert_equal(
        _APP_ROUTES.path["order_detail"](param["id"](Int64(99))), "/orders/99"
    )
    assert_equal(
        _APP_ROUTES.path["order_detail"](param["id"](UInt64(108))),
        "/orders/108",
    )

    # RFC 3986 path-segment percent encoding: space (`%20`), slash (`%2F`), UTF-8 (`%C3%A9`).
    assert_equal(
        _APP_ROUTES.path["api_item"](param["slug"]("hello world/café")),
        "/api/v1/items/hello%20world%2Fcaf%C3%A9",
    )
    # Multi-capture route (both declaration order and reversed argument order).
    assert_equal(
        _APP_ROUTES.path["org_item"](
            param["org"]("acme corp"), param["slug"]("hello world/café")
        ),
        "/orgs/acme%20corp/items/hello%20world%2Fcaf%C3%A9",
    )
    assert_equal(
        _APP_ROUTES.path["org_item"](
            param["slug"]("hello world/café"), param["org"]("acme corp")
        ),
        "/orgs/acme%20corp/items/hello%20world%2Fcaf%C3%A9",
    )

    # Catch-all `*traverse` preserves `/` boundaries while encoding spaces & UTF-8.
    assert_equal(
        _APP_ROUTES.path["wiki_traverse"](
            param["traverse"]("docs/getting started")
        ),
        "/wiki/docs/getting%20started",
    )
    assert_equal(
        _APP_ROUTES.path["wiki_traverse"](
            param["traverse"]("/docs/café guide/v1")
        ),
        "/wiki/docs/caf%C3%A9%20guide/v1",
    )

    # `elements`, `query` (String, Int, Int64, UInt64), and `anchor` (with and without `#`).
    var elems: List[String] = [String("receipt"), String("pdf view")]
    var query_items: List[QueryParam] = [
        qparam("q", "a&b"),
        qparam("page", 2),
    ]
    assert_equal(
        _APP_ROUTES.path["order_detail"](
            param["id"](42),
            elements=elems,
            query=query_items,
            anchor="sec 1",
        ),
        "/orders/42/receipt/pdf%20view?q=a%26b&page=2#sec%201",
    )
    var typed_query: List[QueryParam] = [
        qparam("rev", Int64(5)),
        qparam("uid", UInt64(9)),
    ]
    assert_equal(
        _APP_ROUTES.path["order_detail"](
            param["id"]("42"),
            query=typed_query,
            anchor="#sec 1",
        ),
        "/orders/42?rev=5&uid=9#sec%201",
    )


# ---------------------------------------------------------------------------
# 3. Pyramid `parse_url_overrides` Origin Parity
# ---------------------------------------------------------------------------


def test_url_overrides_parity_with_pyramid() raises:
    # Default port stripping (`http:80`, `https:443`) & non-default port retention (`https:8443`).
    assert_equal(
        resolve_url_origin(
            String("http"), String("example.com"), String(""), port=80
        ),
        "http://example.com",
    )
    assert_equal(
        resolve_url_origin(
            String("https"), String("example.com"), String(""), port=443
        ),
        "https://example.com",
    )
    assert_equal(
        resolve_url_origin(
            String("https"), String("example.com"), String(""), port=8443
        ),
        "https://example.com:8443",
    )
    assert_equal(
        resolve_url_origin(
            String("http"), String("example.com:80"), String("")
        ),
        "http://example.com",
    )
    assert_equal(
        resolve_url_origin(
            String("https"), String("example.com:443"), String("")
        ),
        "https://example.com",
    )

    # Scheme change from `http:80` / `http:8080` to `https` strips `:80` / `:443`.
    assert_equal(
        resolve_url_origin(
            String("http"),
            String("example.com:80"),
            String(""),
            scheme="https",
        ),
        "https://example.com",
    )
    assert_equal(
        resolve_url_origin(
            String("http"),
            String("example.com:8080"),
            String(""),
            scheme="https",
        ),
        "https://example.com",
    )
    assert_equal(
        resolve_url_origin(
            String("https"),
            String("example.com:8443"),
            String(""),
            scheme="http",
        ),
        "http://example.com",
    )
    assert_equal(
        resolve_url_origin(
            String("http"),
            String("example.com:80"),
            String(""),
            scheme="https",
            port=8443,
        ),
        "https://example.com:8443",
    )

    # Host override & IPv6 `[::1]:8080` bracket preservation.
    assert_equal(
        resolve_url_origin(
            String("http"),
            String("example.com:8080"),
            String(""),
            host="api.example.com",
        ),
        "http://api.example.com",
    )
    assert_equal(
        resolve_url_origin(
            String("http"),
            String("example.com"),
            String(""),
            host="[::1]:8080",
        ),
        "http://[::1]:8080",
    )
    assert_equal(
        resolve_url_origin(
            String("http"),
            String("[::1]:8080"),
            String(""),
            scheme="https",
            port=443,
        ),
        "https://[::1]",
    )
    assert_equal(
        resolve_url_origin(
            String("http"),
            String("[::1]:8080"),
            String(""),
            scheme="https",
            port=8443,
        ),
        "https://[::1]:8443",
    )

    # `app_url` strips trailing `/` and takes precedence over scheme/host/port/root_path.
    assert_equal(
        resolve_url_origin(
            String("http"),
            String("example.com:8080"),
            String("/ignored"),
            scheme="http",
            host="other.example.com",
            port=9000,
            app_url="https://cdn.example.com/sub/",
        ),
        "https://cdn.example.com/sub",
    )
    assert_equal(
        resolve_url_origin(
            String("http"), String("example.com"), String("/portal/")
        ),
        "http://example.com/portal",
    )

    # Exercise the same overrides through `req.route_url` and `urls.route_url`.
    var mem = MerDummyMemory(
        control_slots=1,
        control_slot_bytes=CACHE_LINE_ALIGNMENT,
        payload_slots=1,
        payload_slot_bytes=CACHE_LINE_ALIGNMENT,
    )
    var req = MerRequest[DummyTestEnv].dummy(
        String("GET"),
        String("/"),
        mem.control_memory(),
        mem.payload_allocator(),
        scheme=String("http"),
        host=String("example.com:80"),
    )
    var urls = _APP_ROUTES.bind(req)

    assert_equal(
        req.route_url[_APP_CFG, "login"](port=80), "http://example.com/login"
    )
    assert_equal(
        urls.route_url["login"](scheme="https", port=443),
        "https://example.com/login",
    )
    assert_equal(
        req.route_url[_APP_CFG, "login"](scheme="https", port=8443),
        "https://example.com:8443/login",
    )
    assert_equal(
        urls.route_url["login"](scheme="https"), "https://example.com/login"
    )
    assert_equal(
        req.route_url[_APP_CFG, "order_detail"](
            param["id"](42), host="[::1]:8080"
        ),
        "http://[::1]:8080/orders/42",
    )
    assert_equal(
        urls.route_url["order_detail"](
            param["id"](42),
            scheme="http",
            host="ignored.local",
            port=9999,
            app_url="https://cdn.example.com/sub/",
        ),
        "https://cdn.example.com/sub/orders/42",
    )

    _ = urls
    _ = req^
    assert_equal(mem.assert_zero_leaks(), 0)


# ---------------------------------------------------------------------------
# 4. All 8 Pyramid `URLMethodsMixin` Methods + Redirect Helpers & `MerBoundUrls`
# ---------------------------------------------------------------------------


def test_request_all_8_url_methods_and_bound_urls() raises:
    var mem = MerDummyMemory(
        control_slots=1,
        control_slot_bytes=CACHE_LINE_ALIGNMENT,
        payload_slots=1,
        payload_slot_bytes=CACHE_LINE_ALIGNMENT,
    )
    var disp = MerUrlDispatcher.from_config[type_of(_APP_CFG)]()
    var req = MerRequest[DummyTestEnv].dummy(
        String("GET"),
        String("/orgs/acme/items/espresso"),
        mem.control_memory(),
        mem.payload_allocator(),
        scheme=String("http"),
        host=String("shop.example.com:8080"),
    )
    var matched = disp.dispatch_request(req)
    assert_true(matched.matched)
    assert_equal(matched.route_name, "org_item")
    req.virtual_root_path = String("/cms")

    var urls = _APP_ROUTES.bind(req)

    # 1 & 2. `route_path` and `route_url`.
    var q_view: List[QueryParam] = [qparam("view", "full")]
    assert_equal(
        req.route_path[_APP_CFG, "order_detail"](
            param["id"](42), query=q_view, anchor="top"
        ),
        "/orders/42?view=full#top",
    )
    assert_equal(
        urls.route_path["order_detail"](
            param["id"](42), query=q_view, anchor="top"
        ),
        "/orders/42?view=full#top",
    )
    assert_equal(req.route_path[_APP_CFG, "api_health"](), "/api/v1/health")
    assert_equal(urls.route_path["api_health"](), "/api/v1/health")

    assert_equal(
        req.route_url[_APP_CFG, "order_detail"](
            param["id"](42), scheme="https", port=443
        ),
        "https://shop.example.com/orders/42",
    )
    assert_equal(
        urls.route_url["order_detail"](
            param["id"](42), scheme="https", port=443
        ),
        "https://shop.example.com/orders/42",
    )

    # 3 & 4. `current_route_path_with_cfg` / `current_route_url_with_cfg` & bound equivalents.
    var q_size: List[QueryParam] = [qparam("size", "lg")]
    assert_equal(
        req.current_route_path_with_cfg[_APP_CFG](),
        "/orgs/acme/items/espresso",
    )
    assert_equal(urls.current_route_path(), "/orgs/acme/items/espresso")
    assert_equal(
        req.current_route_path_with_cfg[_APP_CFG](
            param["slug"]("latte art"), query=q_size, anchor="notes"
        ),
        "/orgs/acme/items/latte%20art?size=lg#notes",
    )
    assert_equal(
        urls.current_route_path(
            param["slug"]("latte art"), query=q_size, anchor="notes"
        ),
        "/orgs/acme/items/latte%20art?size=lg#notes",
    )
    var q_page: List[QueryParam] = [qparam("page", 3)]
    assert_equal(
        req.current_route_url_with_cfg[_APP_CFG](
            param["org"]("roast co"),
            query=q_page,
            anchor="sec 1",
            scheme="https",
            port=8443,
        ),
        "https://shop.example.com:8443/orgs/roast%20co/items/espresso?page=3#sec%201",
    )
    assert_equal(
        urls.current_route_url(
            param["org"]("roast co"),
            query=q_page,
            anchor="sec 1",
            scheme="https",
            port=8443,
        ),
        "https://shop.example.com:8443/orgs/roast%20co/items/espresso?page=3#sec%201",
    )

    # 5 & 6. `resource_path` and `resource_url` with VHM `/cms` stripping, trailing `/`,
    #        `elements=["@@edit"]`, query + anchor, and `route_prefix="/wiki"`.
    var traversed: List[String] = [
        String("cms"),
        String("docs"),
        String("guide"),
    ]
    var edit_elems: List[String] = [String("@@edit")]
    var q_rev: List[QueryParam] = [qparam("rev", 2)]

    assert_equal(req.resource_path(traversed), "/docs/guide/")
    assert_equal(urls.resource_path(traversed), "/docs/guide/")
    assert_equal(
        req.resource_path(traversed, elements=edit_elems),
        "/docs/guide/@@edit",
    )
    assert_equal(
        urls.resource_path(traversed, elements=edit_elems),
        "/docs/guide/@@edit",
    )
    assert_equal(
        req.resource_path(
            traversed,
            elements=edit_elems,
            query=q_rev,
            anchor="sec 1",
            route_prefix="/wiki",
        ),
        "/wiki/docs/guide/@@edit?rev=2#sec%201",
    )
    assert_equal(
        urls.resource_path(
            traversed,
            elements=edit_elems,
            query=q_rev,
            anchor="sec 1",
            route_prefix="/wiki",
        ),
        "/wiki/docs/guide/@@edit?rev=2#sec%201",
    )
    assert_equal(
        req.resource_path(traversed, route_prefix="/wiki"),
        "/wiki/docs/guide/",
    )
    assert_equal(
        req.resource_url(
            traversed,
            elements=edit_elems,
            query=q_rev,
            anchor="sec 1",
            route_prefix="/wiki",
            scheme="https",
            port=443,
        ),
        "https://shop.example.com/wiki/docs/guide/@@edit?rev=2#sec%201",
    )
    assert_equal(
        urls.resource_url(
            traversed,
            route_prefix="/wiki",
            app_url="https://cdn.example.com/sub/",
        ),
        "https://cdn.example.com/sub/wiki/docs/guide/",
    )

    # 7 & 8. `static_path`, `static_url`, Vite prefix deduplication, `static_path_const`,
    #        and path traversal rejection (HTTP 400).
    assert_equal(
        req.static_path[_APP_CFG, "static"]("js/app.js"), "/static/js/app.js"
    )
    assert_equal(urls.static_path["static"]("js/app.js"), "/static/js/app.js")
    assert_equal(
        _APP_ROUTES.static_path["static"]("js/app.js"), "/static/js/app.js"
    )
    assert_equal(
        req.static_path[_APP_CFG, "static"]("/static/assets/cms-abc123.css"),
        "/static/assets/cms-abc123.css",
    )
    assert_equal(
        urls.static_path["static"]("/static/assets/cms-abc123.css"),
        "/static/assets/cms-abc123.css",
    )
    assert_equal(
        _APP_ROUTES.static_path["static"]("/static/assets/cms-abc123.css"),
        "/static/assets/cms-abc123.css",
    )
    comptime _const_rel: StaticString = _APP_ROUTES.static_path_const[
        "static", "js/app.js"
    ]()
    comptime _const_vite: StaticString = _APP_ROUTES.static_path_const[
        "static", "/static/assets/cms-abc123.css"
    ]()
    assert_equal(String(_const_rel), "/static/js/app.js")
    assert_equal(String(_const_vite), "/static/assets/cms-abc123.css")

    var q_ver: List[QueryParam] = [qparam("v", "1")]
    assert_equal(
        req.static_url[_APP_CFG, "static"](
            "js/app.js", query=q_ver, anchor="init"
        ),
        "http://shop.example.com:8080/static/js/app.js?v=1#init",
    )
    assert_equal(
        urls.static_url["static"](
            "/static/assets/cms-abc123.css",
            app_url="https://cdn.example.com/sub/",
        ),
        "https://cdn.example.com/sub/static/assets/cms-abc123.css",
    )
    assert_equal(
        urls.static_url["api_docs"]("openapi.json", scheme="https"),
        "https://shop.example.com/api/v1/docs/openapi.json",
    )

    _assert_static_traversal_rejected(req, "../etc/passwd")
    _assert_static_traversal_rejected(req, "%2e%2e/secret")
    _assert_static_traversal_rejected(req, "a\\b")

    # 9 & 10. `redirect_route` (default 302 + custom status) and `see_other_route` (303).
    var r_302_req = req.redirect_route[_APP_CFG, "order_detail"](
        param["id"](42)
    )
    assert_equal(r_302_req.status_code, UInt16(302))
    assert_true(_header_eq(r_302_req, "location", String("/orders/42")))
    _ = r_302_req^

    var r_307_urls = urls.redirect_route["order_detail"](
        param["id"](42),
        status_code=UInt16(307),
        query=q_view,
        anchor="summary",
    )
    assert_equal(r_307_urls.status_code, UInt16(307))
    assert_true(
        _header_eq(
            r_307_urls, "location", String("/orders/42?view=full#summary")
        )
    )
    _ = r_307_urls^

    var r_303_req = req.see_other_route[_APP_CFG, "login"]()
    assert_equal(r_303_req.status_code, UInt16(303))
    assert_true(_header_eq(r_303_req, "location", String("/login")))
    _ = r_303_req^

    var r_303_urls = urls.see_other_route["api_health"]()
    assert_equal(r_303_urls.status_code, UInt16(303))
    assert_true(_header_eq(r_303_urls, "location", String("/api/v1/health")))
    _ = r_303_urls^

    # Request-forwarding convenience wrappers on `MerRoutes`.
    assert_equal(
        _APP_ROUTES.route_path["order_detail"](req, param["id"](42)),
        "/orders/42",
    )
    assert_equal(
        _APP_ROUTES.route_url["order_detail"](
            req, param["id"](42), scheme="https"
        ),
        "https://shop.example.com/orders/42",
    )
    assert_equal(
        _APP_ROUTES.static_url["static"](req, "js/app.js", scheme="https"),
        "https://shop.example.com/static/js/app.js",
    )
    var r_fwd_redir = _APP_ROUTES.redirect["order_detail"](req, param["id"](42))
    assert_equal(r_fwd_redir.status_code, UInt16(302))
    assert_true(_header_eq(r_fwd_redir, "location", String("/orders/42")))
    _ = r_fwd_redir^
    var r_fwd_see = _APP_ROUTES.see_other["home"](req)
    assert_equal(r_fwd_see.status_code, UInt16(303))
    assert_true(_header_eq(r_fwd_see, "location", String("/")))
    _ = r_fwd_see^

    _ = urls
    _ = req^
    _ = disp^
    assert_equal(mem.assert_zero_leaks(), 0)


# ---------------------------------------------------------------------------
# 5. Live Mounted Phase 0A `AsgiRouteTable` & Zero-Leak Regional Accounting
# ---------------------------------------------------------------------------


def test_live_mounted_asgi_route_table_and_zero_leaks() raises:
    # Exact consumer demand:
    # - Control partition: 2 `SharedSlot` owners (`AsgiExtensions` + `AsgiRouteTable`),
    #   each storing one `c_size_t` handle.
    # - Payload partition: 1 concurrent `RegionAllocation` sized to the longest
    #   path produced by `AsgiRouteTable.build_path` in this test.
    comptime CTRL_SLOTS = 2
    comptime CTRL_SLOT_BYTES = size_of[c_size_t]()

    var expected_org_encoded = String(
        "/orgs/acme%20corp/items/hello%20world%2Fcaf%C3%A9"
    )
    var expected_wiki = String("/wiki/docs/getting%20started")
    var max_path_bytes = (
        expected_org_encoded.byte_length() if expected_org_encoded.byte_length()
        >= expected_wiki.byte_length() else expected_wiki.byte_length()
    )

    var pay_demand = RegionAllocationDemand.for_layout(
        MemoryLayout(max_path_bytes, 1),
        CACHE_LINE_ALIGNMENT,
        CACHE_LINE_ALIGNMENT,
    )
    var ctrl_part = Partition[_LiveRouteCtrlSeg](
        CTRL_SLOTS, CTRL_SLOT_BYTES, alignment=CACHE_LINE_ALIGNMENT
    )
    var pay_part = Partition[_LiveRoutePaySeg](
        pay_demand.cells(),
        CACHE_LINE_ALIGNMENT,
        alignment=CACHE_LINE_ALIGNMENT,
    )

    var cursor = PreparedMemory.storage_bytes(0, 0, CACHE_LINE_ALIGNMENT)
    cursor = align_up(cursor, CACHE_LINE_ALIGNMENT) + ctrl_part.storage_bytes()
    cursor = align_up(cursor, CACHE_LINE_ALIGNMENT) + pay_part.storage_bytes()

    var plan = MemoryPlan(cursor, alignment=CACHE_LINE_ALIGNMENT)
    var ctrl_reg = plan.partition(ctrl_part)
    var pay_reg = plan.partition(pay_part)
    var sealed = plan^.seal()

    var ctrl_mem = ctrl_reg.select(RegionKey[_LiveRouteCtrlSeg]()).try_clone()
    var pay_mem = pay_reg.select(RegionKey[_LiveRoutePaySeg]()).try_clone()
    var pay_alloc = RegionAllocator(pay_mem)

    var exts = AsgiExtensions.create(ctrl_mem)
    var mounted_disp = mount_asgi_table[type_of(_APP_CFG)](exts, ctrl_mem)
    assert_true(mounted_disp.has_asgi_table())
    assert_equal(ctrl_mem.usage().active, CTRL_SLOTS)

    var req = MerRequest[DummyTestEnv].dummy(
        String("GET"),
        String("/orgs/acme/items/espresso"),
        ctrl_mem,
        pay_alloc,
        scheme=String("http"),
        host=String("live.example.com:80"),
    )
    var matched = mounted_disp.dispatch_request(req)
    assert_true(matched.matched)
    assert_equal(matched.route_name, "org_item")
    assert_true(req.has_route_table())

    var urls = _APP_ROUTES.bind(req)

    # Exercise live Rust `AsgiRouteTable.build_path` into `req.payload_allocator()`.
    assert_equal(req.route_path[_APP_CFG, "home"](), "/")
    assert_equal(req.route_path[_APP_CFG, "api_health"](), "/api/v1/health")

    var q_fmt: List[QueryParam] = [qparam("fmt", "json")]
    assert_equal(
        req.route_path[_APP_CFG, "order_detail"](
            param["id"](42), query=q_fmt, anchor="sec 1"
        ),
        "/orders/42?fmt=json#sec%201",
    )
    assert_equal(
        req.route_path[_APP_CFG, "org_item"](
            param["org"]("acme corp"), param["slug"]("hello world/café")
        ),
        expected_org_encoded,
    )
    assert_equal(
        req.route_path[_APP_CFG, "wiki_traverse"](
            param["traverse"]("docs/getting started")
        ),
        expected_wiki,
    )

    var q_pair: List[QueryParam] = [qparam("q", "a&b")]
    assert_equal(
        req.route_url[_APP_CFG, "org_item"](
            param["org"]("acme corp"),
            param["slug"]("hello world/café"),
            query=q_pair,
            anchor="top",
            scheme="https",
            port=443,
        ),
        "https://live.example.com/orgs/acme%20corp/items/hello%20world%2Fcaf%C3%A9?q=a%26b#top",
    )

    # `req.current_route_path` and `req.current_route_url` directly use the live mounted table.
    var q_page: List[QueryParam] = [qparam("page", 2)]
    assert_equal(
        req.current_route_path(
            param["slug"]("hello world/café"), query=q_page, anchor="rev 1"
        ),
        "/orgs/acme/items/hello%20world%2Fcaf%C3%A9?page=2#rev%201",
    )
    assert_equal(
        req.current_route_url(
            param["org"]("acme corp"), scheme="https", port=8443
        ),
        "https://live.example.com:8443/orgs/acme%20corp/items/espresso",
    )

    # Bound `urls.route_path` and `urls.current_route_path` also delegate to the live table.
    var events_elems: List[String] = [String("events")]
    assert_equal(
        urls.route_path["order_detail"](
            param["id"](Int64(99)), elements=events_elems
        ),
        "/orders/99/events",
    )
    assert_equal(
        urls.current_route_path(param["slug"]("flat white")),
        "/orgs/acme/items/flat%20white",
    )
    assert_equal(
        urls.current_route_url(
            param["slug"]("flat white"), app_url="https://cdn.example.com/sub/"
        ),
        "https://cdn.example.com/sub/orgs/acme/items/flat%20white",
    )

    # Prove live Rust `AsgiRouteTable` scalar codec validation fires on `{id:\d+}`.
    var bad_id_rejected = False
    try:
        _ = req.route_path[_APP_CFG, "order_detail"](param["id"]("not-a-num"))
    except err:
        assert_true(err.is_asgi())
        bad_id_rejected = True
    assert_true(bad_id_rejected)

    # Every temporary `RegionAllocation` from `build_path` must already be reclaimed.
    assert_equal(pay_mem.usage().active, 0)

    # Tear down all handles and assert strict zero leaks across both partitions.
    _ = urls
    _ = req^
    _ = mounted_disp^
    _ = exts^
    _ = pay_alloc^

    assert_equal(ctrl_mem.usage().active, 0)
    assert_equal(pay_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active_payload, 0)
    assert_equal(pay_mem.usage().active_payload, 0)

    _ = ctrl_mem^
    _ = pay_mem^
    _ = sealed^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
