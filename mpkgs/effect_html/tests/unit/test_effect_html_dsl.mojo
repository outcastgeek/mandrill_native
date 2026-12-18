"""100% pure-Mojo Phase G0 DSL unit tests for `effect_html` (zero ASGI/Rust linkage)."""

from std.collections import Array
from std.collections.string import StringSpan
from std.testing import assert_equal, assert_false, assert_raises, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionAllocator,
    RegionKey,
    SealedPlan,
)
from effect.core.capture import require_owned_capture
from effect_html import (
    AttrBag,
    AttrEntryKind,
    HTML_CAP_ALL,
    HTML_CAP_DATASTAR,
    HtmlAttrEscapedWriter,
    HtmlBuilder,
    HtmlError,
    HtmlErrorKind,
    HtmlEscapedWriter,
    HtmlNode,
    HtmlPipe,
    HtmlSink,
    HtmlWrapper,
    HtmlWriter,
    NodeWrapper,
    PrefixedWritableAttr,
    Tag,
    VoidTag,
    Wrap,
    WritableAttr,
    a,
    aria,
    aria_w,
    article,
    aside,
    attr_w,
    block,
    blockquote,
    body,
    br,
    button,
    chain,
    cls,
    code,
    data,
    data_nonempty,
    data_w,
    div,
    document,
    each,
    each_block,
    either,
    em,
    footer,
    for_each,
    form,
    frag,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    head,
    header,
    hr,
    img,
    input,
    label,
    li,
    link,
    main_el,
    measure_html,
    measure_split_html,
    meta,
    nav,
    nonempty_attr,
    nonempty_url_attr,
    ol,
    option,
    p,
    pipe,
    pre,
    ref_node,
    render_split_allocations,
    render_to_allocation,
    repeat,
    script_json,
    section,
    select,
    shadow_root,
    slot,
    span,
    stream_outlet,
    strong,
    style,
    table,
    tbody,
    td,
    textarea,
    tfoot,
    th,
    thead,
    thread,
    time_el,
    title,
    tr,
    ul,
    when,
    when_attr,
    when_some,
    wrap,
)


struct _DslHtmlSeg:
    pass


comptime _HTML_SLOTS = 8
comptime _HTML_SLOT_BYTES = 4096


def _make_html_region() raises -> (
    Tuple[SealedPlan, PreparedMemory, RegionAllocator]
):
    var part = Partition[_DslHtmlSeg](
        _HTML_SLOTS, _HTML_SLOT_BYTES, alignment=CACHE_LINE_ALIGNMENT
    )
    var root_bytes = PreparedMemory.storage_bytes(0, 0, CACHE_LINE_ALIGNMENT)
    var aligned_start = (
        (root_bytes + CACHE_LINE_ALIGNMENT - 1) // CACHE_LINE_ALIGNMENT
    ) * CACHE_LINE_ALIGNMENT
    var total_bytes = aligned_start + part.storage_bytes()
    var plan = MemoryPlan(total_bytes, alignment=CACHE_LINE_ALIGNMENT)
    var html_reg = plan.partition(part)
    var sealed = plan^.seal()
    var html_mem = html_reg.select(RegionKey[_DslHtmlSeg]()).try_clone()
    var html_alloc = RegionAllocator(html_mem)
    return (sealed^, html_mem^, html_alloc^)


def _render_regional[
    Node: HtmlNode
](
    node: Node,
    alloc: RegionAllocator,
    mem: PreparedMemory,
    max_bytes: Int = _HTML_SLOT_BYTES,
) raises -> String:
    var expected_len = measure_html(node, max_bytes)
    var rendered = render_to_allocation(node, alloc, max_bytes)
    assert_equal(len(rendered), expected_len)
    var text = String(StringSpan(unsafe_from_utf8=rendered.as_span()))
    _ = rendered^
    assert_equal(mem.usage().active, 0)
    return text^


@fieldwise_init
struct _WritableBadge(Copyable, Movable, Writable):
    var label: StaticString
    var count: Int

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.label, ":", self.count)


@fieldwise_init
struct _MoveOnlyWritable(Movable, Writable):
    var prefix: StaticString
    var code: Int
    var note: StaticString

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.prefix, "#", self.code, " ", self.note)


@fieldwise_init
struct _ChunkedSpanWritable[origin: ImmOrigin](Movable, Writable):
    var head: StaticString
    var tail: StringSpan[Self.origin]

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.head)
        writer.write(self.tail)


struct _LayoutShell[Body: HtmlNode](HtmlNode):
    var page_title: StaticString
    var body: Self.Body

    def __init__(out self, page_title: StaticString, var body: Self.Body):
        self.page_title = page_title
        self.body = body^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var shell = section(cls="layout")[
            header[h1[self.page_title]],
            main_el(cls="content")[ref_node(self.body)],
        ]
        shell.emit_node(sink)


def test_all_html5_tags_and_void_tags() raises:
    var sealed, mem, alloc = _make_html_region()
    comptime wbr = VoidTag["wbr"]()

    var doc_node = document(lang="en", dir="ltr")[
        head[
            meta(charset="utf-8"),
            meta(name="viewport", content="width=device-width"),
            link(rel="stylesheet", href="/app.css", type="text/css"),
            title["My Page"],
        ],
        body(cls="page")[
            header[
                nav[a(href="/home", target="_self", rel="bookmark")["Home"]]
            ],
            main_el[
                section[
                    article[
                        h1["H1"],
                        h2["H2"],
                        h3["H3"],
                        h4["H4"],
                        h5["H5"],
                        h6["H6"],
                        p[
                            "Text ",
                            strong["bold"],
                            " ",
                            em["ital"],
                            " ",
                            code["x=1"],
                            br,
                            wbr,
                            span["end"],
                        ],
                        pre["line1\nline2"],
                        blockquote["Quote"],
                        time_el(datetime="2026-12-16")["Dec 16"],
                    ],
                    aside["Side"],
                ],
                hr,
                hr(cls="sep"),
                br(cls="brk"),
                wbr(id="w1"),
                div(id="empty-div"),
            ],
            footer["Footer"],
        ],
    ]
    assert_equal(
        _render_regional(doc_node, alloc, mem),
        (
            '<!DOCTYPE html><html lang="en" dir="ltr"><head><meta'
            ' charset="utf-8"><meta name="viewport"'
            ' content="width=device-width"><link rel="stylesheet"'
            ' href="/app.css" type="text/css"><title>My Page</title></head>'
            '<body class="page"><header><nav><a href="/home" target="_self"'
            ' rel="bookmark">Home</a></nav></header><main><section><article>'
            "<h1>H1</h1><h2>H2</h2><h3>H3</h3><h4>H4</h4><h5>H5</h5><h6>H6</h6>"
            "<p>Text <strong>bold</strong> <em>ital</em>"
            " <code>x=1</code><br><wbr><span>end</span></p>"
            "<pre>line1\nline2</pre><blockquote>Quote</blockquote>"
            '<time datetime="2026-12-16">Dec 16</time></article>'
            '<aside>Side</aside></section><hr><hr class="sep"><br class="brk">'
            '<wbr id="w1"><div id="empty-div"></div></main>'
            "<footer>Footer</footer></body></html>"
        ),
    )

    var list_and_table = div[
        ul[li["One"], li["Two"]],
        ol[li["First"]],
        table[
            thead[tr[th["Col"]]],
            tbody[tr[td["Val"]]],
            tfoot[tr[td["Sum"]]],
        ],
    ]
    assert_equal(
        _render_regional(list_and_table, alloc, mem),
        (
            "<div><ul><li>One</li><li>Two</li></ul><ol><li>First</li></ol>"
            "<table><thead><tr><th>Col</th></tr></thead>"
            "<tbody><tr><td>Val</td></tr></tbody>"
            "<tfoot><tr><td>Sum</td></tr></tfoot></table></div>"
        ),
    )

    var form_and_media = form(
        action="/save",
        method="post",
        enctype="multipart/form-data",
        novalidate=True,
    )[
        label(for_="email")["Email"],
        input(
            type="email",
            name="email",
            value="a@b.c",
            placeholder="you@x.com",
            required=True,
            readonly=True,
            id="email",
        ),
        select(name="role", required=True, multiple=True)[
            option(value="admin", selected=True)["Admin"],
            option(value="guest", disabled=True)["Guest"],
        ],
        textarea(
            "<b>Hello & 'world'</b>",
            name="bio",
            rows="4",
            cols="40",
            placeholder="Bio",
            required=True,
        ),
        img(
            src="/logo.png",
            alt="Logo",
            width="64",
            height="32",
            loading="lazy",
        ),
        button(type="submit", name="act", value="go", disabled=True)["Save"],
    ]
    assert_equal(
        _render_regional(form_and_media, alloc, mem),
        (
            '<form action="/save" method="post"'
            ' enctype="multipart/form-data" novalidate>'
            '<label for="email">Email</label>'
            '<input id="email" name="email" value="a@b.c" type="email"'
            ' placeholder="you@x.com" required readonly>'
            '<select name="role" required multiple>'
            '<option value="admin" selected>Admin</option>'
            '<option value="guest" disabled>Guest</option>'
            "</select>"
            '<textarea name="bio" rows="4" cols="40" placeholder="Bio"'
            " required>&lt;b&gt;Hello &amp; &#x27;world&#x27;&lt;/b&gt;"
            "</textarea>"
            '<img src="/logo.png" alt="Logo" width="64" height="32"'
            ' loading="lazy">'
            '<button name="act" value="go" type="submit" disabled>Save</button>'
            "</form>"
        ),
    )

    var dsd_open = div(id="host")[
        shadow_root[slot(name="content")[p["Fallback"]]],
        span(slot="content")["Slotted"],
    ]
    assert_equal(
        _render_regional(dsd_open, alloc, mem),
        (
            '<div id="host"><template shadowrootmode="open">'
            '<slot name="content"><p>Fallback</p></slot></template>'
            '<span slot="content">Slotted</span></div>'
        ),
    )

    var dsd_closed = div[
        shadow_root(
            mode="closed",
            delegates_focus=True,
            clonable=True,
            serializable=True,
        )[slot["Default"]],
    ]
    assert_equal(
        _render_regional(dsd_closed, alloc, mem),
        (
            '<div><template shadowrootmode="closed"'
            " shadowrootdelegatesfocus shadowrootclonable"
            " shadowrootserializable><slot>Default</slot></template></div>"
        ),
    )

    var dsd_subscript = div[shadow_root[mode="closed"][p["Inside"]]]
    assert_equal(
        _render_regional(dsd_subscript, alloc, mem),
        '<div><template shadowrootmode="closed"><p>Inside</p></template></div>',
    )

    with assert_raises(error=HtmlError.invalid_attribute_name()):
        _ = render_to_allocation(
            div[shadow_root(mode="bogus")[p["Nope"]]],
            alloc,
            _HTML_SLOT_BYTES,
        )
    assert_equal(mem.usage().active, 0)
    _ = sealed^


