"""Pure-Mojo `effect_html` workspace SSR components, safe Markdown-to-HTML renderer,
custom `"markdown"` `MerRenderer`, and single-tree HTML5 DSD Suspense page for
`examples/mer_traversal_cms`.
"""

from std.collections.string import StringSpan
from std.memory import Pointer, unsafe_memcpy
from effect import RegionAllocation, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiBytes
from effect_html import (
    HtmlBuilder,
    HtmlNode,
    HtmlSink,
    HtmlWrapper,
    HtmlWriter,
    NodeWrapper,
    Wrap,
    a,
    article,
    aside,
    attr,
    block,
    blockquote,
    body,
    bool_attr,
    button,
    code,
    data,
    data_nonempty,
    div,
    document,
    either,
    for_each,
    form,
    frag,
    h1,
    h2,
    h3,
    head,
    header,
    input,
    li,
    link,
    main_el,
    meta,
    nav,
    nonempty_attr,
    ol,
    p,
    pipe,
    pre,
    ref_node,
    section,
    shadow_root,
    slot,
    span,
    stream_outlet,
    strong,
    template,
    textarea,
    time_el,
    title,
    ul,
    when,
    when_attr,
    wrap,
)
from mer import (
    EmbeddedViteAssets,
    MerError,
    MerRenderGlobals,
    MerRenderer,
    MerResponse,
)
from .db import (
    CmsNode,
    CmsRecentRev,
    CmsRevision,
    CmsSearchHit,
    list_children_of,
)
from .routes import (
    CMS_ROUTES,
    cms_lineage_view_path,
    cms_node_path,
    cms_rel_path,
    cms_wiki_root_view_path,
)
from .ui import (
    CmsAclSelect,
    ui_alert_dialog,
    ui_alert_dialog_backdrop,
    ui_alert_dialog_close,
    ui_alert_dialog_content,
    ui_alert_dialog_description,
    ui_alert_dialog_title,
    ui_alert_dialog_trigger,
    ui_button,
    ui_dialog,
    ui_dialog_backdrop,
    ui_dialog_close,
    ui_dialog_content,
    ui_dialog_description,
    ui_dialog_title,
    ui_dialog_trigger,
    ui_field,
    ui_field_label,
    ui_input,
    ui_password_input,
    ui_password_input_toggle,
    ui_select,
    ui_select_content,
    ui_select_item,
    ui_select_trigger,
    ui_select_value,
    ui_switch,
    ui_switch_thumb,
    ui_tabs,
    ui_tabs_list,
    ui_tabs_panel,
    ui_tabs_tab,
    ui_textarea,
    ui_timeline,
    ui_timeline_connector,
    ui_timeline_description,
    ui_timeline_item,
    ui_timeline_marker,
    ui_timeline_time,
    ui_timeline_title,
    ui_toast,
    ui_toast_description,
    ui_toast_region,
    ui_toast_title,
    ui_toolbar,
    ui_toolbar_link,
    ui_toolbar_separator,
    ui_tree,
    ui_tree_group,
    ui_tree_item,
    ui_tree_item_indicator,
    ui_tree_item_label,
)

comptime CMS_CT_MARKDOWN: StaticString = StaticString(
    "text/markdown; charset=utf-8"
)
comptime CMS_SUSPENSE_SLOT_NAME: StaticString = StaticString("cms-feed")
comptime CMS_CSRF_FIELD_NAME: StaticString = StaticString("csrf_token")
comptime CMS_VITE_ASSETS = EmbeddedViteAssets["public/static"]
comptime CMS_CSS_HREF: StaticString = CMS_VITE_ASSETS.asset_url[
    "assets/styles/cms.css"
]()
comptime CMS_JS_SRC: StaticString = CMS_VITE_ASSETS.asset_url[
    "assets/js/cms.ts"
]()


# ---------------------------------------------------------------------------
# 1. Custom Pyramid `"markdown"` Renderer (`MerRenderer`)
# ---------------------------------------------------------------------------


@fieldwise_init
struct CmsMarkdownDoc(Copyable, UnsafeAuditedCapture):
    var node: CmsNode
    var path: String

    @staticmethod
    def audit_capture():
        CmsNode.audit_capture()


