"""Single source of truth for compile-time-verified capability includes, routes,
static views, and Pyramid traversal/resource URL builders in `examples/mer_traversal_cms`.
"""

from std.collections.string import StringSpan
from mer import (
    Configurator,
    GET,
    POST,
    QueryParam,
    mer_identity_sql,
    mer_retry,
    mer_sql,
    mer_tm,
    mer_web_security,
    param,
)
from mer.http.url_helpers import url_build_resource_path
from .db import (
    CmsEnv,
    CmsNode,
    CmsRetryPolicy,
    CmsTmPolicy,
    build_node_lineage,
)
from .traversal import CmsStaticAssets

comptime CMS_ROUTE_CFG = (
    Configurator()
    .include["sql"](mer_sql())
    .include["identity"](mer_identity_sql())
    .include["web_security"](mer_web_security())
    .include["retry"](mer_retry[CmsRetryPolicy, CmsEnv]())
    .include["tm"](mer_tm[CmsTmPolicy, NoneType, CmsEnv]())
    .add_static_view["static", "/static", CmsStaticAssets, is_vite=True]()
    .add_route["home", "/", GET]()
    .add_route["login", "/login", GET | POST]()
    .add_route["logout", "/logout", POST]()
    .add_route["search", "/search", GET]()
    .add_route["wiki_index", "/wiki/", GET]()
    .add_route[
        "wiki_traverse",
        "/wiki/*traverse",
        GET | POST,
        traverse="/wiki/*traverse",
    ]()
    .add_route["stream", "/stream", GET]()
)

comptime CMS_ROUTES = CMS_ROUTE_CFG.routes()


def _split_path_parts(path: StringSpan) -> List[String]:
    var out = List[String]()
    var raw = path.as_bytes()
    var n = len(raw)
    var pos = 0
    while pos < n:
        while pos < n and raw[pos] == UInt8(ord("/")):
            pos += 1
        if pos >= n:
            break
        var start = pos
        while pos < n and raw[pos] != UInt8(ord("/")):
            pos += 1
        out.append(String(StringSpan(unsafe_from_utf8=raw[start:pos])))
    return out^


def _join_rel_parts(parts: List[String]) -> String:
    var out = String("")
    for i in range(len(parts)):
        if i > 0:
            out += "/"
        out += parts[i]
    return out^


def cms_lineage_slugs(lineage: List[CmsNode]) -> List[String]:
    var slugs = List[String](capacity=len(lineage))
    for i in range(len(lineage)):
        slugs.append(lineage[i].slug.copy())
    return slugs^


def cms_rel_path_from_lineage(lineage: List[CmsNode]) -> String:
    return _join_rel_parts(cms_lineage_slugs(lineage))


def cms_rel_path(node_id: Int64, all_nodes: List[CmsNode]) -> String:
    return cms_rel_path_from_lineage(build_node_lineage(node_id, all_nodes))


def cms_wiki_path(
    slugs: List[String],
    virtual_root: String = String(""),
    elements: List[String] = List[String](),
) -> String:
    """Build a comptime-verified wiki traversal or `@@view` path with VHM stripping.
    """
    if virtual_root.byte_length() == 0:
        if len(slugs) == 0:
            if len(elements) == 0:
                return String(CMS_ROUTES.path["wiki_index"]())
            return CMS_ROUTES.path["wiki_traverse"](
                param["traverse"](_join_rel_parts(elements))
            )
        return CMS_ROUTES.path["wiki_traverse"](
            param["traverse"](_join_rel_parts(slugs)),
            elements=elements,
        )

    var traversed = _split_path_parts(CMS_ROUTES.path["wiki_index"]())
    for i in range(len(slugs)):
        traversed.append(slugs[i].copy())
    var out = url_build_resource_path(
        traversed,
        virtual_root,
        elements,
        List[QueryParam](),
        StaticString(""),
        StaticString(""),
    )
    if len(elements) == 0 and len(slugs) > 0:
        var raw = out.as_bytes()
        var n = len(raw)
        if n > 1 and raw[n - 1] == UInt8(ord("/")):
            return String(StringSpan(unsafe_from_utf8=raw[0 : n - 1]))
    return out^


def cms_node_path(
    node_id: Int64,
    all_nodes: List[CmsNode],
    virtual_root: String = String(""),
) -> String:
    return cms_wiki_path(
        cms_lineage_slugs(build_node_lineage(node_id, all_nodes)), virtual_root
    )


def cms_lineage_view_path(
    lineage: List[CmsNode],
    view: StaticString,
    virtual_root: String = String(""),
) -> String:
    var elems: List[String] = [String(view)]
    return cms_wiki_path(
        cms_lineage_slugs(lineage), virtual_root, elements=elems
    )


def cms_node_view_path(
    node_id: Int64,
    all_nodes: List[CmsNode],
    view: StaticString,
    virtual_root: String = String(""),
) -> String:
    return cms_lineage_view_path(
        build_node_lineage(node_id, all_nodes), view, virtual_root
    )


def cms_wiki_root_view_path(
    view: StaticString, virtual_root: String = String("")
) -> String:
    var elems: List[String] = [String(view)]
    return cms_wiki_path(List[String](), virtual_root, elements=elems)


def cms_child_path(
    parent_id: Int64,
    child_slug: String,
    all_nodes: List[CmsNode],
    virtual_root: String = String(""),
) -> String:
    var slugs = cms_lineage_slugs(build_node_lineage(parent_id, all_nodes))
    slugs.append(child_slug.copy())
    return cms_wiki_path(slugs, virtual_root)
