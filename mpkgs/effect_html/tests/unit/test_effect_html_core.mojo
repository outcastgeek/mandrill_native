"""100% pure-Mojo core unit tests for `effect_html` (zero ASGI/Rust linkage)."""

from std.collections import Array
from std.collections.string import StringSpan
from std.testing import assert_equal, assert_false, assert_raises, assert_true
from effect import (
    Defect,
    Effect,
    EffectConstruction,
    FailurePolicy,
    Finalization,
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    ProviderFailure,
    Refusal,
    RegionAllocation,
    RegionAllocator,
    RegionKey,
)
from effect.core.capture import UnsafeAuditedCapture
from effect_html import (
    AttrBag,
    HTML_CAP_ALL,
    HTML_CAP_CSRF,
    HTML_CAP_DATASTAR,
    HTML_CAP_LOCALE,
    HTML_CAP_NONE,
    HTML_CAP_NONCE,
    HasHtmlMemory,
    HEADLESS_FIELD_DESC_CAP,
    HEADLESS_FIELD_INPUT_CAP,
    HEADLESS_FIELD_LABEL_CAP,
    HeadlessDialogAttrs,
    HeadlessFieldAttrs,
    HtmlBuilder,
    HtmlError,
    HtmlErrorKind,
    HtmlNode,
    HtmlSink,
    SHADOW_ROOT_CLOSED,
    SHADOW_ROOT_OPEN,
    ShadowRootNode,
    StreamOutletNode,
    TrustedHtml,
    aria_checked,
    aria_controls,
    aria_current,
    aria_describedby,
    aria_expanded,
    aria_hidden,
    aria_invalid,
    aria_label,
    aria_live,
    d,
    fill,
    headless_dialog,
    headless_dialog_view,
    headless_text_field,
    headless_text_field_view,
    inert_html,
    is_raw_text_tag,
    is_safe_url,
    is_valid_html_attr,
    is_valid_html_tag,
    is_void_tag,
    measure_html,
    measure_split_html,
    merge_attrs,
    render_allocation_effect,
    render_allocation_with_env_effect,
    render_split_allocations,
    render_to_allocation,
    render_to_span,
    role,
    shadowrootclonable,
    shadowrootdelegatesfocus,
    shadowrootserializable,
    slot_attr,
    stroke,
    stroke_linecap,
    stroke_linejoin,
    stroke_width,
    tabindex,
    view_box,
    xmlns,
)


def _render_str[Node: HtmlNode](node: Node) raises -> String:
    var buf = Array[UInt8, 4096](fill=UInt8(0))
    var n = render_to_span(node, Span(buf))
    return String(StringSpan(unsafe_from_utf8=Span(buf)[0:n]))


def test_comptime_validators() raises:
    assert_true(is_valid_html_tag("div"))
    assert_true(is_valid_html_tag("my-card"))
    assert_true(is_valid_html_tag("linearGradient"))
    assert_false(is_valid_html_tag(""))
    assert_false(is_valid_html_tag("1div"))
    assert_false(is_valid_html_tag("div><script"))

    assert_true(is_valid_html_attr("class"))
    assert_true(is_valid_html_attr("data-on:keydown__window"))
    assert_true(is_valid_html_attr("data-class:active"))
    assert_true(is_valid_html_attr("data-attr:aria-expanded"))
    assert_true(is_valid_html_attr("xmlns:xlink"))
    assert_false(is_valid_html_attr(""))
    assert_false(is_valid_html_attr("bad attr"))
    assert_false(is_valid_html_attr("bad=attr"))
    assert_false(is_valid_html_attr('bad"attr'))
    assert_false(is_valid_html_attr("bad'attr"))
    assert_false(is_valid_html_attr("bad<attr"))
    assert_false(is_valid_html_attr("bad>attr"))
    assert_false(is_valid_html_attr("bad/attr"))

    assert_true(is_void_tag("input"))
    assert_true(is_void_tag("IMG"))
    assert_true(is_void_tag("br"))
    assert_true(is_void_tag("hr"))
    assert_true(is_void_tag("meta"))
    assert_true(is_void_tag("link"))
    assert_false(is_void_tag("div"))
    assert_false(is_void_tag("textarea"))

    assert_true(is_raw_text_tag("script"))
    assert_true(is_raw_text_tag("STYLE"))
    assert_false(is_raw_text_tag("div"))