def test_custom_elements_ui_sdk() raises:
    var sealed, mem, alloc = _make_html_region()
    comptime ui_dialog = Tag["ui-dialog"]()
    comptime ui_dialog_backdrop = Tag["ui-dialog-backdrop"]()
    comptime ui_dialog_content = Tag["ui-dialog-content"]()
    comptime ui_dialog_title = Tag["ui-dialog-title"]()
    comptime ui_dialog_close = Tag["ui-dialog-close"]()

    assert_equal(
        _render_regional(ui_dialog_backdrop(hidden=True), alloc, mem),
        "<ui-dialog-backdrop hidden></ui-dialog-backdrop>",
    )

    var dlg = ui_dialog(
        data["state"]("closed"), id="confirm-dialog", open_=True
    )[
        ui_dialog_backdrop(hidden=True),
        ui_dialog_content(cls="dialog-panel", role="dialog")[
            ui_dialog_title["Confirm action"],
            p["Proceed?"],
            ui_dialog_close(cls="close-btn")["Dismiss"],
        ],
    ]
    assert_equal(
        _render_regional(dlg, alloc, mem),
        (
            '<ui-dialog id="confirm-dialog" open data-state="closed">'
            "<ui-dialog-backdrop hidden></ui-dialog-backdrop>"
            '<ui-dialog-content role="dialog" class="dialog-panel">'
            "<ui-dialog-title>Confirm action</ui-dialog-title>"
            "<p>Proceed?</p>"
            '<ui-dialog-close class="close-btn">Dismiss</ui-dialog-close>'
            "</ui-dialog-content></ui-dialog>"
        ),
    )
    assert_equal(mem.usage().active, 0)
    _ = sealed^


def test_writable_children_and_xss_auto_escaping() raises:
    var sealed, mem, alloc = _make_html_region()

    var owned_xss = String("<script>&\"'</script>")
    var static_xss: StaticString = '<img src=x onerror="&\'">'
    var span_backing = String("<span>&\"'</span>")
    var span_xss = StringSpan(span_backing)
    var pos_int: Int = 42
    var neg_int: Int = -7
    var zero_int: Int = 0

    assert_equal(
        _render_regional(p[owned_xss.copy()], alloc, mem),
        "<p>&lt;script&gt;&amp;&quot;&#x27;&lt;/script&gt;</p>",
    )
    assert_equal(
        _render_regional(p[static_xss], alloc, mem),
        "<p>&lt;img src=x onerror=&quot;&amp;&#x27;&quot;&gt;</p>",
    )
    assert_equal(
        _render_regional(p[span_xss], alloc, mem),
        "<p>&lt;span&gt;&amp;&quot;&#x27;&lt;/span&gt;</p>",
    )
    assert_equal(
        _render_regional(
            p["Count=", pos_int, " delta=", neg_int, " zero=", zero_int],
            alloc,
            mem,
        ),
        "<p>Count=42 delta=-7 zero=0</p>",
    )
    assert_equal(
        _render_regional(
            div[_WritableBadge(StaticString("<b&'\"1>"), 3)], alloc, mem
        ),
        "<div>&lt;b&amp;&#x27;&quot;1&gt;:3</div>",
    )
    assert_equal(
        _render_regional(div(title="<script>&\"'")["ok"], alloc, mem),
        '<div title="&lt;script&gt;&amp;&quot;&#x27;">ok</div>',
    )

    var nul_bytes: Array[UInt8, 3] = [
        UInt8(ord("a")),
        UInt8(0),
        UInt8(ord("b")),
    ]
    var nul_span = StringSpan(unsafe_from_utf8=Span(nul_bytes))
    with assert_raises(error=HtmlError.null_byte()):
        _ = render_to_allocation(p[nul_span], alloc, _HTML_SLOT_BYTES)
    assert_equal(mem.usage().active, 0)
    _ = sealed^