struct MarkdownRenderer(
    Copyable,
    Defaultable,
    ImplicitlyCopyable,
    MerRenderer,
    UnsafeAuditedCapture,
):
    comptime RendererName: StaticString = StaticString("markdown")
    comptime Value = CmsMarkdownDoc

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def default_content_type(self) -> StaticString:
        return CMS_CT_MARKDOWN

    def render(
        self,
        value: Self.Value,
        globals: MerRenderGlobals,
        alloc: RegionAllocator,
        max_bytes: Int,
    ) raises MerError[NoneType] -> MerResponse:
        if max_bytes <= 0:
            raise MerError[NoneType].config(
                String("MarkdownRenderer max_bytes must be strictly positive")
            )
        var site_name = String("Mer Traversal CMS")
        if case .some(ref s) = globals.get(String("site_name")):
            site_name = s.copy()
        var md = (
            String("# ")
            + value.node.title
            + "\n\n- Site: "
            + site_name
            + "\n- Path: `"
            + value.path
            + "`\n- Revision: "
            + String(value.node.current_rev)
            + "\n- Author: "
            + value.node.author
            + "\n- ACL: "
            + value.node.acl_preset
            + "\n\n"
            + value.node.body_md
            + "\n"
        )
        var raw = md.as_bytes()
        var n = len(raw)
        if n > max_bytes:
            raise MerError[NoneType].renderer_failed(
                String("Markdown output exceeds max_render_bytes")
            )
        var reg: RegionAllocation
        var body_bytes: AsgiBytes
        try:
            reg = alloc.allocate_bytes(n, 1)
            if n > 0:
                unsafe_memcpy(
                    dest=reg.mutable_span().unsafe_ptr(),
                    src=raw.unsafe_ptr(),
                    count=n,
                )
            body_bytes = AsgiBytes.from_allocation(alloc, reg^)
        except mem_err:
            raise MerError[NoneType].from_memory(mem_err)
        var disp = (
            String('inline; filename="') + value.node.slug + String('.md"')
        )
        return (
            MerResponse.bytes(
                body_bytes^,
                content_type=String(CMS_CT_MARKDOWN),
                status_code=UInt16(200),
            )
            .set_header(String("X-Mer-Renderer"), String("markdown"))
            .set_header(String("Content-Disposition"), disp)
        )


# ---------------------------------------------------------------------------
# 2. Safe Server-Side Markdown-to-HTML `HtmlNode` (`MarkdownProse`)
# ---------------------------------------------------------------------------


def _emit_inline_md(mut w: HtmlWriter, line: Span[mut=False, UInt8, _]):
    var n = len(line)
    var pos = 0
    var plain_start = 0
    while pos < n:
        if line[pos] == UInt8(ord("`")):
            var end_t = pos + 1
            while end_t < n and line[end_t] != UInt8(ord("`")):
                end_t += 1
            if end_t < n and end_t > pos + 1:
                if pos > plain_start:
                    w.text(StringSpan(unsafe_from_utf8=line[plain_start:pos]))
                w << code[StringSpan(unsafe_from_utf8=line[pos + 1 : end_t])]
                pos = end_t + 1
                plain_start = pos
                continue
        if (
            pos + 1 < n
            and line[pos] == UInt8(ord("*"))
            and line[pos + 1] == UInt8(ord("*"))
        ):
            var end_b = pos + 2
            while end_b + 1 < n and not (
                line[end_b] == UInt8(ord("*"))
                and line[end_b + 1] == UInt8(ord("*"))
            ):
                end_b += 1
            if end_b + 1 < n and end_b > pos + 2:
                if pos > plain_start:
                    w.text(StringSpan(unsafe_from_utf8=line[plain_start:pos]))
                w << strong[StringSpan(unsafe_from_utf8=line[pos + 2 : end_b])]
                pos = end_b + 2
                plain_start = pos
                continue
        pos += 1
    if plain_start < n:
        w.text(StringSpan(unsafe_from_utf8=line[plain_start:n]))


@fieldwise_init
struct MarkdownProse(Copyable, HtmlNode, UnsafeAuditedCapture):
    var source: String

    @staticmethod
    def audit_capture():
        pass

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var w = HtmlWriter(Pointer(to=sink))
        var raw = self.source.as_bytes()
        var n = len(raw)
        if n == 0:
            w << p(cls="cms-preview-empty")["No page content yet."]
            return
        var starts = List[Int]()
        var ends = List[Int]()
        var i = 0
        while i <= n:
            var ls = i
            while i < n and raw[i] != UInt8(10):
                i += 1
            var le = i - 1 if (i > ls and raw[i - 1] == UInt8(13)) else i
            starts.append(ls)
            ends.append(le)
            i += 1
        var lc = len(starts)
        var idx = 0
        while idx < lc:
            var s = starts[idx]
            var e = ends[idx]
            var ln = e - s
            if ln == 0:
                idx += 1
                continue
            if (
                ln >= 3
                and raw[s] == UInt8(ord("`"))
                and raw[s + 1] == UInt8(ord("`"))
                and raw[s + 2] == UInt8(ord("`"))
            ):
                idx += 1
                var code_buf = String("")
                var first = True
                while idx < lc:
                    var cs = starts[idx]
                    var ce = ends[idx]
                    if (
                        ce - cs >= 3
                        and raw[cs] == UInt8(ord("`"))
                        and raw[cs + 1] == UInt8(ord("`"))
                        and raw[cs + 2] == UInt8(ord("`"))
                    ):
                        idx += 1
                        break
                    if not first:
                        code_buf += "\n"
                    first = False
                    if ce > cs:
                        code_buf += StringSpan(unsafe_from_utf8=raw[cs:ce])
                    idx += 1
                w << pre[code[code_buf^]]
                continue
            if (
                ln > 4
                and raw[s] == UInt8(ord("#"))
                and raw[s + 1] == UInt8(ord("#"))
                and raw[s + 2] == UInt8(ord("#"))
                and raw[s + 3] == UInt8(32)
            ):
                with w.open(h3):
                    _emit_inline_md(w, raw[s + 4 : e])
                idx += 1
                continue
            if (
                ln > 3
                and raw[s] == UInt8(ord("#"))
                and raw[s + 1] == UInt8(ord("#"))
                and raw[s + 2] == UInt8(32)
            ):
                with w.open(h2):
                    _emit_inline_md(w, raw[s + 3 : e])
                idx += 1
                continue
            if ln > 2 and raw[s] == UInt8(ord("#")) and raw[s + 1] == UInt8(32):
                with w.open(h1):
                    _emit_inline_md(w, raw[s + 2 : e])
                idx += 1
                continue
            if ln > 2 and raw[s] == UInt8(ord(">")) and raw[s + 1] == UInt8(32):
                with w.open(blockquote):
                    with w.open(p):
                        _emit_inline_md(w, raw[s + 2 : e])
                idx += 1
                continue
            if (
                ln > 2
                and (raw[s] == UInt8(ord("-")) or raw[s] == UInt8(ord("*")))
                and raw[s + 1] == UInt8(32)
            ):
                with w.open(ul):
                    while idx < lc:
                        var us = starts[idx]
                        var ue = ends[idx]
                        if (
                            ue - us > 2
                            and (
                                raw[us] == UInt8(ord("-"))
                                or raw[us] == UInt8(ord("*"))
                            )
                            and raw[us + 1] == UInt8(32)
                        ):
                            with w.open(li):
                                _emit_inline_md(w, raw[us + 2 : ue])
                            idx += 1
                        else:
                            break
                continue
            with w.open(p):
                _emit_inline_md(w, raw[s:e])
            idx += 1