def test_escaping_security_and_breakouts() raises:
    var h = HtmlBuilder[HTML_CAP_ALL, ImmStaticOrigin].with_request_context[
        HTML_CAP_ALL, ImmStaticOrigin
    ](
        csrf_field_name="_csrf",
        nonce=StringSpan("n0nc3"),
        csrf_token=StringSpan("tok&<1>"),
        locale=StringSpan("en-US"),
    )

    # 1. 5-char HTML escaping + CR -> &#13;
    var xss = _render_str(
        h.p(
            (h.attr["data-x"](StringSpan("<\"'&\r>")),),
            (h.text(StringSpan("<script>&\"'\r")),),
        )
    )
    assert_equal(
        xss,
        (
            '<p data-x="&lt;&quot;&#x27;&amp;&#13;&gt;">&lt;script&gt;&amp;&quot;&#x27;&#13;</p>'
        ),
    )

    # 2. NUL byte rejection with atomic rollback
    var nul_bytes: Array[UInt8, 4] = [
        UInt8(ord("a")),
        UInt8(0),
        UInt8(ord("b")),
        UInt8(ord("c")),
    ]
    var nul_str = StringSpan(unsafe_from_utf8=Span(nul_bytes))
    var out = Array[UInt8, 64](fill=UInt8(0))
    var sink = HtmlSink(Span(out))
    sink.write_static["<p>"]()
    var mark = sink.checkpoint()
    sink.write_escaped_text(nul_str)
    assert_true(sink.has_error())
    guard case .some(nul_err) = sink.error() else:
        raise Error("expected HtmlErrorKind.null_byte")
    assert_equal(nul_err.kind(), .null_byte)
    assert_equal(sink.written_len(), mark)

    # 3. URL sanitization (control stripping + case-insensitive javascript:/vbscript:)
    assert_false(is_safe_url(StringSpan("javascript:alert(1)")))
    assert_false(is_safe_url(StringSpan("JavaScript:alert(1)")))
    assert_false(is_safe_url(StringSpan("  \t\njava\tscript:evil()")))
    assert_false(is_safe_url(StringSpan("vbscript:msgbox(1)")))
    assert_true(is_safe_url(StringSpan("https://example.com/a?x=1&y=2")))
    assert_true(is_safe_url(StringSpan("/orders?filter=a:b")))
    assert_true(is_safe_url(StringSpan("mailto:ops@example.com")))

    var safe_and_bad_links = _render_str(
        h.frag(
            (
                h.a(
                    (h.href(StringSpan("java\tscript:evil()")),),
                    (h.text(StringSpan("bad")),),
                ),
                h.a(
                    (h.href(StringSpan("VbScRiPt:evil()")),),
                    (h.text(StringSpan("bad2")),),
                ),
                h.a(
                    (h.href(StringSpan("/ok?a=1&b=2")),),
                    (h.text(StringSpan("ok")),),
                ),
            )
        )
    )
    assert_equal(
        safe_and_bad_links,
        '<a href="">bad</a><a href="">bad2</a><a href="/ok?a=1&amp;b=2">ok</a>',
    )

    # Strict URL error variant
    var strict_buf = Array[UInt8, 64](fill=UInt8(0))
    var strict_sink = HtmlSink(Span(strict_buf))
    strict_sink.write_strict_url(StringSpan("javascript:alert(1)"))
    assert_true(strict_sink.has_error())
    assert_equal(strict_sink.error(), HtmlError.unsafe_url())

    # 4. Raw-text breakout checks (`</script`, `</style`, `<!--` case-insensitively)
    var s_ok = _render_str(h.script_inline((), StringSpan("const x = 1 + 2;")))
    assert_equal(s_ok, '<script nonce="n0nc3">const x = 1 + 2;</script>')

    var breakouts = [
        StringSpan("const a = '</ScRiPt><img src=x>';"),
        StringSpan("const b = '<!-- trap';"),
        StringSpan("body { color: red; }</StYlE>"),
    ]
    for i in range(len(breakouts)):
        var b_buf = Array[UInt8, 128](fill=UInt8(0))
        var b_sink = HtmlSink(Span(b_buf))
        b_sink.write_raw_text_checked(breakouts[i])
        assert_true(b_sink.has_error())
        assert_equal(b_sink.error(), HtmlError.raw_text_breakout())

    # 5. Comment breakout checks (`-->`, `--!>`, leading `>`/`->`, trailing `<!-`)
    assert_equal(
        _render_str(h.comment(StringSpan(" safe comment "))),
        "<!-- safe comment -->",
    )
    var bad_comments = [
        StringSpan("bad --> breakout"),
        StringSpan("bad --!> breakout"),
        StringSpan(">leading"),
        StringSpan("->leading"),
        StringSpan("trailing<!-"),
    ]
    for i in range(len(bad_comments)):
        var c_buf = Array[UInt8, 128](fill=UInt8(0))
        var c_sink = HtmlSink(Span(c_buf))
        c_sink.write_comment_checked(bad_comments[i])
        assert_true(c_sink.has_error())
        assert_equal(c_sink.error(), HtmlError.comment_breakout())

    # 6. Script-safe JSON escaping (`<` -> \u003c, `>` -> \u003e, `&` -> \u0026)
    var json_el = _render_str(
        h.script_json(
            (h.id(StringSpan("init-data")),),
            StringSpan('{"html":"</script>&<!--"}'),
        )
    )
    assert_equal(
        json_el,
        (
            '<script type="application/json" id="init-data"'
            ' nonce="n0nc3">{"html":"\\u003c/script\\u003e\\u0026\\u003c!--"}</script>'
        ),
    )

    # 7. CSRF hidden input + TrustedHtml + textarea
    var form_html = _render_str(
        h.form(
            (h.action(StringSpan("/submit")), h.method(StringSpan("post"))),
            (
                h.csrf_hidden_input(),
                h.textarea(
                    (h.name(StringSpan("bio")),),
                    StringSpan("<b>escaped</b>"),
                ),
                h.raw(TrustedHtml.from_static("<em>trusted</em>")),
            ),
        )
    )
    assert_equal(
        form_html,
        (
            '<form action="/submit" method="post"><input type="hidden"'
            ' name="_csrf" value="tok&amp;&lt;1&gt;"><textarea'
            ' name="bio">&lt;b&gt;escaped&lt;/b&gt;</textarea><em>trusted</em></form>'
        ),
    )