def test_url_attr_sanitization() raises:
    var sealed, mem, alloc = _make_html_region()
    var ctx = HtmlBuilder[HTML_CAP_ALL, ImmStaticOrigin].with_request_context[
        HTML_CAP_ALL, ImmStaticOrigin, ImmStaticOrigin, ImmStaticOrigin
    ](
        csrf_field_name="_csrf",
        nonce=StringSpan("n1"),
        csrf_token=StringSpan("t1"),
        locale=StringSpan("en"),
    )

    assert_equal(
        _render_regional(a(href="javascript:alert(1)")["JS"], alloc, mem),
        '<a href="">JS</a>',
    )
    assert_equal(
        _render_regional(a(href="JavaScript:alert(1)")["JS2"], alloc, mem),
        '<a href="">JS2</a>',
    )
    assert_equal(
        _render_regional(a(href="  \tjava\nscript:evil()")["Obf"], alloc, mem),
        '<a href="">Obf</a>',
    )
    assert_equal(
        _render_regional(a(href="vbscript:msgbox(1)")["VB"], alloc, mem),
        '<a href="">VB</a>',
    )
    assert_equal(
        _render_regional(
            a(href="https://example.com/a?x=1&y=2")["Safe"], alloc, mem
        ),
        '<a href="https://example.com/a?x=1&amp;y=2">Safe</a>',
    )

    assert_equal(
        _render_regional(
            form(action="javascript:evil()", method="post")["F1"], alloc, mem
        ),
        '<form action="" method="post">F1</form>',
    )
    assert_equal(
        _render_regional(
            form(action="VbScRiPt:evil()", method="post")["F2"], alloc, mem
        ),
        '<form action="" method="post">F2</form>',
    )
    assert_equal(
        _render_regional(
            form(action="/submit?ok=1&v=2", method="post")["F3"], alloc, mem
        ),
        '<form action="/submit?ok=1&amp;v=2" method="post">F3</form>',
    )

    assert_equal(
        _render_regional(
            link(rel="stylesheet", href="javascript:evil()"), alloc, mem
        ),
        '<link rel="stylesheet" href="">',
    )
    assert_equal(
        _render_regional(
            link(rel="stylesheet", href="vbscript:evil()"), alloc, mem
        ),
        '<link rel="stylesheet" href="">',
    )
    assert_equal(
        _render_regional(
            link(rel="stylesheet", href="/css/main.css?v=1&t=2"), alloc, mem
        ),
        '<link rel="stylesheet" href="/css/main.css?v=1&amp;t=2">',
    )

    assert_equal(
        _render_regional(img(src="javascript:evil()", alt="x"), alloc, mem),
        '<img src="" alt="x">',
    )
    assert_equal(
        _render_regional(img(src="vbscript:evil()", alt="x"), alloc, mem),
        '<img src="" alt="x">',
    )
    assert_equal(
        _render_regional(img(src="/img/a.png?w=1&h=2", alt="x"), alloc, mem),
        '<img src="/img/a.png?w=1&amp;h=2" alt="x">',
    )

    assert_equal(
        _render_regional(
            button(formaction="javascript:evil()", type="submit")["B"],
            alloc,
            mem,
        ),
        '<button type="submit" formaction="">B</button>',
    )

    assert_equal(
        _render_regional(ctx.script_src("javascript:alert(1)"), alloc, mem),
        '<script type="module" nonce="n1" src=""></script>',
    )
    assert_equal(
        _render_regional(
            ctx.script_src("vbscript:msgbox(1)", module=False), alloc, mem
        ),
        '<script nonce="n1" src=""></script>',
    )
    assert_equal(
        _render_regional(ctx.script_src("/static/app.js?v=1&m=2"), alloc, mem),
        (
            '<script type="module" nonce="n1"'
            ' src="/static/app.js?v=1&amp;m=2"></script>'
        ),
    )
    assert_equal(mem.usage().active, 0)
    _ = sealed^


def test_attr_merging_and_helpers() raises:
    var sealed, mem, alloc = _make_html_region()
    var ds = HtmlBuilder[HTML_CAP_DATASTAR, ImmStaticOrigin].with_datastar()

    var save_btn = button(
        data["variant"]("solid"),
        cls("btn-lg"),
        style("font-weight: bold"),
        ds.on_click("$a = 1"),
        ds.on_click("$b = 2"),
        id="go",
        type="button",
        cls="btn",
        style="color: red",
    )["Save"]
    assert_equal(
        _render_regional(save_btn, alloc, mem),
        (
            '<button id="go" type="button" data-variant="solid"'
            ' class="btn btn-lg" style="color: red; font-weight: bold"'
            ' data-on:click="$a = 1; $b = 2">Save</button>'
        ),
    )

    var merged_div = div(
        cls("extra-1"),
        when_attr(True, cls("extra-2")),
        when_attr(False, cls("skip-cls")),
        style("padding: 8px"),
        when_attr(True, style("margin: 0")),
        when_attr(False, style("display: none")),
        data["on:click"]("$step1();"),
        ds.on_click("$step2()"),
        when_attr(True, ds.on_click("$step3()")),
        when_attr(False, ds.on_click("$never()")),
        cls="base",
        style="color: blue;",
    )["Merged"]
    assert_equal(
        _render_regional(merged_div, alloc, mem),
        (
            '<div class="base extra-1 extra-2"'
            ' style="color: blue; padding: 8px; margin: 0"'
            ' data-on:click="$step1(); $step2(); $step3()">Merged</div>'
        ),
    )

    var helpers_el = div(
        data["testid"]("card-1"),
        data_nonempty["status"]("ready"),
        data_nonempty["empty"](""),
        aria["busy"]("false"),
        aria["label"]("Order <1>"),
        nonempty_attr["title"]("Tooltip"),
        nonempty_attr["lang"](""),
        nonempty_url_attr["data-link"]("/safe?a=1&b=2"),
        nonempty_url_attr["data-empty-link"](""),
        nonempty_url_attr["data-bad-link"]("javascript:evil()"),
        when_attr(True, data["enabled"]("1")),
        when_attr(False, data["disabled"]("1")),
    )["Body"]
    assert_equal(
        _render_regional(helpers_el, alloc, mem),
        (
            '<div data-testid="card-1" data-status="ready" aria-busy="false"'
            ' aria-label="Order &lt;1&gt;" title="Tooltip"'
            ' data-link="/safe?a=1&amp;b=2" data-bad-link=""'
            ' data-enabled="1">Body</div>'
        ),
    )
    assert_equal(mem.usage().active, 0)
    _ = sealed^


def test_ref_node_and_control_flow() raises:
    var sealed, mem, alloc = _make_html_region()

    # Non-copyable BoundElem borrowed via ref_node(self.body) inside _LayoutShell
    var page = _LayoutShell(
        StaticString("Dashboard"),
        div(cls="card")[p["Items: ", 5]],
    )
    assert_equal(
        _render_regional(page, alloc, mem),
        (
            '<section class="layout"><header><h1>Dashboard</h1></header>'
            '<main class="content"><div class="card"><p>Items: 5</p></div>'
            "</main></section>"
        ),
    )

    var local_child = article[p["Borrowed"]]
    var borrowed_parent = div[ref_node(local_child), span["After"]]
    assert_equal(
        _render_regional(borrowed_parent, alloc, mem),
        "<div><article><p>Borrowed</p></article><span>After</span></div>",
    )

    assert_equal(
        _render_regional(
            div[
                when(True)[p["A"], span[1]],
                when(False)[p["B"], span[2]],
            ],
            alloc,
            mem,
        ),
        "<div><p>A</p><span>1</span></div>",
    )
    assert_equal(
        _render_regional(
            div[when(True, strong["Yes"]), when(False, em["No"])],
            alloc,
            mem,
        ),
        "<div><strong>Yes</strong></div>",
    )
    assert_equal(
        _render_regional(frag[h2["Head"], p["Lead"], 7], alloc, mem),
        "<h2>Head</h2><p>Lead</p>7",
    )
    assert_equal(_render_regional(frag(), alloc, mem), "")
    assert_equal(
        _render_regional(
            div[
                frag[
                    span["x"],
                    when(True)[span["y"]],
                    when(False)[span["z"]],
                ],
                frag(),
            ],
            alloc,
            mem,
        ),
        "<div><span>x</span><span>y</span></div>",
    )
    assert_equal(mem.usage().active, 0)
    _ = sealed^