# ---------------------------------------------------------------------------
# 3. Shared `HtmlWriter` Loops & Per-Layer Composable Wrappers (`Wrap` & `HtmlPipe`)
# ---------------------------------------------------------------------------


def _default_expanded_csv(visible_nodes: List[CmsNode]) -> String:
    var out = String("")
    for i in range(len(visible_nodes)):
        if visible_nodes[i].kind == "folder":
            var rel = cms_rel_path(visible_nodes[i].id, visible_nodes)
            if out.byte_length() > 0:
                out += ","
            out += rel
    return out^


def _emit_tree_children(
    mut w: HtmlWriter,
    parent_id: Int64,
    visible_nodes: List[CmsNode],
    virtual_root: String,
    depth: Int,
):
    if depth > len(visible_nodes):
        return
    var kids = list_children_of(parent_id, visible_nodes)
    for i in range(len(kids)):
        ref node = kids[i]
        var rel = cms_rel_path(node.id, visible_nodes)
        var href = cms_node_path(node.id, visible_nodes, virtual_root)
        var is_branch = (
            node.kind == "folder"
            or len(list_children_of(node.id, visible_nodes)) > 0
        )
        with w.open(ui_tree_item(data["href"](href), value=rel)):
            (
                w
                << ui_tree_item_label[
                    when(is_branch)[ui_tree_item_indicator()],
                    span[node.title],
                ]
            )
            if is_branch:
                with w.open(ui_tree_group):
                    _emit_tree_children(
                        w, node.id, visible_nodes, virtual_root, depth + 1
                    )


struct _CmsChildCards[co: ImmOrigin, ao: ImmOrigin, vo: ImmOrigin](HtmlNode):
    var children: Span[mut=False, CmsNode, Self.co]
    var all_visible: Pointer[List[CmsNode], Self.ao]
    var virtual_root: Pointer[String, Self.vo]

    def __init__(
        out self,
        children: Span[mut=False, CmsNode, Self.co],
        ref[Self.ao] all_visible: List[CmsNode],
        ref[Self.vo] virtual_root: String,
    ):
        self.children = children
        self.all_visible = Pointer(to=all_visible)
        self.virtual_root = Pointer(to=virtual_root)

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        def emit_card(mut w: HtmlWriter, ch: CmsNode) {imm self}:
            var href = cms_node_path(
                ch.id, self.all_visible[], self.virtual_root[]
            )
            (
                w
                << a(cls="cms-child-card", href=href)[
                    span(cls="cms-child-card-title")[ch.title],
                    p(cls="cms-child-card-summary")[ch.summary],
                    span(cls="cms-meta-row")[
                        ch.kind, " · rev #", ch.current_rev
                    ],
                ]
            )

        when(len(self.children) > 0)[
            div(cls="cms-children-grid")[for_each(self.children, emit_card^)],
        ].emit_node(sink)


struct _CmsRecentRevs[ro: ImmOrigin](HtmlNode):
    var recent: Span[mut=False, CmsRecentRev, Self.ro]

    def __init__(out self, recent: Span[mut=False, CmsRecentRev, Self.ro]):
        self.recent = recent

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        when(len(self.recent) == 0)[p["No revisions recorded yet."]].or_else(
            ul(cls="cms-search-list")[
                for_each(
                    self.recent,
                    lambda [bo: MutOrigin, so: MutOrigin](mut w, rv): w
                    << li[
                        a(href=rv.node_path)[rv.node_title],
                        span(cls="cms-meta-row")[
                            "rev #",
                            rv.rev_num,
                            " by ",
                            rv.author,
                            " · ",
                            rv.note,
                            " (",
                            rv.created_at,
                            ")",
                        ],
                    ],
                ),
            ]
        ).emit_node(sink)