def test_attr_bag_merging_aria_svg_and_datastar() raises:
    var h = HtmlBuilder[HTML_CAP_DATASTAR, ImmStaticOrigin].with_datastar()
    var bag = AttrBag[ImmStaticOrigin, 16]()
    assert_true(bag.push(StringSpan("id"), StringSpan("btn-1")))
    assert_true(bag.push_class(StringSpan("btn btn-primary")))
    assert_true(bag.push_style(StringSpan("color: red")))
    assert_true(
        bag.push_event(
            StringSpan("data-on:click"), StringSpan("$clicked = true")
        )
    )
    assert_true(
        bag.push_event(
            StringSpan("data-on:keydown__window"),
            StringSpan("evt.key === 'Escape' && ($open = false)"),
        )
    )

    var merged_btn = _render_str(
        h.button(
            (
                bag^,
                h.cls(StringSpan("px-4 py-2")),
                h.style(StringSpan("font-weight: bold")),
                h.on_click(StringSpan("$count++")),
                h.data_class["active"](StringSpan("$clicked")),
                h.data_attr["aria-expanded"](StringSpan("$open")),
                role(StringSpan("button")),
                aria_label(StringSpan("Save")),
                aria_expanded(True),
                aria_controls(StringSpan("panel-1")),
                aria_current(StringSpan("page")),
                aria_live(StringSpan("polite")),
                aria_hidden(False),
                aria_checked(StringSpan("mixed")),
                tabindex(0),
            ),
            (h.text(StringSpan("Go")),),
        )
    )
    assert_true('id="btn-1"' in merged_btn)
    assert_true('class="btn btn-primary px-4 py-2"' in merged_btn)
    assert_true('style="color: red; font-weight: bold"' in merged_btn)
    assert_true('data-on:click="$clicked = true; $count++"' in merged_btn)
    assert_true(
        'data-on:keydown__window="evt.key === &#x27;Escape&#x27; &amp;&amp;'
        ' ($open = false)"'
        in merged_btn
    )
    assert_true('data-class:active="$clicked"' in merged_btn)
    assert_true('data-attr:aria-expanded="$open"' in merged_btn)
    assert_true('tabindex="0"' in merged_btn)

    # AttrMerge direct composition
    var combined = merge_attrs(h.cls(StringSpan("a")), h.cls(StringSpan("b")))
    assert_equal(
        _render_str(h.span((combined^,), (h.text(StringSpan("x")),))),
        '<span class="a b">x</span>',
    )

    # SVG icon via inert_html()
    var ih = inert_html()
    var icon = _render_str(
        ih.svg(
            (
                xmlns(StringSpan("http://www.w3.org/2000/svg")),
                view_box(StringSpan("0 0 24 24")),
                fill(StringSpan("none")),
                stroke(StringSpan("currentColor")),
                stroke_width(StringSpan("2")),
                stroke_linecap(StringSpan("round")),
                stroke_linejoin(StringSpan("round")),
            ),
            (ih.path((d(StringSpan("M5 12h14")),), ()),),
        )
    )
    assert_equal(
        icon,
        (
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"'
            ' fill="none" stroke="currentColor" stroke-width="2"'
            ' stroke-linecap="round" stroke-linejoin="round"><path d="M5'
            ' 12h14"></path></svg>'
        ),
    )