def test_html_writer_block_and_each() raises:
    var sealed, mem, alloc = _make_html_region()

    var prefix = String("row-")
    var include_footer = True
    var count = 2

    def render_list[
        bo: MutOrigin, so: MutOrigin
    ](mut w: HtmlWriter[bo, so]) {imm prefix, imm include_footer, imm count}:
        with w.open(section(cls="box")):
            with w.open(ul(cls="items")):
                for i in range(count):
                    with w.open(li(cls="row")):
                        w.text(prefix)
                        w.write_writable(i + 1)
                        w.text(" <ok>")
            if include_footer:
                w.emit(footer[span["Done"]])

    assert_equal(
        _render_regional(block(render_list^), alloc, mem),
        (
            '<section class="box"><ul class="items">'
            '<li class="row">row-1 &lt;ok&gt;</li>'
            '<li class="row">row-2 &lt;ok&gt;</li>'
            "</ul><footer><span>Done</span></footer></section>"
        ),
    )

    var tags: Array[StaticString, 3] = ["alpha", "beta<&>", "gamma"]
    var label_prefix = String("#")

    def render_tag[
        bo: MutOrigin, so: MutOrigin
    ](mut w: HtmlWriter[bo, so], item: StaticString, idx: Int) {
        imm label_prefix
    }:
        var idx_str = String(idx)
        w.emit(
            li(data["idx"](idx_str))[
                span[label_prefix.copy(), idx],
                ": ",
                item,
            ]
        )

    assert_equal(
        _render_regional(
            ul(cls="tags")[each(Span(tags), render_tag^)], alloc, mem
        ),
        (
            '<ul class="tags">'
            '<li data-idx="0"><span>#0</span>: alpha</li>'
            '<li data-idx="1"><span>#1</span>: beta&lt;&amp;&gt;</li>'
            '<li data-idx="2"><span>#2</span>: gamma</li>'
            "</ul>"
        ),
    )

    var nums: Array[Int, 3] = [10, 20, 30]
    var multiplier = 2

    def render_num[
        bo: MutOrigin, so: MutOrigin
    ](mut w: HtmlWriter[bo, so], item: Int, idx: Int) {imm multiplier}:
        with w.open(li):
            w.write_writable(idx)
            w.text("=")
            w.write_writable(item * multiplier)

    assert_equal(
        _render_regional(ol[each_block(Span(nums), render_num)], alloc, mem),
        "<ol><li>0=20</li><li>1=40</li><li>2=60</li></ol>",
    )

    # Direct HtmlWriter usage over a regional HtmlSink (zero hardcoded HTML strings)
    var scratch = alloc.allocate_bytes(128, 1)
    var sink = HtmlSink(scratch.mutable_span())
    var writer = HtmlWriter(Pointer(to=sink))
    with writer.open(div(cls="direct")):
        writer.text("hi & bye")
    assert_false(writer.has_error())
    assert_equal(
        String(sink.written_str()), '<div class="direct">hi &amp; bye</div>'
    )
    _ = writer^
    _ = sink^
    _ = scratch^
    assert_equal(mem.usage().active, 0)
    _ = sealed^


def test_capability_gated_context_and_datastar() raises:
    var sealed, mem, alloc = _make_html_region()

    var ctx = HtmlBuilder[HTML_CAP_ALL, ImmStaticOrigin].with_request_context[
        HTML_CAP_ALL, ImmStaticOrigin, ImmStaticOrigin, ImmStaticOrigin
    ](
        csrf_field_name="_csrf",
        nonce=StringSpan("n0nc3&1"),
        csrf_token=StringSpan("tok<1>"),
        locale=StringSpan("fr-FR"),
    )
    var ds = ctx.narrow[HTML_CAP_DATASTAR]()

    assert_equal(
        _render_regional(ctx.csp_nonce_meta(), alloc, mem),
        '<meta property="csp-nonce" nonce="n0nc3&amp;1">',
    )
    var empty_nonce_ctx = HtmlBuilder[HTML_CAP_ALL, ImmStaticOrigin].with_nonce(
        StringSpan("")
    )
    assert_equal(
        _render_regional(empty_nonce_ctx.csp_nonce_meta(), alloc, mem), ""
    )

    assert_equal(
        _render_regional(
            ctx.script_json_data('{"k":"</script>&>"}', id="boot-data"),
            alloc,
            mem,
        ),
        (
            '<script type="application/json" id="boot-data"'
            ' nonce="n0nc3&amp;1">'
            '{"k":"\\u003c/script\\u003e\\u0026\\u003e"}</script>'
        ),
    )
    assert_equal(
        _render_regional(
            empty_nonce_ctx.script_json_data('{"cached":true}', id="boot-data"),
            alloc,
            mem,
        ),
        (
            '<script type="application/json"'
            ' id="boot-data">{"cached":true}</script>'
        ),
    )
    assert_equal(
        _render_regional(
            script_json('{"x":"<tag>"}', id="inline-json"),
            alloc,
            mem,
        ),
        (
            '<script type="application/json" id="inline-json">'
            '{"x":"\\u003ctag\\u003e"}</script>'
        ),
    )

    assert_equal(
        _render_regional(
            ctx.script_src("/app.js", module=True, defer=True), alloc, mem
        ),
        (
            '<script type="module" nonce="n0nc3&amp;1" src="/app.js"'
            " defer></script>"
        ),
    )
    assert_equal(
        _render_regional(
            ctx.script_src(
                "/legacy.js", data["boot"]("1"), module=False, async_=True
            ),
            alloc,
            mem,
        ),
        (
            '<script nonce="n0nc3&amp;1" src="/legacy.js" async'
            ' data-boot="1"></script>'
        ),
    )
    assert_equal(
        _render_regional(ctx.csrf_hidden_input(), alloc, mem),
        '<input type="hidden" name="_csrf" value="tok&lt;1&gt;">',
    )

    var full_doc = document(ctx.locale_attr())[
        head[
            ctx.csp_nonce_meta(),
            ctx.script_src("/app.js", module=True, defer=True),
        ],
        body[
            form(action="/post", method="post")[
                ctx.csrf_hidden_input(),
                div(ds.signals('{"count":0}'), cls="app")[
                    input(ds.bind("query"), type="text", name="q"),
                    button(ds.on_click("$count++"), type="button")["Inc"],
                ],
            ],
        ],
    ]
    assert_equal(
        _render_regional(full_doc, alloc, mem),
        (
            '<!DOCTYPE html><html lang="fr-FR"><head>'
            '<meta property="csp-nonce" nonce="n0nc3&amp;1">'
            '<script type="module" nonce="n0nc3&amp;1" src="/app.js"'
            " defer></script></head><body>"
            '<form action="/post" method="post">'
            '<input type="hidden" name="_csrf" value="tok&lt;1&gt;">'
            '<div data-signals="{&quot;count&quot;:0}" class="app">'
            '<input name="q" type="text" data-bind="query">'
            '<button type="button" data-on:click="$count++">Inc</button>'
            "</div></form></body></html>"
        ),
    )
    assert_equal(mem.usage().active, 0)
    _ = sealed^


def test_single_tree_split_rendering() raises:
    var sealed, mem, alloc = _make_html_region()

    var stream_doc = document(lang="en")[
        head[
            meta(charset="utf-8"),
            title["Streaming"],
        ],
        body[
            div[
                shadow_root[slot(name="feed")[p["Loading"]],],
                stream_outlet(),
            ],
        ],
    ]

    assert_equal(
        _render_regional(stream_doc, alloc, mem),
        (
            '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">'
            "<title>Streaming</title></head><body><div>"
            '<template shadowrootmode="open"><slot name="feed">'
            "<p>Loading</p></slot></template></div></body></html>"
        ),
    )

    var expected_prefix_len, expected_suffix_len = measure_split_html(
        stream_doc, _HTML_SLOT_BYTES, _HTML_SLOT_BYTES
    )
    var prefix_alloc, suffix_alloc = render_split_allocations(
        stream_doc, alloc, _HTML_SLOT_BYTES, _HTML_SLOT_BYTES
    )
    assert_equal(len(prefix_alloc), expected_prefix_len)
    assert_equal(len(suffix_alloc), expected_suffix_len)
    assert_equal(
        String(StringSpan(unsafe_from_utf8=prefix_alloc.as_span())),
        (
            '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">'
            "<title>Streaming</title></head><body><div>"
            '<template shadowrootmode="open"><slot name="feed">'
            "<p>Loading</p></slot></template>"
        ),
    )
    assert_equal(
        String(StringSpan(unsafe_from_utf8=suffix_alloc.as_span())),
        "</div></body></html>",
    )
    _ = prefix_alloc^
    _ = suffix_alloc^
    assert_equal(mem.usage().active, 0)

    # Second split tree with trailing sibling + closed shadow root flags
    var trailing_doc = document(lang="en")[
        head[title["Split2"]],
        body[
            main_el(id="host")[
                shadow_root(mode="closed", delegates_focus=True)[
                    slot(name="cards")[p["Wait"]],
                ],
                stream_outlet(),
            ],
            footer["End"],
        ],
    ]
    var p2, s2 = render_split_allocations(
        trailing_doc, alloc, _HTML_SLOT_BYTES, _HTML_SLOT_BYTES
    )
    assert_equal(
        String(StringSpan(unsafe_from_utf8=p2.as_span())),
        (
            '<!DOCTYPE html><html lang="en"><head><title>Split2</title></head>'
            '<body><main id="host"><template shadowrootmode="closed"'
            ' shadowrootdelegatesfocus><slot name="cards"><p>Wait</p></slot>'
            "</template>"
        ),
    )
    assert_equal(
        String(StringSpan(unsafe_from_utf8=s2.as_span())),
        "</main><footer>End</footer></body></html>",
    )
    _ = p2^
    _ = s2^
    assert_equal(mem.usage().active, 0)

    # Refusals leave 0 leaked regional bytes
    with assert_raises(error=HtmlError.invalid_stream_outlet()):
        _ = measure_split_html(
            div["plain"], _HTML_SLOT_BYTES, _HTML_SLOT_BYTES
        )

    with assert_raises(error=HtmlError.invalid_stream_outlet()):
        _ = measure_split_html(
            div[stream_outlet(), stream_outlet()],
            _HTML_SLOT_BYTES,
            _HTML_SLOT_BYTES,
        )

    with assert_raises(
        check=lambda (e: HtmlError) -> Bool: e.kind() == .memory
    ):
        _ = render_to_allocation(stream_doc, alloc, 8)
    assert_equal(mem.usage().active, 0)
    _ = sealed^