@fieldwise_init
struct CmsDocWrap(NodeWrapper, UnsafeAuditedCapture):
    """Outer HTML5 document layer (`document` / `head` / CSP nonce / assets / `body`).
    """

    var page_title: String
    var nonce: String
    var page_id: String
    var csrf_token: String
    var flash_msg: String
    var flash_tone: String

    @staticmethod
    def audit_capture():
        pass

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        var sec = HtmlBuilder.with_nonce(self.nonce)
        var has_flash = self.flash_msg.byte_length() > 0
        document(lang="en")[
            head[
                meta(charset="utf-8"),
                meta(
                    name="viewport",
                    content="width=device-width, initial-scale=1",
                ),
                sec.csp_nonce_meta(),
                title[self.page_title, " · Mer Traversal CMS"],
                link(rel="icon", href="data:,"),
                link(rel="stylesheet", href=CMS_CSS_HREF),
                sec.script_src(CMS_JS_SRC, module=True),
            ],
            body(
                data["cms-page"](self.page_id),
                data_nonempty["cms-csrf"](self.csrf_token),
                data_nonempty["cms-flash"](self.flash_msg),
                when_attr(has_flash, data["cms-flash-tone"](self.flash_tone)),
            )[ref_node(inner)],
        ].emit_node(sink)


def cms_document(
    var page_title: String,
    var nonce: String,
    *,
    var page_id: String = String(""),
    var csrf_token: String = String(""),
    var flash_msg: String = String(""),
    var flash_tone: String = String("info"),
) -> Wrap[CmsDocWrap]:
    """Build the outer HTML5 document wrapper owning only document-level metadata.
    """
    return wrap(
        CmsDocWrap(
            page_title^,
            nonce^,
            page_id^,
            csrf_token^,
            flash_msg^,
            flash_tone^,
        )
    )


@fieldwise_init
struct CmsWorkspaceWrap(NodeWrapper, UnsafeAuditedCapture):
    """Full CMS workspace shell (skip link, header, sidebar tree, main + flash, toasts, agent confirm).
    """

    var username: String
    var roles_label: String
    var primary_role: String
    var csrf_token: String
    var active_rel_path: String
    var flash_msg: String
    var search_query: String
    var virtual_root: String
    var visible_nodes: List[CmsNode]

    @staticmethod
    def audit_capture():
        CmsNode.audit_capture()

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        var sec = HtmlBuilder.with_csrf(self.csrf_token, CMS_CSRF_FIELD_NAME)
        var is_signed_in = self.username.byte_length() > 0
        var has_flash = self.flash_msg.byte_length() > 0
        var expanded = _default_expanded_csv(self.visible_nodes)

        def emit_tree(mut w: HtmlWriter) {imm self}:
            _emit_tree_children(
                w, Int64(0), self.visible_nodes, self.virtual_root, 0
            )

        frag[
            a(cls="cms-skip-link", href="#cms-main-content")[
                "Skip to main content"
            ],
            header(cls="cms-header")[
                div(cls="cms-header-inner")[
                    div(cls="cms-brand-group")[
                        a(cls="cms-brand", href=CMS_ROUTES.path["home"]())[
                            "Mer Traversal CMS"
                        ],
                        nav(cls="cms-top-links", aria_label="Primary")[
                            a(href=CMS_ROUTES.path["wiki_index"]())["Wiki"],
                            a(href=CMS_ROUTES.path["stream"]())["Live Feed"],
                        ],
                    ],
                    div(cls="cms-header-controls")[
                        form(
                            cls="cms-search-form",
                            method="get",
                            action=CMS_ROUTES.path["search"](),
                            role="search",
                        )[
                            ui_input(id="cms-search-input")[
                                input(
                                    type="search",
                                    name="q",
                                    value=self.search_query,
                                    placeholder="Search wiki...",
                                    aria_label="Wiki search query",
                                ),
                            ],
                            ui_button[button(type="submit")["Find pages"]],
                        ],
                        div(cls="cms-auth-bar")[
                            span(
                                data["role"](self.primary_role),
                                cls="cms-role-badge",
                            )[
                                either(
                                    is_signed_in,
                                    frag[
                                        self.username,
                                        " (",
                                        self.roles_label,
                                        ")",
                                    ],
                                    "Guest",
                                )
                            ],
                            when(is_signed_in)[
                                form(
                                    method="post",
                                    action=CMS_ROUTES.path["logout"](),
                                )[
                                    sec.csrf_hidden_input(),
                                    ui_button[
                                        button(type="submit")["Sign out"]
                                    ],
                                ],
                            ].or_else(
                                ui_button[
                                    a(href=CMS_ROUTES.path["login"]())[
                                        "Sign in"
                                    ]
                                ]
                            ),
                        ],
                    ],
                ],
            ],
            div(cls="cms-workspace")[
                aside(cls="cms-sidebar", aria_label="Wiki navigation")[
                    div(cls="cms-sidebar-header")[
                        h2(cls="cms-sidebar-title")["Wiki Tree"],
                    ],
                    ui_tree(
                        attr["mode"]("none"),
                        attr["default-expanded"](expanded),
                        nonempty_attr["current"](self.active_rel_path),
                        attr["expand-on-press"]("false"),
                        id="cms-nav-tree",
                        aria_label="Wiki navigation",
                    )[block(emit_tree^)],
                ],
                main_el(id="cms-main-content", cls="cms-main")[
                    when(has_flash)[
                        p(role="status", cls="cms-meta-row")[self.flash_msg],
                    ],
                    ref_node(inner),
                ],
            ],
            ui_toast_region(bool_attr["data-agent-hidden"](), id="cms-toasts")[
                template[ui_toast[ui_toast_title(), ui_toast_description()],],
            ],
            ui_alert_dialog(
                bool_attr["data-agent-hidden"](),
                id="agent-confirm-dialog",
                aria_label="Confirm Action",
            )[
                ui_alert_dialog_backdrop(hidden=True),
                ui_alert_dialog_content(hidden=True)[
                    ui_alert_dialog_title["Confirm Action"],
                    ui_alert_dialog_description(id="agent-confirm-description")[
                        "Confirm this action before continuing."
                    ],
                    div(cls="cms-dialog-actions")[
                        ui_alert_dialog_close[button(type="button")["Cancel"]],
                        ui_alert_dialog_close(value="confirm")[
                            button(data["variant"]("solid"), type="button")[
                                "Confirm"
                            ],
                        ],
                    ],
                ],
            ],
        ].emit_node(sink)