def _render_field_view(
    var attrs: HeadlessFieldAttrs[ImmStaticOrigin],
) -> _FieldViewNode:
    var h = inert_html()
    var label_a, input_a, desc_a = attrs^.into_parts()
    return h.div(
        (h.cls(StringSpan("field-wrap")),),
        (
            h.label(
                (label_a^, h.cls(StringSpan("field-label"))),
                (h.text(StringSpan("Email")),),
            ),
            h.input((input_a^, h.cls(StringSpan("field-input")))),
            h.p(
                (desc_a^, h.cls(StringSpan("field-help"))),
                (h.text(StringSpan("We never spam.")),),
            ),
        ),
    )


comptime _FieldViewNode = type_of(
    inert_html().div(
        (inert_html().cls(StringSpan("field-wrap")),),
        (
            inert_html().label(
                (
                    AttrBag[ImmStaticOrigin, HEADLESS_FIELD_LABEL_CAP](),
                    inert_html().cls(StringSpan("field-label")),
                ),
                (inert_html().text(StringSpan("Email")),),
            ),
            inert_html().input(
                (
                    AttrBag[ImmStaticOrigin, HEADLESS_FIELD_INPUT_CAP](),
                    inert_html().cls(StringSpan("field-input")),
                )
            ),
            inert_html().p(
                (
                    AttrBag[ImmStaticOrigin, HEADLESS_FIELD_DESC_CAP](),
                    inert_html().cls(StringSpan("field-help")),
                ),
                (inert_html().text(StringSpan("We never spam.")),),
            ),
        ),
    )
)