@fieldwise_init
struct _DemoPageCtx(Copyable, Movable):
    var lang: StaticString
    var title: StaticString
    var nav_label: StaticString
    var footer_note: StaticString


struct _WrapDemoDoc(HtmlWrapper):
    comptime Ctx = _DemoPageCtx

    @staticmethod
    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](inner: Inner, ctx: _DemoPageCtx, mut sink: HtmlSink[o]):
        document(lang=ctx.lang)[
            head[title[ctx.title]],
            body[ref_node(inner)],
        ].emit_node(sink)


@fieldwise_init
struct _WrapDemoNav(Copyable, HtmlWrapper, ImplicitlyCopyable):
    comptime Ctx = _DemoPageCtx

    @staticmethod
    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](inner: Inner, ctx: _DemoPageCtx, mut sink: HtmlSink[o]):
        frag[
            nav[ctx.nav_label],
            main_el[ref_node(inner)],
        ].emit_node(sink)


@fieldwise_init
struct _WrapDemoFooter(Copyable, HtmlWrapper, ImplicitlyCopyable):
    comptime Ctx = _DemoPageCtx

    @staticmethod
    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](inner: Inner, ctx: _DemoPageCtx, mut sink: HtmlSink[o]):
        frag[
            ref_node(inner),
            footer[ctx.footer_note],
        ].emit_node(sink)


@fieldwise_init
struct _WrapCard(Copyable, HtmlWrapper, ImplicitlyCopyable):
    comptime Ctx = NoneType

    @staticmethod
    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](inner: Inner, ctx: NoneType, mut sink: HtmlSink[o]):
        _ = ctx
        section(cls="card")[ref_node(inner)].emit_node(sink)


@fieldwise_init
struct _DocShellWrap(NodeWrapper):
    var lang: StaticString
    var title: StaticString

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        document(lang=self.lang)[
            head[title[self.title]],
            body[ref_node(inner)],
        ].emit_node(sink)


@fieldwise_init
struct _NavShellWrap(NodeWrapper):
    var label: StaticString

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        frag[nav[self.label], main_el[ref_node(inner)]].emit_node(sink)


@fieldwise_init
struct _FooterShellWrap(NodeWrapper):
    var note: StaticString

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        frag[ref_node(inner), footer[self.note]].emit_node(sink)


def _doc_shell(lang: StaticString, title: StaticString) -> Wrap[_DocShellWrap]:
    return wrap(_DocShellWrap(lang, title))


def _nav_shell(label: StaticString) -> Wrap[_NavShellWrap]:
    return wrap(_NavShellWrap(label))


def _footer_shell(note: StaticString) -> Wrap[_FooterShellWrap]:
    return wrap(_FooterShellWrap(note))


def test_composable_html_pipe() raises:
    var sealed, mem, alloc = _make_html_region()

    # 1. Variadic comptime pipe + mixing NoneType wrapper (_WrapCard) with _DemoPageCtx wrappers
    comptime base = pipe[_WrapDemoDoc]()
    comptime group_pipe = pipe[_WrapDemoNav, _WrapDemoFooter]()
    comptime app_pipe = base | group_pipe
    comptime card_pipe = pipe[_WrapCard]()
    comptime full_variadic_with_card = pipe[
        _WrapDemoDoc, _WrapDemoNav, _WrapCard, _WrapDemoFooter
    ]()

    # Context-free BoundPipe works directly as an HtmlNode via `|` AND `[...]`!
    assert_equal(
        _render_regional(card_pipe | p["Hi"], alloc, mem),
        '<section class="card"><p>Hi</p></section>',
    )
    assert_equal(
        _render_regional(card_pipe[h2["T"], p["B"]], alloc, mem),
        '<section class="card"><h2>T</h2><p>B</p></section>',
    )
    assert_equal(
        _render_regional(
            div[card_pipe | p["One"], card_pipe[span["Two"], span["Three"]]],
            alloc,
            mem,
        ),
        (
            '<div><section class="card"><p>One</p></section><section'
            ' class="card"><span>Two</span><span>Three</span></section></div>'
        ),
    )

    var ctx = _DemoPageCtx("en", "Home", "TopNav", "Footer")
    var page = (app_pipe | section[h1["Hello"]])(ctx.copy())
    var piped_page = (base | group_pipe | section[h1["Hello"]])(ctx.copy())
    var nested_frag_page = app_pipe[
        h1["Hello"],
        frag[p["A"], p["B"]],
    ](ctx.copy())
    var expected_html = (
        '<!DOCTYPE html><html lang="en">'
        "<head><title>Home</title></head>"
        "<body><nav>TopNav</nav><main>"
        "<section><h1>Hello</h1></section>"
        "<footer>Footer</footer>"
        "</main></body></html>"
    )
    assert_equal(_render_regional(page, alloc, mem), expected_html)
    assert_equal(_render_regional(piped_page, alloc, mem), expected_html)
    assert_equal(
        _render_regional(nested_frag_page, alloc, mem),
        (
            '<!DOCTYPE html><html lang="en">'
            "<head><title>Home</title></head>"
            "<body><nav>TopNav</nav><main>"
            "<h1>Hello</h1><p>A</p><p>B</p>"
            "<footer>Footer</footer>"
            "</main></body></html>"
        ),
    )
    assert_equal(
        _render_regional(
            (full_variadic_with_card | p["Mixed"])(ctx.copy()), alloc, mem
        ),
        (
            '<!DOCTYPE html><html lang="en">'
            "<head><title>Home</title></head>"
            '<body><nav>TopNav</nav><main><section class="card">'
            "<p>Mixed</p><footer>Footer</footer>"
            "</section></main></body></html>"
        ),
    )

    # 2. Value-carrying per-layer Wrap: zero god-struct, supports `|`, `[...]`, and HtmlPipe interop
    var threaded_val = (
        _doc_shell("en", "Home")
        | _nav_shell("TopNav")
        | _footer_shell("Footer")
        | section[h1["Hello"]]
    )
    assert_equal(_render_regional(threaded_val, alloc, mem), expected_html)

    var nested_val = _doc_shell("en", "Home")[
        _nav_shell("TopNav")[
            _footer_shell("Footer")[
                h1["Hello"],
                frag[p["A"], p["B"]],
            ]
        ]
    ]
    assert_equal(
        _render_regional(nested_val, alloc, mem),
        (
            '<!DOCTYPE html><html lang="en">'
            "<head><title>Home</title></head>"
            "<body><nav>TopNav</nav><main>"
            "<h1>Hello</h1><p>A</p><p>B</p>"
            "<footer>Footer</footer>"
            "</main></body></html>"
        ),
    )

    # Bidirectional interop between comptime HtmlPipe (Ctx == NoneType) and runtime Wrap
    assert_equal(
        _render_regional(
            card_pipe | _footer_shell("End") | p["Body"], alloc, mem
        ),
        '<section class="card"><p>Body</p><footer>End</footer></section>',
    )
    assert_equal(
        _render_regional(_nav_shell("Bar") | card_pipe | p["Body"], alloc, mem),
        (
            "<nav>Bar</nav><main><section"
            ' class="card"><p>Body</p></section></main>'
        ),
    )

    # Arbitrary-length !kgen.pack-backed `chain(...)` and `thread(...)` — literal `(-> a b c)`!
    var group_chain = chain(
        _nav_shell("TopNav"),
        card_pipe,
        _footer_shell("Footer"),
    )
    var threaded_cljs = thread(
        _doc_shell("en", "Home"),
        group_chain^,
        frag[h1["Hello"], p["Clojure-style ->"]],
    )
    assert_equal(
        _render_regional(threaded_cljs, alloc, mem),
        (
            '<!DOCTYPE html><html lang="en">'
            "<head><title>Home</title></head>"
            '<body><nav>TopNav</nav><main><section class="card">'
            "<h1>Hello</h1><p>Clojure-style -&gt;</p>"
            "<footer>Footer</footer></section></main></body></html>"
        ),
    )

    # 3. Single-tree DSD Suspense split works straight through BOTH HtmlPipe and Wrap!
    var stream_page = (
        _doc_shell("en", "Home")
        | _nav_shell("TopNav")
        | _footer_shell("Footer")
        | div[shadow_root[slot(name="feed")[p["Loading"]]], stream_outlet()]
    )
    var p_alloc, s_alloc = render_split_allocations(
        stream_page, alloc, _HTML_SLOT_BYTES, _HTML_SLOT_BYTES
    )
    assert_equal(
        String(StringSpan(unsafe_from_utf8=p_alloc.as_span())),
        (
            '<!DOCTYPE html><html lang="en">'
            "<head><title>Home</title></head>"
            "<body><nav>TopNav</nav><main>"
            '<div><template shadowrootmode="open">'
            '<slot name="feed"><p>Loading</p></slot>'
            "</template>"
        ),
    )
    assert_equal(
        String(StringSpan(unsafe_from_utf8=s_alloc.as_span())),
        "</div><footer>Footer</footer></main></body></html>",
    )
    _ = p_alloc^
    _ = s_alloc^

    var pipe_stream = (
        app_pipe
        | div[shadow_root[slot(name="feed")[p["Loading"]]], stream_outlet()]
    )(ctx^)
    var pp_alloc, ps_alloc = render_split_allocations(
        pipe_stream, alloc, _HTML_SLOT_BYTES, _HTML_SLOT_BYTES
    )
    assert_equal(
        String(StringSpan(unsafe_from_utf8=ps_alloc.as_span())),
        "</div><footer>Footer</footer></main></body></html>",
    )
    _ = pp_alloc^
    _ = ps_alloc^
    assert_equal(mem.usage().active, 0)
    _ = sealed^


