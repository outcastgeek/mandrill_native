"""Compile-time Pyramid `Configurator` (`CMS_CFG`) with direct `comptime` bindings for
`examples/mer_traversal_cms`.
"""

from mer import (
    EVENT_BEFORE_RENDER,
    GET,
    IdentitySecurityPolicy,
    MER_EXT_IDENTITY,
    MER_EXT_IDENTITY_SQL,
    MER_EXT_SQL,
    MER_EXT_WEB_SECURITY,
    MER_RETRY_TWEEN_NAME,
    MerConfigSpec,
    MerEffectCallableRootFactory,
    MerRenderer,
    MerSecurityPolicy,
    MerStaticAssetSource,
    POST,
    TWEEN_INGRESS,
    assert_configured_tweens_valid,
)
from mer.config import ext_active_segment_count, has_active_renderer
from .db import CmsEnv, CmsNode, verify_cms_db_comptime
from .pages import MarkdownRenderer
from .routes import CMS_ROUTES, CMS_ROUTE_CFG
from .traversal import CmsStaticAssets, SqlCmsRootFactory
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

# Policy/renderer/subscriber base extended directly by `CMS_CFG` so config-aware
# views (`remember`, `forget`, `render_to_response_for_config`, `notify_configured_before_render`)
# share ONE single source of truth with zero type recursion.
comptime _CMS_POLICY_CFG = (
    CMS_ROUTE_CFG.set_security_policy[IdentitySecurityPolicy[NoneType, CmsEnv]]()
    .add_permission["view"]()
    .add_permission["edit"]()
    .add_permission["delete"]()
    .set_default_csrf_options[True]()
    .set_root_factory[SqlCmsRootFactory]()
    .add_renderer["markdown", MarkdownRenderer]()
    .add_tween[
        "cms_headers",
        cms_headers_tween,
        under=TWEEN_INGRESS,
        over=MER_RETRY_TWEEN_NAME,
    ]()
    .add_subscriber[EVENT_BEFORE_RENDER, cms_before_render_subscriber]()
)

comptime _CmsPolicyCfgInner = type_of(_CMS_POLICY_CFG)


struct CmsPolicyCfg(Copyable, ImplicitlyCopyable, MerConfigSpec, Movable):
    """Nominal `MerConfigSpec` for CMS security policy, renderers, and `BeforeRender`."""

    comptime ActionsType = _CmsPolicyCfgInner.ActionsType
    comptime ExtensionsMask: UInt32 = _CmsPolicyCfgInner.ExtensionsMask
    comptime IdentityCapsMask: UInt32 = _CmsPolicyCfgInner.IdentityCapsMask
    comptime IdentityPoliciesMask: UInt32 = (
        _CmsPolicyCfgInner.IdentityPoliciesMask
    )
    comptime TaskWidthValue: Int = _CmsPolicyCfgInner.TaskWidthValue
    comptime AppStateType = _CmsPolicyCfgInner.AppStateType

    def __init__(out self):
        pass


comptime CMS_CFG = (
    _CMS_POLICY_CFG.add_view[
        home_view, route="home", renderer="html", method_mask=GET
    ]()
    .add_view[
        login_page_view, route="login", renderer="html", method_mask=GET
    ]()
    .add_view[
        login_submit_view[CmsPolicyCfg],
        route="login",
        renderer="html",
        method_mask=POST,
        exempt_csrf=True,
    ]()
    .add_view[
        logout_submit_view[CmsPolicyCfg],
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
        wiki_markdown_view[CmsPolicyCfg],
        route="wiki_traverse",
        ContextType=CmsNode,
        accept="text/markdown",
        renderer="markdown",
        permission="view",
        method_mask=GET,
    ]()
    .add_view[
        wiki_json_view[CmsPolicyCfg],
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
    verify_cms_db_comptime()
    comptime assert CMS_CFG.ExtensionsMask == (
        MER_EXT_SQL
        | MER_EXT_IDENTITY
        | MER_EXT_IDENTITY_SQL
        | MER_EXT_WEB_SECURITY
    ), (
        "mer_traversal_cms enables mer_sql() + mer_identity_sql() +"
        " mer_web_security()"
    )
    comptime assert (
        ext_active_segment_count(CMS_CFG.ExtensionsMask) == 8
    ), "mer_traversal_cms must carve 8 disjoint segments (5 core + sql + identity + web)"
    comptime assert CMS_CFG.Env == CmsEnv, "CMS_CFG.Env must equal CmsEnv"
    comptime assert (
        CMS_CFG.introspector().tween_count() == 3
    ), "CMS_CFG must register 3 active tweens (cms_headers, mer.retry, mer.tm)"
    comptime assert (
        CMS_CFG.introspector().permission_count() == 3
    ), "CMS_CFG must register 3 canonical permissions (view, edit, delete)"
    comptime assert conforms_to(
        MarkdownRenderer, MerRenderer
    ), "MarkdownRenderer must conform to MerRenderer"
    comptime assert conforms_to(
        IdentitySecurityPolicy[NoneType, CmsEnv], MerSecurityPolicy
    ), "IdentitySecurityPolicy must conform to MerSecurityPolicy"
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
    assert_configured_tweens_valid[CmsAppCfg, NoneType, CmsEnv]()