def test_headless_primitives() raises:
    var field_node = headless_text_field_view[
        ImmStaticOrigin, _FieldViewNode, _render_field_view
    ](
        id=StringSpan("email"),
        input_type=StringSpan("email"),
        name=StringSpan("email"),
        bind_signal=StringSpan("userEmail"),
        description_id=StringSpan("email-help"),
        is_invalid=True,
        is_required=True,
    )
    var field_html = _render_str(field_node)
    assert_true(
        '<label for="email" class="field-label">Email</label>' in field_html
    )
    assert_true('id="email"' in field_html)
    assert_true('aria-invalid="true"' in field_html)
    assert_true('aria-describedby="email-help"' in field_html)
    assert_true('data-bind="userEmail"' in field_html)
    assert_true("required" in field_html)
    assert_true('class="field-input"' in field_html)
    assert_true(
        '<p id="email-help" class="field-help">We never spam.</p>' in field_html
    )

    var h = HtmlBuilder[HTML_CAP_DATASTAR, ImmStaticOrigin].with_datastar()
    var dlg = headless_dialog(
        id=StringSpan("confirm-dlg"),
        title_id=StringSpan("confirm-title"),
        show_expr=StringSpan("$dialogOpen"),
        on_escape_expr=StringSpan(
            "evt.key === 'Escape' && ($dialogOpen = false)"
        ),
        close_label=StringSpan("Close"),
        close_expr=StringSpan("$dialogOpen = false"),
        description_id=StringSpan("confirm-desc"),
    )
    var dlg_a, title_a, desc_a, close_a = dlg^.into_parts()
    var dlg_html = _render_str(
        h.dialog(
            (
                dlg_a^,
                h.cls(StringSpan("modal-card")),
                h.on_event["keydown__window"](StringSpan("$escapeHits++")),
            ),
            (
                h.h2((title_a^,), (h.text(StringSpan("Confirm")),)),
                h.p((desc_a^,), (h.text(StringSpan("Sure?")),)),
                h.button(
                    (
                        close_a^,
                        h.on_click(StringSpan("$closedCount++")),
                    ),
                    (h.text(StringSpan("X")),),
                ),
            ),
        )
    )
    assert_true('role="dialog"' in dlg_html)
    assert_true('aria-modal="true"' in dlg_html)
    assert_true('aria-labelledby="confirm-title"' in dlg_html)
    assert_true('aria-describedby="confirm-desc"' in dlg_html)
    assert_true('data-show="$dialogOpen"' in dlg_html)
    assert_true(
        'data-on:keydown__window="evt.key === &#x27;Escape&#x27; &amp;&amp;'
        ' ($dialogOpen = false); $escapeHits++"'
        in dlg_html
    )
    assert_true(
        'data-on:click="$dialogOpen = false; $closedCount++"' in dlg_html
    )


struct _HtmlSeg:
    pass


struct _WorkSeg:
    pass


struct _CoreEnv(HasHtmlMemory, UnsafeAuditedCapture):
    var work: PreparedMemory
    var html_alloc: RegionAllocator

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self, var work: PreparedMemory, var html_alloc: RegionAllocator
    ):
        self.work = work^
        self.html_alloc = html_alloc^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work

    def html_allocator(ref self) -> ref[self] RegionAllocator:
        return self.html_alloc


struct _CorePolicy(FailurePolicy):
    comptime E = HtmlError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> HtmlError:
        return HtmlError.memory(reason.memory_error())

    def interruption(self) -> HtmlError:
        return HtmlError.memory(MemoryError(MemoryError.Closed))

    def provider_failure(self, reason: ProviderFailure) -> HtmlError:
        return HtmlError.memory(MemoryError(MemoryError.Closed))

    def defect(self, var reason: Defect) -> HtmlError:
        return HtmlError.memory(MemoryError(MemoryError.Closed))

    def finalization(self, var reason: Finalization[HtmlError]) -> HtmlError:
        return HtmlError.memory(MemoryError(MemoryError.Closed))


def _on_mem(err: MemoryError) -> HtmlError:
    return HtmlError.memory(err)


def _id_html_err(var err: HtmlError) -> HtmlError:
    return err^


def _render_item(val: Int, idx: Int) -> _ItemNode:
    var h = inert_html()
    return h.li((), (h.int_text(idx), h.text(StringSpan(":")), h.int_text(val)))


comptime _ItemNode = type_of(
    inert_html().li(
        (),
        (
            inert_html().int_text(0),
            inert_html().text(StringSpan(":")),
            inert_html().int_text(0),
        ),
    )
)