def cms_workspace(
    var username: String,
    var roles_label: String,
    var primary_role: String,
    var csrf_token: String,
    var active_rel_path: String,
    var flash_msg: String,
    var search_query: String,
    var virtual_root: String,
    var visible_nodes: List[CmsNode],
) -> Wrap[CmsWorkspaceWrap]:
    """Build the CMS workspace chrome wrapper owning only navigation, auth, search, and flash display.
    """
    return wrap(
        CmsWorkspaceWrap(
            username^,
            roles_label^,
            primary_role^,
            csrf_token^,
            active_rel_path^,
            flash_msg^,
            search_query^,
            virtual_root^,
            visible_nodes^,
        )
    )


@fieldwise_init
struct WrapCmsStreamShell(Copyable, HtmlWrapper, ImplicitlyCopyable):
    """Zero-byte `comptime` compact header + main shell for streaming DSD pages.
    """

    comptime Ctx = NoneType

    @staticmethod
    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](inner: Inner, ctx: NoneType, mut sink: HtmlSink[o]):
        _ = ctx
        frag[
            header(cls="cms-header")[
                div(cls="cms-header-inner")[
                    a(cls="cms-brand", href=CMS_ROUTES.path["home"]())[
                        "Mer Traversal CMS"
                    ],
                    a(href=CMS_ROUTES.path["wiki_index"]())["Back to Wiki"],
                ],
            ],
            main_el(cls="cms-main")[ref_node(inner)],
        ].emit_node(sink)


comptime cms_stream_shell = pipe[WrapCmsStreamShell]()


# ---------------------------------------------------------------------------
# 4. Dialogs & Page Bodies (Home, Wiki, Edit, History, Search, Login, Errors, Stream)
# ---------------------------------------------------------------------------


@fieldwise_init
struct _CmsNewNodeDialog[ao: ImmOrigin, co: ImmOrigin](HtmlNode):
    var action_url: StringSpan[Self.ao]
    var csrf_token: StringSpan[Self.co]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var csrf = HtmlBuilder.with_csrf(self.csrf_token, CMS_CSRF_FIELD_NAME)
        ui_dialog(id="cms-new-node-dialog")[
            ui_dialog_trigger[
                button(data["variant"]("solid"), type="button")["Add child"],
            ],
            ui_dialog_backdrop(hidden=True),
            ui_dialog_content(hidden=True)[
                ui_dialog_title["Create wiki item"],
                ui_dialog_description[
                    "Add a nested folder or Markdown page persisted in SQL."
                ],
                form(
                    id="cms-new-node-form",
                    cls="cms-dialog-form",
                    method="post",
                    action=self.action_url,
                )[
                    csrf.csrf_hidden_input(),
                    input(type="hidden", name="kind", value="page"),
                    input(type="hidden", name="acl_preset", value="public"),
                    ui_field(id="cms-new-title-field", name="title")[
                        ui_field_label["Title"],
                        ui_input(id="cms-new-title-input")[
                            input(
                                name="title",
                                placeholder="Page title",
                                required=True,
                            ),
                        ],
                    ],
                    ui_field(id="cms-new-slug-field", name="slug")[
                        ui_field_label["Slug"],
                        ui_input(id="cms-new-slug-input")[
                            input(
                                name="slug",
                                placeholder="url-slug",
                                required=True,
                            ),
                        ],
                    ],
                    div(cls="cms-form-grid")[
                        ui_field[
                            ui_field_label["Kind"],
                            ui_select(
                                attr["default-value"]("page"),
                                id="cms-new-kind-select",
                            )[
                                ui_select_trigger[
                                    button(type="button")[ui_select_value()],
                                ],
                                ui_select_content(hidden=True)[
                                    ui_select_item(value="page")["Page"],
                                    ui_select_item(value="folder")["Folder"],
                                ],
                            ],
                        ],
                        CmsAclSelect("cms-new-acl-select", "public"),
                    ],
                    div(cls="cms-dialog-actions")[
                        ui_dialog_close[button(type="button")["Cancel"]],
                        ui_button[
                            button(data["variant"]("solid"), type="submit")[
                                "Create item"
                            ],
                        ],
                    ],
                ],
            ],
        ].emit_node(sink)