def test_ergonomic_loops_and_conditionals() raises:
    var sealed, mem, alloc = _make_html_region()

    # 1. Inline lambda for_each over List[String] with ZERO [bo, so] and ZERO StringSpan(...)!
    var drinks = List[String]()
    drinks.append(String("Espresso"))
    drinks.append(String("Cortado <hot>"))
    var is_fr = True
    var tag_val = String("featured")

    var menu_list = ul(data["tag"](tag_val), cls="order-list")[
        for_each(
            drinks,
            lambda [bo: MutOrigin, so: MutOrigin](mut w, item: String) {imm is_fr}: w
            << li(cls="order-row")[
                strong[item],
                either(is_fr, span["FR"], p["EN"]),
            ],
        ),
    ]
    assert_equal(
        _render_regional(menu_list, alloc, mem),
        (
            '<ul data-tag="featured" class="order-list"><li'
            ' class="order-row"><strong>Espresso</strong><span>FR</span></li><li'
            ' class="order-row"><strong>Cortado'
            " &lt;hot&gt;</strong><span>FR</span></li></ul>"
        ),
    )

    # 2. when(...)[...].or_else(...) heterogeneous branches + indexed for_each over Array
    var empty_items = List[String]()
    var empty_view = when(len(empty_items) == 0)[
        p(cls="muted")["No items yet"]
    ].or_else(
        ul[
            for_each(
                empty_items, lambda [bo: MutOrigin, so: MutOrigin](mut w, s: String): w << li[s]
            )
        ]
    )
    assert_equal(
        _render_regional(empty_view, alloc, mem),
        '<p class="muted">No items yet</p>',
    )

    var arr: Array[StaticString, 2] = ["A", "B"]
    var indexed_list = ol[
        for_each(
            arr,
            lambda [bo: MutOrigin, so: MutOrigin](mut w, item: StaticString, idx: Int): w
            << li[idx, "=", item],
        ),
    ]
    assert_equal(
        _render_regional(indexed_list, alloc, mem),
        "<ol><li>0=A</li><li>1=B</li></ol>",
    )

    # 3. repeat(n, lambda) + when_some(opt, lambda) + implicit-origin block(def(mut w: HtmlWriter))
    var badge_opt = Optional[String](String("VIP"))
    var none_opt = Optional[String](None)

    def render_custom(mut w: HtmlWriter) {imm tag_val}:
        with w.open(div(cls="box")):
            w << span[tag_val]

    var combo = frag[
        repeat(3, lambda [bo: MutOrigin, so: MutOrigin](mut w, i: Int): w << span[i]),
        when_some(
            badge_opt, lambda [bo: MutOrigin, so: MutOrigin](mut w, v: String): w << strong[v]
        ),
        when_some(none_opt, lambda [bo: MutOrigin, so: MutOrigin](mut w, v: String): w << em[v]),
        block(render_custom^),
    ]
    assert_equal(
        _render_regional(combo, alloc, mem),
        (
            "<span>0</span><span>1</span><span>2</span><strong>VIP</strong><div"
            ' class="box"><span>featured</span></div>'
        ),
    )

    # 4. Direct String passed to HtmlBuilder.with_nonce/with_csrf/data/aria with ZERO StringSpan(...)
    var nonce_s = String("nonce-123")
    var csrf_s = String("csrf-xyz")
    var sec_n = HtmlBuilder.with_nonce(nonce_s)
    var sec_c = HtmlBuilder.with_csrf(csrf_s, "_csrf")
    assert_equal(
        _render_regional(
            frag[sec_n.csp_nonce_meta(), sec_c.csrf_hidden_input()],
            alloc,
            mem,
        ),
        (
            '<meta property="csp-nonce" nonce="nonce-123">'
            '<input type="hidden" name="_csrf" value="csrf-xyz">'
        ),
    )
    assert_equal(mem.usage().active, 0)
    _ = sealed^