def test_region_allocation_overflow_rollback_and_effect() raises:
    var plan = MemoryPlan(2 * 1024 * 1024, alignment=64)
    var work_reg = plan.partition(Partition[_WorkSeg](64, 4096, alignment=64))
    var html_reg = plan.partition(Partition[_HtmlSeg](4, 512, alignment=64))
    var sealed = plan^.seal()

    var work_mem = work_reg.select(RegionKey[_WorkSeg]()).try_clone()
    var html_mem = html_reg.select(RegionKey[_HtmlSeg]()).try_clone()
    var html_alloc = RegionAllocator(html_mem)

    var h = inert_html()
    var items: Array[Int, 3] = [10, 20, 30]
    var list_node = h.ul(
        (h.id(StringSpan("nums")),),
        (
            h.each[Int, origin_of(items), _ItemNode, _render_item](Span(items)),
            h.when(True, h.li((), (h.text(StringSpan("tail")),))),
            h.when(False, h.li((), (h.text(StringSpan("skip")),))),
        ),
    )
    var exact_len = measure_html(list_node, 1024)
    var alloc = render_to_allocation(list_node, html_alloc, 1024)
    assert_equal(len(alloc), exact_len)
    assert_equal(
        String(StringSpan(unsafe_from_utf8=alloc.as_span())),
        (
            '<ul id="nums"><li>0:10</li><li>1:20</li><li>2:30</li><li>tail</li></ul>'
        ),
    )
    _ = alloc^
    assert_equal(html_mem.usage().active, 0)

    # Overflow refusal consumes ZERO regional slots
    var overflowed = False
    try:
        _ = render_to_allocation(list_node, html_alloc, 8)
    except err:
        overflowed = err.is_memory()
    assert_true(overflowed)
    assert_equal(html_mem.usage().active, 0)

    # Atomic checkpoint / rollback in HtmlSink
    var scratch = html_alloc.allocate_bytes(16, 1)
    var sink = HtmlSink(scratch.mutable_span())
    sink.write_static["<p>ok</p>"]()
    var mark = sink.checkpoint()
    sink.write_static["<div>way too long for 16 bytes</div>"]()
    assert_true(sink.has_error())
    guard case .some(ovf_err) = sink.error() else:
        raise Error("expected HtmlErrorKind.memory")
    assert_equal(ovf_err.kind(), HtmlErrorKind.memory)
    sink.rollback(mark)
    assert_equal(sink.written_len(), mark)
    assert_equal(String(sink.written_str()), "<p>ok</p>")
    _ = sink^
    _ = scratch^
    assert_equal(html_mem.usage().active, 0)

    # Lazy Effect[RegionAllocation, HtmlError, _CoreEnv] execution
    var env = _CoreEnv(work_mem.try_clone(), html_alloc.try_clone())
    var c = EffectConstruction[HtmlError, _CoreEnv](
        work_mem.try_clone(), _on_mem
    )
    var static_doc = h.document(
        (h.lang(StringSpan("en")),),
        (
            h.head(
                (),
                (
                    h.meta((h.charset(StringSpan("utf-8")),)),
                    h.title((), (h.text(StringSpan("Hi")),)),
                ),
            ),
            h.body(
                (),
                (h.h1((), (h.text(StringSpan("Pure Mojo")),)), h.br(), h.hr()),
            ),
        ),
    )
    var eff = render_allocation_effect[
        type_of(static_doc), HtmlError, _CoreEnv, _id_html_err
    ](c, static_doc^, 1024)
    var outcome = eff.run(env, _CorePolicy())
    var rendered = outcome^.take()
    assert_equal(
        String(StringSpan(unsafe_from_utf8=rendered.as_span())),
        (
            '<!DOCTYPE html><html lang="en"><head><meta'
            ' charset="utf-8"><title>Hi</title></head><body><h1>Pure'
            " Mojo</h1><br><hr></body></html>"
        ),
    )
    _ = rendered^
    _ = eff^
    _ = c^
    _ = env^
    assert_equal(html_mem.usage().active, 0)
    assert_equal(work_mem.usage().active, 0)
    _ = sealed^


