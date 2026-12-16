"""Compile-time Pyramid `Configurator` (`CMS_CFG`) with direct `comptime` bindings for
`examples/mer_traversal_cms`.
"""

from mer import (
    EVENT_BEFORE_RENDER,
    GET,
    MER_EXT_SQL,
    MER_EXT_WEB_SECURITY,
    MerConfigSpec,
    MerEffectCallableRootFactory,
    MerRenderer,
    MerSecurityPolicy,
    MerStaticAssetSource,
    POST,
    TWEEN_EXCVIEW,
    TWEEN_INGRESS,
)
from mer.config import ext_active_segment_count, has_active_renderer
from mer.tweens import TweenOrder1, assert_tween_pipeline_matches_config
from .db import CmsEnv, CmsNode
from .pages import MarkdownRenderer
from .routes import CMS_ROUTES, CMS_ROUTE_CFG
from .traversal import CmsSecurityPolicy, CmsStaticAssets, SqlCmsRootFactory
from .views import (
    cms_before_render_subscriber,
    cms_forbidden_view,
    cms_headers_tween,
    cms_notfound_view,
    home_view,
    login_page_view,
    login_submit_view,
    logout_submit_view,
    search_html_view,
    search_json_view,
    stream_view,
    wiki_delete_post_view,
    wiki_edit_get_view,
    wiki_edit_post_view,
    wiki_history_view,
    wiki_html_view,
    wiki_index_view,
    wiki_json_view,
    wiki_markdown_view,
    wiki_new_post_view,
    wiki_restore_post_view,
)

comptime CMS_CFG = (
    CMS_ROUTE_CFG.set_security_policy[CmsSecurityPolicy]()
    .set_root_factory[SqlCmsRootFactory]()
    .add_renderer["markdown", MarkdownRenderer]()
    .add_tween[
        "cms_headers",
        cms_headers_tween,
        under=TWEEN_INGRESS,
        over=TWEEN_EXCVIEW,
    ]()
    .add_subscriber[EVENT_BEFORE_RENDER, cms_before_render_subscriber]()
    .add_view[home_view, route="home", renderer="html", method_mask=GET]()
    .add_view[
        login_page_view, route="login", renderer="html", method_mask=GET
    ]()
    .add_view[
        login_submit_view,
        route="login",
        renderer="html",
        method_mask=POST,
        exempt_csrf=True,
    ]()
    .add_view[
        logout_submit_view,
        route="logout",
        renderer="html",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        search_html_view,
        route="search",
        accept="text/html",
        renderer="html",
        method_mask=GET,
    ]()
    .add_view[
        search_json_view,
        route="search",
        accept="application/json",
        renderer="json",
        method_mask=GET,
    ]()
    .add_view[
        wiki_index_view,
        route="wiki_index",
        renderer="html",
        permission="view",
        method_mask=GET,
    ]()
    .add_view[
        wiki_html_view,
        route="wiki_traverse",
        ContextType=CmsNode,
        accept="text/html",
        renderer="html",
        permission="view",
        method_mask=GET,
    ]()
    .add_view[
        wiki_markdown_view,
        route="wiki_traverse",
        ContextType=CmsNode,
        accept="text/markdown",
        renderer="markdown",
        permission="view",
        method_mask=GET,
    ]()
    .add_view[
        wiki_json_view,
        route="wiki_traverse",
        ContextType=CmsNode,
        accept="application/json",
        renderer="json",
        permission="view",
        method_mask=GET,
    ]()
    .add_view[
        wiki_edit_get_view,
        route="wiki_traverse",
        ContextType=CmsNode,
        name="edit",
        renderer="html",
        permission="edit",
        method_mask=GET,
    ]()
    .add_view[
        wiki_edit_post_view,
        route="wiki_traverse",
        ContextType=CmsNode,
        name="edit",
        renderer="html",
        permission="edit",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        wiki_new_post_view,
        route="wiki_traverse",
        ContextType=CmsNode,
        name="new",
        renderer="html",
        permission="edit",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        wiki_history_view,
        route="wiki_traverse",
        ContextType=CmsNode,
        name="history",
        renderer="html",
        permission="view",
        method_mask=GET,
    ]()
    .add_view[
        wiki_restore_post_view,
        route="wiki_traverse",
        ContextType=CmsNode,
        name="restore",
        renderer="html",
        permission="edit",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        wiki_delete_post_view,
        route="wiki_traverse",
        ContextType=CmsNode,
        name="delete",
        renderer="html",
        permission="delete",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        stream_view, route="stream", renderer="suspense", method_mask=GET
    ]()
    .add_notfound_view[cms_notfound_view, renderer="html", append_slash=True]()
    .add_forbidden_view[cms_forbidden_view, renderer="html"]()
    .commit()
)

comptime _CmsCfgInner = type_of(CMS_CFG)


struct CmsAppCfg(Copyable, ImplicitlyCopyable, MerConfigSpec, Movable):
    """Nominal `MerConfigSpec` wrapper preventing recursive `ActionAppend` symbol bloat.
    """

    comptime ActionsType = _CmsCfgInner.ActionsType
    comptime ExtensionsMask: UInt32 = _CmsCfgInner.ExtensionsMask
    comptime IdentityCapsMask: UInt32 = _CmsCfgInner.IdentityCapsMask
    comptime IdentityPoliciesMask: UInt32 = _CmsCfgInner.IdentityPoliciesMask
    comptime TaskWidthValue: Int = _CmsCfgInner.TaskWidthValue
    comptime AppStateType = _CmsCfgInner.AppStateType

    def __init__(out self):
        pass


def verify_cms_compile_time_config():
    comptime assert CMS_CFG.ExtensionsMask == (
        MER_EXT_SQL | MER_EXT_WEB_SECURITY
    ), "mer_traversal_cms enables mer_sql() + mer_web_security()"
    comptime assert (
        ext_active_segment_count(CMS_CFG.ExtensionsMask) == 7
    ), "mer_traversal_cms must carve 7 segments"
    comptime assert CMS_CFG.Env == CmsEnv, "CMS_CFG.Env must equal CmsEnv"
    comptime assert conforms_to(
        MarkdownRenderer, MerRenderer
    ), "MarkdownRenderer must conform to MerRenderer"
    comptime assert conforms_to(
        CmsSecurityPolicy, MerSecurityPolicy
    ), "CmsSecurityPolicy must conform to MerSecurityPolicy"
    comptime assert conforms_to(
        SqlCmsRootFactory, MerEffectCallableRootFactory
    ), "SqlCmsRootFactory must conform to MerEffectCallableRootFactory"
    comptime assert conforms_to(
        CmsStaticAssets, MerStaticAssetSource
    ), "CmsStaticAssets must conform to MerStaticAssetSource"
    comptime assert has_active_renderer[
        type_of(CMS_CFG).ActionsType, StaticString("markdown")
    ](), "CMS_CFG must register active 'markdown' renderer"
    comptime assert CMS_ROUTES.path["home"]() == StaticString(
        "/"
    ), "CMS_ROUTES home route must resolve to /"
    comptime assert CMS_ROUTES.path["wiki_index"]() == StaticString(
        "/wiki/"
    ), "CMS_ROUTES wiki_index route must resolve to /wiki/"
    assert_tween_pipeline_matches_config[
        type_of(CMS_CFG), TweenOrder1[StaticString("cms_headers")]
    ]()