@fieldwise_init
struct CmsHomeBodyNode(HtmlNode):
    var top_nodes: List[CmsNode]
    var all_visible: List[CmsNode]
    var recent: List[CmsRecentRev]
    var virtual_root: String

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        frag[
            div(cls="cms-page-header")[
                div[
                    h1(cls="cms-page-title")["Mer Traversal CMS"],
                    p(cls="cms-meta-row")[
                        "Turso MVCC hierarchical wiki powered by @mpkgs/mer"
                        " hybrid traversal, child-to-root ACLs, Data Protection"
                        " identity sessions, and @ui-sdk/web."
                    ],
                ],
                div(cls="cms-toolbar-row")[
                    ui_button[
                        a(
                            data["variant"]("solid"),
                            href=CMS_ROUTES.path["wiki_index"](),
                        )["Browse Wiki"],
                    ],
                    ui_button[
                        a(href=CMS_ROUTES.path["stream"]())["Live SQL Feed"],
                    ],
                ],
            ],
            _CmsChildCards(
                Span(self.top_nodes), self.all_visible, self.virtual_root
            ),
            section(cls="cms-card")[
                h2["Recent Revisions"],
                _CmsRecentRevs(Span(self.recent)),
            ],
        ].emit_node(sink)


@fieldwise_init
struct CmsWikiIndexBodyNode(HtmlNode):
    var top_nodes: List[CmsNode]
    var all_visible: List[CmsNode]
    var virtual_root: String
    var can_edit: Bool
    var csrf_token: String

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var new_action = cms_wiki_root_view_path("@@new", self.virtual_root)
        frag[
            div(cls="cms-page-header")[
                div[
                    h1(cls="cms-page-title")["Mer CMS Wiki"],
                    p(cls="cms-meta-row")[
                        "Select any folder or Markdown page from the hierarchy."
                    ],
                ],
                div(cls="cms-toolbar-row")[
                    when(self.can_edit)[
                        _CmsNewNodeDialog(new_action, self.csrf_token),
                    ],
                ],
            ],
            _CmsChildCards(
                Span(self.top_nodes), self.all_visible, self.virtual_root
            ),
        ].emit_node(sink)