def test_declarative_shadow_dom_and_single_tree_stream_outlet() raises:
    var h = inert_html()

    # 1. Standard WHATWG Declarative Shadow DOM + <slot> + slot="..." (tag-agnostic)
    var dsd_div = h.div(
        (h.id(StringSpan("host-1")),),
        (
            h.shadow_root[SHADOW_ROOT_OPEN](
                (
                    h.shadowrootdelegatesfocus(),
                    h.shadowrootclonable(),
                    h.shadowrootserializable(),
                ),
                (
                    h.slot(
                        (h.name(StringSpan("orders")),),
                        (h.p((), (h.text(StringSpan("Loading orders...")),)),),
                    ),
                ),
            ),
            h.section(
                (h.slot_attr(StringSpan("orders")),),
                (h.text(StringSpan("Ready")),),
            ),
        ),
    )
    assert_equal(
        _render_str(dsd_div),
        (
            '<div id="host-1"><template shadowrootmode="open"'
            " shadowrootdelegatesfocus shadowrootclonable"
            ' shadowrootserializable><slot name="orders"><p>Loading'
            " orders...</p></slot></template><section"
            ' slot="orders">Ready</section></div>'
        ),
    )

    var closed_custom = h.element["x-widget"](
        (),
        (
            h.shadow_root[SHADOW_ROOT_CLOSED](
                (), (h.slot((), (h.text(StringSpan("Fallback")),)),)
            ),
        ),
    )
    assert_equal(
        _render_str(closed_custom),
        (
            "<x-widget><template"
            ' shadowrootmode="closed"><slot>Fallback</slot></template></x-widget>'
        ),
    )

    # 2. Single complete document split around `h.stream_outlet()` (0 partial tag strings!)
    var full_page = h.document(
        (h.lang(StringSpan("en-US")),),
        (
            h.head((), (h.title((), (h.text(StringSpan("Cafe")),)),)),
            h.body(
                (),
                (
                    h.main_el(
                        (h.id(StringSpan("suspense-host")),),
                        (
                            h.shadow_root["open"](
                                (),
                                (
                                    h.slot(
                                        (h.name(StringSpan("s1")),),
                                        (h.text(StringSpan("Loading...")),),
                                    ),
                                ),
                            ),
                            h.stream_outlet(),
                        ),
                    ),
                    h.footer((), (h.text(StringSpan("Done")),)),
                ),
            ),
        ),
    )

    # Full render treats `h.stream_outlet()` as a 0-byte no-op.
    assert_equal(
        _render_str(full_page),
        (
            '<!DOCTYPE html><html lang="en-US"><head><title>Cafe</title></head>'
            '<body><main id="suspense-host"><template shadowrootmode="open">'
            '<slot name="s1">Loading...</slot></template></main>'
            "<footer>Done</footer></body></html>"
        ),
    )

    # Split render produces exact prefix & auto-balanced suffix with 0 leaked bytes.
    var plan = MemoryPlan(2 * 1024 * 1024, alignment=64)
    var split_reg = plan.partition(Partition[_HtmlSeg](8, 1024, alignment=64))
    var sealed = plan^.seal()
    var mem = split_reg.select(RegionKey[_HtmlSeg]()).try_clone()
    var alloc = RegionAllocator(mem)

    var prefix_alloc, suffix_alloc = render_split_allocations(
        full_page, alloc, 1024, 1024
    )
    assert_equal(
        String(StringSpan(unsafe_from_utf8=prefix_alloc.as_span())),
        (
            '<!DOCTYPE html><html lang="en-US"><head><title>Cafe</title></head>'
            '<body><main id="suspense-host"><template shadowrootmode="open">'
            '<slot name="s1">Loading...</slot></template>'
        ),
    )
    assert_equal(
        String(StringSpan(unsafe_from_utf8=suffix_alloc.as_span())),
        "</main><footer>Done</footer></body></html>",
    )
    _ = prefix_alloc^
    _ = suffix_alloc^
    assert_equal(mem.usage().active, 0)

    # 3. Missing outlet (0) and duplicate outlet (2) fail cleanly with InvalidStreamOutlet.
    var no_outlet = h.div((), (h.text(StringSpan("plain")),))
    with assert_raises(error=HtmlError.invalid_stream_outlet()):
        _ = measure_split_html(no_outlet, 256, 256)

    var two_outlets = h.div((), (h.stream_outlet(), h.stream_outlet()))
    with assert_raises(error=HtmlError.invalid_stream_outlet()):
        _ = measure_split_html(two_outlets, 256, 256)

    # 4. Suffix security error rejects BEFORE allocating prefix (0 active bytes).
    var bad_suffix = h.div(
        (),
        (
            h.text(StringSpan("ok")),
            h.stream_outlet(),
            h.comment(StringSpan("break --> out")),
        ),
    )
    with assert_raises(error=HtmlError.comment_breakout()):
        var p, s = render_split_allocations(bad_suffix, alloc, 256, 256)
        _ = p^
        _ = s^
    assert_equal(mem.usage().active, 0)
    _ = sealed^


def main() raises:
    test_comptime_validators()
    test_escaping_security_and_breakouts()
    test_attr_bag_merging_aria_svg_and_datastar()
    test_headless_primitives()
    test_region_allocation_overflow_rollback_and_effect()
    test_declarative_shadow_dom_and_single_tree_stream_outlet()
    print("PASS: test_effect_html_core (6/6 core suites, 0 leaked bytes)")