def test_escaped_writers_and_writable_attrs() raises:
    var sealed, mem, alloc = _make_html_region()

    # Capture audit accepts owned Writable payloads inside WritableAttr / PrefixedWritableAttr
    require_owned_capture[WritableAttr["title", _WritableBadge]]()
    require_owned_capture[
        PrefixedWritableAttr["aria-", "label", _WritableBadge]
    ]()
    require_owned_capture[PrefixedWritableAttr["data-", "count", Int]]()

    var nul_bytes: Array[UInt8, 7] = [
        UInt8(ord("a")),
        UInt8(ord("b")),
        UInt8(ord("c")),
        UInt8(0),
        UInt8(ord("d")),
        UInt8(ord("e")),
        UInt8(ord("f")),
    ]
    var nul_span = StringSpan(unsafe_from_utf8=Span(nul_bytes))

    # 1. HtmlSink.escaped_writer(): XSS escaping, NUL rollback, budget overflow sticky refusal
    var text_buf = alloc.allocate_bytes(256, 1)
    var text_sink = HtmlSink(text_buf.mutable_span())
    var ew: HtmlEscapedWriter[
        origin_of(text_sink), _
    ] = text_sink.escaped_writer()
    ew.write(
        "Hi & <script>\"'!\r",
        Int(42),
        " ",
        _WritableBadge(StaticString("<a&b>"), 7),
    )
    assert_false(text_sink.has_error())
    assert_equal(
        String(text_sink.written_str()),
        "Hi &amp; &lt;script&gt;&quot;&#x27;!&#13;42 &lt;a&amp;b&gt;:7",
    )

    # NUL byte rejection + rollback + sticky refusal on escaped_writer()
    var nul_text_buf = alloc.allocate_bytes(64, 1)
    var nul_text_sink = HtmlSink(nul_text_buf.mutable_span())
    nul_text_sink.write_static["safe:"]()
    var nul_text_mark = nul_text_sink.checkpoint()
    var nul_ew = nul_text_sink.escaped_writer()
    nul_ew.write(nul_span)
    nul_ew.write("ignored-after-error")
    assert_true(nul_text_sink.has_error())
    assert_equal(nul_text_sink.written_len(), nul_text_mark)
    assert_equal(String(nul_text_sink.written_str()), "safe:")
    with assert_raises(error=HtmlError.null_byte()):
        _ = nul_text_sink.finish()

    # Budget overflow sticky refusal + rollback on escaped_writer()
    var small_text_buf = alloc.allocate_bytes(8, 1)
    var small_text_sink = HtmlSink(small_text_buf.mutable_span())
    small_text_sink.write_static["ok:"]()
    var small_text_mark = small_text_sink.checkpoint()
    var small_ew = small_text_sink.escaped_writer()
    small_ew.write("123<>")
    small_ew.write("x")
    assert_true(small_text_sink.has_error())
    assert_equal(small_text_sink.written_len(), small_text_mark)
    assert_equal(String(small_text_sink.written_str()), "ok:")
    with assert_raises(
        check=lambda (e: HtmlError) -> Bool: e.kind() == .memory
    ):
        _ = small_text_sink.finish()

    _ = text_sink^
    _ = text_buf^
    _ = nul_text_sink^
    _ = nul_text_buf^
    _ = small_text_sink^
    _ = small_text_buf^
    assert_equal(mem.usage().active, 0)

    # 2. HtmlSink.attr_escaped_writer(): XSS escaping, NUL rollback, budget overflow sticky refusal
    var attr_buf = alloc.allocate_bytes(256, 1)
    var attr_sink = HtmlSink(attr_buf.mutable_span())
    var aew: HtmlAttrEscapedWriter[
        origin_of(attr_sink), _
    ] = attr_sink.attr_escaped_writer()
    aew.write("& < > \" ' \r", _WritableBadge(StaticString("k'\"<v>"), 3))
    assert_false(attr_sink.has_error())
    assert_equal(
        String(attr_sink.written_str()),
        "&amp; &lt; &gt; &quot; &#x27; &#13;k&#x27;&quot;&lt;v&gt;:3",
    )

    var nul_attr_buf = alloc.allocate_bytes(64, 1)
    var nul_attr_sink = HtmlSink(nul_attr_buf.mutable_span())
    nul_attr_sink.write_static["ok="]()
    var nul_attr_mark = nul_attr_sink.checkpoint()
    var nul_aew = nul_attr_sink.attr_escaped_writer()
    nul_aew.write(nul_span)
    nul_aew.write("sticky")
    assert_true(nul_attr_sink.has_error())
    assert_equal(nul_attr_sink.written_len(), nul_attr_mark)
    assert_equal(String(nul_attr_sink.written_str()), "ok=")
    with assert_raises(error=HtmlError.null_byte()):
        _ = nul_attr_sink.finish()

    var small_attr_buf = alloc.allocate_bytes(8, 1)
    var small_attr_sink = HtmlSink(small_attr_buf.mutable_span())
    small_attr_sink.write_static["ok="]()
    var small_attr_mark = small_attr_sink.checkpoint()
    var small_aew = small_attr_sink.attr_escaped_writer()
    small_aew.write("a\"'<>")
    small_aew.write("z")
    assert_true(small_attr_sink.has_error())
    assert_equal(small_attr_sink.written_len(), small_attr_mark)
    assert_equal(String(small_attr_sink.written_str()), "ok=")
    with assert_raises(
        check=lambda (e: HtmlError) -> Bool: e.kind() == .memory
    ):
        _ = small_attr_sink.finish()

    _ = attr_sink^
    _ = attr_buf^
    _ = nul_attr_sink^
    _ = nul_attr_buf^
    _ = small_attr_sink^
    _ = small_attr_buf^
    assert_equal(mem.usage().active, 0)

    # 3. attr_w, aria_w, data_w positive rendering, XSS escaping, move-only Writable, when_attr
    var btn = button(
        attr_w["title"](
            _MoveOnlyWritable(StaticString("Tip"), 5, StaticString("<&\"'ok>"))
        ),
        aria_w["label"](_WritableBadge(StaticString("Close & <\"'modal>"), 9)),
        data_w["count"](Int(42)),
        data_w["note"](String("A&B<C>'D\"E")),
        when_attr(True, data_w["active"](Int(1))),
        when_attr(False, data_w["skipped"](Int(99))),
        cls="btn",
    )["Go"]
    assert_equal(
        _render_regional(btn, alloc, mem),
        (
            '<button title="Tip#5 &lt;&amp;&quot;&#x27;ok&gt;"'
            ' aria-label="Close &amp; &lt;&quot;&#x27;modal&gt;:9"'
            ' data-count="42" data-note="A&amp;B&lt;C&gt;&#x27;D&quot;E"'
            ' data-active="1" class="btn">Go</button>'
        ),
    )

    # 4. Multi-chunk Writable NUL rejection rolls back the ENTIRE attribute (prefix + earlier chunks)
    var rb_buf = alloc.allocate_bytes(128, 1)
    var rb_sink = HtmlSink(rb_buf.mutable_span())
    rb_sink.write_static["anchor"]()
    var rb_mark = rb_sink.checkpoint()
    var bad_attr = attr_w["title"](
        _ChunkedSpanWritable(StaticString("part1-"), nul_span)
    )
    bad_attr.emit_direct(rb_sink)
    assert_true(rb_sink.has_error())
    assert_equal(rb_sink.written_len(), rb_mark)
    assert_equal(String(rb_sink.written_str()), "anchor")
    with assert_raises(error=HtmlError.null_byte()):
        _ = rb_sink.finish()
    # Subsequent emit_direct respects sticky error without modifying sink
    attr_w["id"](StaticString("after")).emit_direct(rb_sink)
    assert_equal(rb_sink.written_len(), rb_mark)

    rb_sink.rollback_and_clear(rb_mark)
    var bad_aria = aria_w["label"](
        _ChunkedSpanWritable(StaticString("part1-"), nul_span)
    )
    bad_aria.emit_direct(rb_sink)
    assert_true(rb_sink.has_error())
    assert_equal(rb_sink.written_len(), rb_mark)
    assert_equal(String(rb_sink.written_str()), "anchor")
    with assert_raises(error=HtmlError.null_byte()):
        _ = rb_sink.finish()

    rb_sink.rollback_and_clear(rb_mark)
    var bad_data = data_w["payload"](
        _ChunkedSpanWritable(StaticString("part1-"), nul_span)
    )
    bad_data.emit_direct(rb_sink)
    assert_true(rb_sink.has_error())
    assert_equal(rb_sink.written_len(), rb_mark)
    assert_equal(String(rb_sink.written_str()), "anchor")
    with assert_raises(error=HtmlError.null_byte()):
        _ = rb_sink.finish()

    # 5. Budget overflow on attr_w / aria_w / data_w rolls back the ENTIRE attribute (including closing quote!)
    # "anchor" (6) + ' title="ok-xy' (13) = 19 bytes -> 1 byte short of closing '"'
    var tight_attr_buf = alloc.allocate_bytes(19, 1)
    var tight_attr_sink = HtmlSink(tight_attr_buf.mutable_span())
    tight_attr_sink.write_static["anchor"]()
    var tight_attr_mark = tight_attr_sink.checkpoint()
    attr_w["title"](
        _ChunkedSpanWritable(StaticString("ok-"), StringSpan("xy"))
    ).emit_direct(tight_attr_sink)
    assert_true(tight_attr_sink.has_error())
    assert_equal(tight_attr_sink.written_len(), tight_attr_mark)
    assert_equal(String(tight_attr_sink.written_str()), "anchor")
    # Sticky refusal: even a tiny attribute after overflow does nothing
    attr_w["a"](StaticString("b")).emit_direct(tight_attr_sink)
    assert_equal(tight_attr_sink.written_len(), tight_attr_mark)
    with assert_raises(
        check=lambda (e: HtmlError) -> Bool: e.kind() == .memory
    ):
        _ = tight_attr_sink.finish()

    # "anchor" (6) + ' aria-x="ok-xy' (14) = 20 bytes -> 1 byte short of closing '"'
    var tight_pref_buf = alloc.allocate_bytes(20, 1)
    var tight_pref_sink = HtmlSink(tight_pref_buf.mutable_span())
    tight_pref_sink.write_static["anchor"]()
    var tight_pref_mark = tight_pref_sink.checkpoint()
    aria_w["x"](
        _ChunkedSpanWritable(StaticString("ok-"), StringSpan("xy"))
    ).emit_direct(tight_pref_sink)
    assert_true(tight_pref_sink.has_error())
    assert_equal(tight_pref_sink.written_len(), tight_pref_mark)
    assert_equal(String(tight_pref_sink.written_str()), "anchor")
    data_w["y"](StaticString("1")).emit_direct(tight_pref_sink)
    assert_equal(tight_pref_sink.written_len(), tight_pref_mark)
    with assert_raises(
        check=lambda (e: HtmlError) -> Bool: e.kind() == .memory
    ):
        _ = tight_pref_sink.finish()

    _ = rb_sink^
    _ = rb_buf^
    _ = tight_attr_sink^
    _ = tight_attr_buf^
    _ = tight_pref_sink^
    _ = tight_pref_buf^
    assert_equal(mem.usage().active, 0)

    # 6. End-to-end regional render refusals (NUL + budget overflow) leave 0 leaked regional bytes
    with assert_raises(error=HtmlError.null_byte()):
        _ = render_to_allocation(
            div(
                attr_w["title"](
                    _ChunkedSpanWritable(StaticString("ok-"), nul_span)
                )
            )["x"],
            alloc,
            _HTML_SLOT_BYTES,
        )
    assert_equal(mem.usage().active, 0)

    with assert_raises(error=HtmlError.null_byte()):
        _ = render_to_allocation(
            div(
                aria_w["label"](
                    _ChunkedSpanWritable(StaticString("ok-"), nul_span)
                )
            )["x"],
            alloc,
            _HTML_SLOT_BYTES,
        )
    assert_equal(mem.usage().active, 0)

    with assert_raises(error=HtmlError.null_byte()):
        _ = render_to_allocation(
            div(
                data_w["info"](
                    _ChunkedSpanWritable(StaticString("ok-"), nul_span)
                )
            )["x"],
            alloc,
            _HTML_SLOT_BYTES,
        )
    assert_equal(mem.usage().active, 0)

    with assert_raises(
        check=lambda (e: HtmlError) -> Bool: e.kind() == .memory
    ):
        _ = render_to_allocation(
            div(
                attr_w["title"](StaticString("longer-than-budget")),
                aria_w["label"](StaticString("also-long")),
                data_w["count"](Int(12345)),
            )["x"],
            alloc,
            12,
        )
    assert_equal(mem.usage().active, 0)
    _ = sealed^