@fieldwise_init
struct CmsWikiNodeBodyNode(HtmlNode):
    var node: CmsNode
    var node_path: String
    var lineage: List[CmsNode]
    var children: List[CmsNode]
    var all_visible: List[CmsNode]
    var virtual_root: String
    var can_edit: Bool
    var can_delete: Bool
    var csrf_token: String

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var csrf = HtmlBuilder.with_csrf(self.csrf_token, CMS_CSRF_FIELD_NAME)
        var edit_href = cms_lineage_view_path(
            self.lineage, "@@edit", self.virtual_root
        )
        var history_href = cms_lineage_view_path(
            self.lineage, "@@history", self.virtual_root
        )
        var new_action = cms_lineage_view_path(
            self.lineage, "@@new", self.virtual_root
        )
        var delete_action = cms_lineage_view_path(
            self.lineage, "@@delete", self.virtual_root
        )
        var st_attr: StaticString = (
            "published" if self.node.published else "draft"
        )
        var st_lbl: StaticString = (
            "Published" if self.node.published else "Draft"
        )

        def emit_crumb(mut w: HtmlWriter, item: CmsNode) {imm self}:
            var href = cms_node_path(
                item.id, self.all_visible, self.virtual_root
            )
            w << li[a(href=href)[item.title]]

        frag[
            nav(aria_label="Breadcrumb")[
                ol(cls="cms-breadcrumbs")[
                    li[a(href=CMS_ROUTES.path["wiki_index"]())["Wiki"]],
                    for_each(self.lineage, emit_crumb^),
                ],
            ],
            div(cls="cms-page-header")[
                div[
                    h1(cls="cms-page-title")[self.node.title],
                    div(cls="cms-meta-row")[
                        span(data["status"](st_attr), cls="cms-status-badge")[
                            st_lbl
                        ],
                        span[
                            self.node.kind,
                            " · rev #",
                            self.node.current_rev,
                            " · author: ",
                            self.node.author,
                            " · ACL: ",
                            self.node.acl_preset,
                        ],
                    ],
                ],
                div(cls="cms-toolbar-row")[
                    ui_toolbar(aria_label="Page actions")[
                        ui_toolbar_link[a(href=self.node_path)["View"]],
                        when(self.can_edit)[
                            ui_toolbar_link[a(href=edit_href)["Edit"]],
                        ],
                        ui_toolbar_link[a(href=history_href)["History"]],
                        ui_toolbar_separator(),
                        ui_toolbar_link[a(href=self.node_path)["Permalink"]],
                    ],
                    when(self.can_edit)[
                        _CmsNewNodeDialog(new_action, self.csrf_token),
                    ],
                    when(self.can_delete)[
                        form(
                            id="cms-delete-form",
                            method="post",
                            action=delete_action,
                        )[csrf.csrf_hidden_input()],
                        ui_alert_dialog(id="cms-delete-dialog")[
                            ui_alert_dialog_trigger[
                                button(type="button")["Delete page"],
                            ],
                            ui_alert_dialog_backdrop(hidden=True),
                            ui_alert_dialog_content(hidden=True)[
                                ui_alert_dialog_title["Delete wiki item?"],
                                ui_alert_dialog_description[
                                    "This permanently removes this item, its"
                                    " child pages, and revision history."
                                ],
                                div(cls="cms-dialog-actions")[
                                    ui_alert_dialog_close[
                                        button(type="button")["Cancel"]
                                    ],
                                    ui_alert_dialog_close(
                                        data["agent-confirm"](
                                            "Delete this item and any nested"
                                            " child pages"
                                        ),
                                        value="confirm",
                                    )[
                                        button(
                                            data["variant"]("destructive"),
                                            type="button",
                                        )["Delete forever"],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
            article(cls="cms-card cms-prose")[
                MarkdownProse(self.node.body_md.copy()),
            ],
            _CmsChildCards(
                Span(self.children), self.all_visible, self.virtual_root
            ),
        ].emit_node(sink)


@fieldwise_init
struct CmsEditBodyNode(HtmlNode):
    var node: CmsNode
    var node_path: String
    var edit_action: String
    var csrf_token: String

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var csrf = HtmlBuilder.with_csrf(self.csrf_token, CMS_CSRF_FIELD_NAME)
        var pub_val: StaticString = "1" if self.node.published else "0"
        frag[
            div(cls="cms-page-header")[
                h1(cls="cms-page-title")["Edit: ", self.node.title],
            ],
            form(
                id="cms-edit-form",
                cls="cms-editor-form cms-card",
                method="post",
                action=self.edit_action,
            )[
                csrf.csrf_hidden_input(),
                input(type="hidden", name="published", value=pub_val),
                input(
                    type="hidden",
                    name="acl_preset",
                    value=self.node.acl_preset,
                ),
                div(cls="cms-editor-meta-grid")[
                    ui_field(name="title")[
                        ui_field_label["Title"],
                        ui_input[
                            input(
                                name="title",
                                value=self.node.title,
                                required=True,
                            ),
                        ],
                    ],
                    ui_field(name="summary")[
                        ui_field_label["Summary"],
                        ui_input[
                            input(name="summary", value=self.node.summary)
                        ],
                    ],
                ],
                div(cls="cms-editor-meta-grid")[
                    div(cls="cms-switch-field")[
                        span["Published"],
                        ui_switch(
                            bool_attr["default-checked"](self.node.published),
                            id="cms-published-switch",
                        )[ui_switch_thumb()],
                    ],
                    CmsAclSelect("cms-acl-select", self.node.acl_preset),
                ],
                ui_tabs(attr["default-value"]("write"), id="cms-editor-tabs")[
                    ui_tabs_list(aria_label="Editor mode")[
                        ui_tabs_tab(value="write")[
                            button(type="button")["Write"]
                        ],
                        ui_tabs_tab(value="preview")[
                            button(type="button")["Preview"]
                        ],
                    ],
                    ui_tabs_panel(value="write")[
                        ui_textarea(id="cms-edit-body")[
                            textarea(
                                self.node.body_md,
                                name="body_md",
                                aria_label="Markdown content",
                            ),
                        ],
                    ],
                    ui_tabs_panel(value="preview", hidden=True)[
                        article(
                            id="cms-markdown-preview",
                            cls="cms-prose cms-preview-pane",
                        )[MarkdownProse(self.node.body_md.copy())],
                    ],
                ],
                ui_field(name="note")[
                    ui_field_label["Revision note"],
                    ui_input[
                        input(
                            name="note", placeholder="Describe your changes..."
                        ),
                    ],
                ],
                div(cls="cms-editor-actions")[
                    ui_button[a(href=self.node_path)["Cancel"]],
                    ui_button[
                        button(data["variant"]("solid"), type="submit")[
                            "Save Revision"
                        ],
                    ],
                ],
            ],
        ].emit_node(sink)


@fieldwise_init
struct CmsHistoryBodyNode(HtmlNode):
    var node: CmsNode
    var node_path: String
    var restore_action: String
    var revisions: List[CmsRevision]
    var can_edit: Bool
    var csrf_token: String

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        def emit_rev(mut w: HtmlWriter, rv: CmsRevision) {imm self}:
            var csrf = HtmlBuilder.with_csrf(
                self.csrf_token, CMS_CSRF_FIELD_NAME
            )
            var is_cur = rv.rev_num == self.node.current_rev
            var st: StaticString = "current" if is_cur else "complete"
            var rev_s = String(rv.rev_num)
            var rev_val = String("rev-") + rev_s
            (
                w
                << ui_timeline_item(attr["status"](st), value=rev_val)[
                    ui_timeline_marker(),
                    ui_timeline_connector(),
                    ui_timeline_title[
                        "Revision #", rv.rev_num, " — ", rv.title
                    ],
                    ui_timeline_time[
                        time_el(datetime=rv.created_at)[rv.created_at]
                    ],
                    ui_timeline_description[
                        "Author: ", rv.author, " · ", rv.note
                    ],
                    when(self.can_edit and not is_cur)[
                        div(cls="cms-timeline-actions")[
                            form(method="post", action=self.restore_action)[
                                csrf.csrf_hidden_input(),
                                input(
                                    type="hidden", name="rev_num", value=rev_s
                                ),
                                ui_button[
                                    button(type="submit")[
                                        "Restore rev #", rv.rev_num
                                    ],
                                ],
                            ],
                        ],
                    ],
                ]
            )

        frag[
            div(cls="cms-page-header")[
                h1(cls="cms-page-title")["Revision History: ", self.node.title],
                ui_button[a(href=self.node_path)["Back to page"]],
            ],
            ui_timeline(
                id="cms-history-timeline", aria_label="Revision history"
            )[for_each(self.revisions, emit_rev^)],
        ].emit_node(sink)


@fieldwise_init
struct CmsSearchBodyNode(HtmlNode):
    var query: String
    var hits: List[CmsSearchHit]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        frag[
            div(cls="cms-page-header")[
                div[
                    h1(cls="cms-page-title")[
                        either(
                            self.query.byte_length() > 0,
                            frag['Search results for "', self.query, '"'],
                            "Search Wiki",
                        )
                    ],
                    p(cls="cms-meta-row")[len(self.hits), " matching page(s)"],
                ],
            ],
            when(len(self.hits) == 0)[
                div(cls="cms-card")[p["No matching wiki pages found."]]
            ].or_else(
                ul(cls="cms-search-list")[
                    for_each(
                        self.hits,
                        lambda [bo: MutOrigin, so: MutOrigin](mut w, hit): w
                        << li(cls="cms-card")[
                            h2[a(href=hit.path)[hit.node.title]],
                            p[hit.node.summary],
                            span(cls="cms-meta-row")[
                                hit.path,
                                " · ",
                                hit.node.kind,
                                " · rev #",
                                hit.node.current_rev,
                            ],
                        ],
                    ),
                ]
            ),
        ].emit_node(sink)


struct CmsLoginBodyNode(HtmlNode):
    var error_message: String

    def __init__(out self, error_message: String = String("")):
        self.error_message = error_message.copy()

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        div(cls="cms-login-shell cms-card")[
            h1(cls="cms-page-title")["Sign in"],
            when(self.error_message.byte_length() > 0)[
                p(cls="cms-error-banner", role="alert")[self.error_message],
            ],
            form(
                cls="cms-login-form",
                method="post",
                action=CMS_ROUTES.path["login"](),
            )[
                ui_field(name="username")[
                    ui_field_label["Username"],
                    ui_input[
                        input(
                            name="username",
                            autocomplete="username",
                            required=True,
                        ),
                    ],
                ],
                ui_field(name="password")[
                    ui_field_label["Password"],
                    ui_password_input(name="password")[
                        input(
                            type="password",
                            autocomplete="current-password",
                            required=True,
                        ),
                        ui_password_input_toggle[
                            button(type="button", aria_label="Show password"),
                        ],
                    ],
                ],
                ui_button[
                    button(data["variant"]("solid"), type="submit")["Sign in"],
                ],
            ],
            p(cls="cms-meta-row")[
                "Demo accounts: editor / Editor-Demo-1! (edit), admin /"
                " Admin-Demo-1! (all permissions), viewer / Viewer-Demo-1!"
                " (read-only)."
            ],
        ].emit_node(sink)


@fieldwise_init
struct CmsErrorBodyNode(HtmlNode):
    var status_code: UInt16
    var heading: String
    var detail: String
    var req_path: String

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var is_403 = self.status_code == UInt16(403)
        section(cls="cms-card")[
            h1(cls="cms-page-title")[Int(self.status_code), " ", self.heading],
            p(cls="cms-error-banner")[self.detail],
            p(cls="cms-meta-row")["Requested path: ", code[self.req_path]],
            when(is_403)[
                p[
                    "Sign in with an editor or admin account to unlock"
                    " restricted folders and write actions."
                ],
            ],
            div(cls="cms-toolbar-row")[
                when(is_403)[
                    ui_button[
                        a(
                            data["variant"]("solid"),
                            href=CMS_ROUTES.path["login"](),
                        )["Sign in"],
                    ],
                ],
                ui_button[
                    a(href=CMS_ROUTES.path["wiki_index"]())["Back to Wiki"],
                ],
            ],
        ].emit_node(sink)


@fieldwise_init
struct CmsStreamSuspenseHost(
    Copyable, HtmlNode, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Declarative Shadow DOM suspense host with a single `stream_outlet()`."""

    @staticmethod
    def audit_capture():
        pass

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        div(id="cms-suspense-host")[
            shadow_root[
                slot(name=CMS_SUSPENSE_SLOT_NAME)[
                    p(cls="cms-meta-row")["Loading live SQL revisions..."],
                ],
            ],
            stream_outlet(),
        ].emit_node(sink)


@fieldwise_init
struct CmsStreamFeedSlotNode(Copyable, HtmlNode, UnsafeAuditedCapture):
    var recent: List[CmsRecentRev]

    @staticmethod
    def audit_capture():
        CmsRecentRev.audit_capture()

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        section(cls="cms-card")[
            h2["Resolved Wiki Revision Feed"],
            _CmsRecentRevs(Span(self.recent)),
        ].emit_node(sink)