def _classify_html_error_kind(kind: HtmlErrorKind) -> StaticString:
    match kind:
        case .memory:
            return "memory"
        case .null_byte:
            return "null_byte"
        case .raw_text_breakout:
            return "raw_text_breakout"
        case .comment_breakout:
            return "comment_breakout"
        case .invalid_attribute_name:
            return "invalid_attribute_name"
        case .invalid_tag_name:
            return "invalid_tag_name"
        case .unsafe_url:
            return "unsafe_url"
        case .invalid_stream_outlet:
            return "invalid_stream_outlet"


def test_mojo_1_3_ergonomics_enums_lambdas_and_interior_origins() raises:
    var sealed, mem, alloc = _make_html_region()

    # 1. Native Mojo 1.3.0 `enum HtmlErrorKind` (.case shorthand, Writable, exhaustive match, guard)
    var err_nul = HtmlError.null_byte()
    assert_equal(err_nul.kind(), .null_byte)
    assert_equal(String(HtmlErrorKind.null_byte), "HtmlErrorKind.null_byte")
    assert_equal(String(err_nul), "HtmlError.NullByte")
    assert_equal(_classify_html_error_kind(err_nul.kind()), "null_byte")
    assert_equal(
        _classify_html_error_kind(HtmlError.unsafe_url().kind()), "unsafe_url"
    )
    assert_equal(
        _classify_html_error_kind(HtmlError.invalid_stream_outlet().kind()),
        "invalid_stream_outlet",
    )

    var nul_buf = alloc.allocate_bytes(32, 1)
    var nul_sink = HtmlSink(nul_buf.mutable_span())
    nul_sink.write_strict_url(StringSpan("javascript:alert(1)"))
    guard case .some(caught) = nul_sink.error() else:
        raise Error("expected HtmlErrorKind.unsafe_url from write_strict_url")
    assert_equal(caught.kind(), .unsafe_url)
    with assert_raises[HtmlError]():
        _ = nul_sink.finish()
    with assert_raises(error=HtmlError.unsafe_url()):
        _ = nul_sink.finish()
    _ = nul_sink^
    _ = nul_buf^
    assert_equal(mem.usage().active, 0)

    # 2. Native Mojo 1.3.0 `enum AttrEntryKind` + AttrBag merging
    assert_equal(String(AttrEntryKind.event), "AttrEntryKind.event")
    var bag = AttrBag[ImmStaticOrigin, 4]()
    assert_true(bag.push_class(StringSpan("btn")))
    assert_true(bag.push_bool(StringSpan("disabled")))
    assert_equal(
        _render_regional(button(bag^)["Save"], alloc, mem),
        '<button disabled class="btn">Save</button>',
    )

    # 3. Mojo 1.3.0 inferred-type lambdas + `List[T]._InteriorOrigin[io]` on for_each & each_block
    var items: List[String] = [String("Latte"), String("Mocha <iced>")]
    var inferred_list = ul[
        for_each(items, lambda [bo: MutOrigin, so: MutOrigin](mut w, item): w << li[item]),
    ]
    assert_equal(
        _render_regional(inferred_list, alloc, mem),
        "<ul><li>Latte</li><li>Mocha &lt;iced&gt;</li></ul>",
    )

    var indexed_list = ol[
        for_each(
            items,
            lambda [bo: MutOrigin, so: MutOrigin](mut w, item, idx): w << li[idx, ":", item],
        ),
    ]
    assert_equal(
        _render_regional(indexed_list, alloc, mem),
        "<ol><li>0:Latte</li><li>1:Mocha &lt;iced&gt;</li></ol>",
    )

    var each_list = ol[
        each_block(
            items,
            lambda [bo: MutOrigin, so: MutOrigin](mut w, item, idx): w << li[idx, "=", item],
        ),
    ]
    assert_equal(
        _render_regional(each_list, alloc, mem),
        "<ol><li>0=Latte</li><li>1=Mocha &lt;iced&gt;</li></ol>",
    )

    # 4. Inferred-type lambdas with `repeat` and `when_some(...).or_else(...)`
    var present_opt = Optional[String](String("Gold"))
    var absent_opt = Optional[String](None)
    var inferred_combo = frag[
        repeat(3, lambda [bo: MutOrigin, so: MutOrigin](mut w, i): w << span[i]),
        when_some(
            present_opt, lambda [bo: MutOrigin, so: MutOrigin](mut w, v): w << strong[v]
        ).or_else(em["none"]),
        when_some(
            absent_opt, lambda [bo: MutOrigin, so: MutOrigin](mut w, v): w << strong[v]
        ).or_else(em["guest"]),
    ]
    assert_equal(
        _render_regional(inferred_combo, alloc, mem),
        "<span>0</span><span>1</span><span>2</span><strong>Gold</strong><em>guest</em>",
    )
    assert_equal(mem.usage().active, 0)
    _ = sealed^


def main() raises:
    test_all_html5_tags_and_void_tags()
    test_custom_elements_ui_sdk()
    test_writable_children_and_xss_auto_escaping()
    test_url_attr_sanitization()
    test_attr_merging_and_helpers()
    test_ref_node_and_control_flow()
    test_html_writer_block_and_each()
    test_capability_gated_context_and_datastar()
    test_single_tree_split_rendering()
    test_composable_html_pipe()
    test_ergonomic_loops_and_conditionals()
    test_escaped_writers_and_writable_attrs()
    test_mojo_1_3_ergonomics_enums_lambdas_and_interior_origins()
    print("PASS: test_effect_html_dsl (13/13 DSL suites, 0 leaked bytes)")
