"""Full runtime & live-ASGI verification suite for `mpkgs/effect_html`.

Covers:
1. Escaping/XSS (`& < > \" '`), CR (`&#13;`), NUL rejection, raw-text & comment breakouts,
   `javascript:`/`vbscript:` URL neutralization + `UnsafeUrl`, script-safe JSON escaping.
2. `AttrBag` + `AttrMerge` (`class` space-join, `style` semicolon-join, Datastar `data-on:*`
   chaining, colon & double-underscore attrs `data-on:keydown__window`, ARIA, SVG, `DynamicAttr`).
3. `HeadlessFieldAttrs` & `HeadlessDialogAttrs` Foldkit-style composition & `to_view` inversion.
4. Bounded `RegionAllocation` overflow refusal, atomic `checkpoint`/`rollback`, and 0-leak accounting.
5. `render_html_bytes` zero-copy `AsgiBytes`, lazy `Effect[AsgiBytes, E, R]`, `render_quick_html`,
   `datastar_patch_elements` (single & multi-line), and `datastar_patch_signals` wire formats.
6. Live `AsgiServer.with_host` HTTP/1.1 loopback verification:
   - Tier-1 1-FFI `fast_sync` (`render_quick_html`)
   - Lazy `Effect[AsgiBytes]` (`render_html_with_env_effect`)
   - Progressive Streaming SSR (`HtmlStreamPlan` + `stream_html_with_slot` awaiting async blocking slot)
   - Datastar SSE (`start_datastar_sse` + `send_datastar_patch_elements` + `send_datastar_patch_signals`)
   - Graceful shutdown with `0` active bytes leaked in every segment.
"""

from std.atomic import Atomic
from std.collections import Array
from std.collections.string import StringSpan
from std.ffi import c_int, c_size_t, external_call
from std.sys.info import CompilationTarget
from std.testing import assert_equal, assert_false, assert_true
from max.gpu.host import DeviceContext
from effect import (
    Defect,
    Duration,
    Effect,
    EffectConstruction,
    FailurePolicy,
    Finalization,
    HasCancellation,
    HasClock,
    HasMAXTaskProvider,
    HasTaskEnvironment,
    MAXCPUProvider,
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    PreparedValues,
    ProviderFailure,
    Refusal,
    RegionAllocator,
    RegionKey,
    RunCancellation,
    SharedSlot,
    sleep_with_storage,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_BYTES_MOJO_OWNED,
    ASGI_DONE_QUICK_REPLY,
    ASGI_PENDING,
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    AsgiEvent,
    AsgiHost,
    AsgiHostCapacities,
    AsgiPolicy,
    AsgiRustSegmentBudget,
    AsgiScope,
    AsgiServer,
    AsgiTokioConfig,
    AsgiTokioRuntime,
    CAsgiQuickReply,
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasTokioRuntime,
    HostPolicy,
    HttpPhase,
    HttpResponseHandle,
    HttpStatus,
    RouteEntry,
    StaticRouteTable,
    TokioSleepingClock,
    asgi_tokio_blocking,
    query_rust_demand,
    run_effect_exit,
)
from effect_html import (
    AttrBag,
    HTML_CAP_ALL,
    HTML_CAP_DATASTAR,
    HTML_CAP_NONE,
    HTML_CAP_NONCE,
    HEADLESS_FIELD_INPUT_CAP,
    HEADLESS_FIELD_LABEL_CAP,
    HeadlessDialogAttrs,
    HeadlessFieldAttrs,
    HtmlBuilder,
    HtmlError,
    HtmlNode,
    HtmlSink,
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
    headless_text_field,
    headless_text_field_view,
    inert_html,
    is_raw_text_tag,
    is_safe_url,
    is_valid_html_attr,
    is_valid_html_tag,
    is_void_tag,
    measure_html,
    merge_attrs,
    render_to_allocation,
    render_to_span,
    role,
    stroke,
    stroke_linecap,
    stroke_linejoin,
    stroke_width,
    tabindex,
    view_box,
    xmlns,
)
from effect_html.asgi import (
    HtmlStreamPlan,
    SuspenseBoundary,
    SuspenseStreamDemand,
    SuspenseStreamPlan,
    datastar_patch_elements,
    datastar_patch_signals,
    finish_datastar_sse,
    make_suspense_boundary,
    make_suspense_boundary_with_timeout,
    render_html_bytes,
    render_html_effect,
    render_html_with_env_effect,
    render_quick_html,
    send_datastar_patch_elements,
    send_datastar_patch_signals,
    start_datastar_sse,
    stream_html_split_with_slot,
    stream_html_suspense,
    stream_html_with_slot,
)


def _render_str[Node: HtmlNode](node: Node) raises -> String:
    var buf = Array[UInt8, 4096](fill=UInt8(0))
    var n = render_to_span(node, Span(buf))
    return String(StringSpan(unsafe_from_utf8=Span(buf)[0:n]))


# ---------------------------------------------------------------------------
# Suite 1: Escaping, Security, Breakouts, URL Sanitization & JSON-in-Script
# ---------------------------------------------------------------------------


def test_security_and_escaping() raises:
    assert_true(is_valid_html_tag("section"))
    assert_true(is_valid_html_tag("x-card"))
    assert_false(is_valid_html_tag("bad>tag"))
    assert_true(is_valid_html_attr("data-on:keydown__window"))
    assert_true(is_valid_html_attr("data-class:active"))
    assert_true(is_valid_html_attr("data-attr:aria-expanded"))
    assert_false(is_valid_html_attr("a=b"))
    assert_true(is_void_tag("img"))
    assert_true(is_raw_text_tag("script"))
    assert_true(is_raw_text_tag("style"))

    var h = HtmlBuilder[HTML_CAP_ALL, ImmStaticOrigin].with_request_context[
        HTML_CAP_ALL, ImmStaticOrigin
    ](
        csrf_field_name="_csrf",
        nonce=StringSpan("nonce-xyz"),
        csrf_token=StringSpan("csrf&\"'1"),
        locale=StringSpan("en-GB"),
    )

    # 5-char HTML escape + CR -> &#13;
    var escaped = _render_str(
        h.div(
            (h.attr["title"](StringSpan("<&\"'\r>")), h.locale_attr()),
            (h.text(StringSpan("1 < 2 & \"3\" '4'\r5")),),
        )
    )
    assert_equal(
        escaped,
        (
            '<div title="&lt;&amp;&quot;&#x27;&#13;&gt;" lang="en-GB">1 &lt; 2'
            " &amp; &quot;3&quot; &#x27;4&#x27;&#13;5</div>"
        ),
    )

    # NUL byte rejection + atomic rollback
    var nul_arr: Array[UInt8, 3] = [UInt8(ord("x")), UInt8(0), UInt8(ord("y"))]
    var nul_s = StringSpan(unsafe_from_utf8=Span(nul_arr))
    var buf = Array[UInt8, 64](fill=UInt8(0))
    var sink = HtmlSink(Span(buf))
    sink.write_static["<span>"]()
    var mark = sink.checkpoint()
    sink.write_escaped_text(nul_s)
    assert_true(sink.has_error())
    assert_equal(sink.error(), HtmlError.null_byte())
    assert_equal(sink.written_len(), mark)

    # URL sanitization (javascript: / vbscript: case-insensitive + control chars)
    assert_false(is_safe_url(StringSpan("javascript:alert(1)")))
    assert_false(is_safe_url(StringSpan("  \t\r\nJaVa\tScRiPt:alert(1)")))
    assert_false(is_safe_url(StringSpan("vbscript:evil()")))
    assert_true(is_safe_url(StringSpan("https://foldkit.dev/docs?a=1:2")))
    assert_equal(
        _render_str(
            h.a(
                (h.href(StringSpan("java\tscript:evil()")),),
                (h.text(StringSpan("x")),),
            )
        ),
        '<a href="">x</a>',
    )
    assert_equal(
        _render_str(h.img((h.src(StringSpan("VBSCRIPT:evil()")),))),
        '<img src="">',
    )
    var sbuf = Array[UInt8, 64](fill=UInt8(0))
    var ssink = HtmlSink(Span(sbuf))
    ssink.write_strict_url(StringSpan("JavaScript:evil()"))
    assert_true(ssink.has_error())
    assert_equal(ssink.error(), HtmlError.unsafe_url())

    # Raw-text breakouts (</script, </style, <!-- case-insensitive)
    var rbuf1 = Array[UInt8, 128](fill=UInt8(0))
    var rs1 = HtmlSink(Span(rbuf1))
    h.script_inline((), StringSpan("alert(1)</ScRiPt><img src=x>")).emit_node(
        rs1
    )
    assert_true(rs1.has_error())
    assert_equal(rs1.error(), HtmlError.raw_text_breakout())
    assert_equal(rs1.written_len(), 0)

    var rbuf2 = Array[UInt8, 128](fill=UInt8(0))
    var rs2 = HtmlSink(Span(rbuf2))
    h.style_inline((), StringSpan("a{color:red}</STYLE>")).emit_node(rs2)
    assert_true(rs2.has_error())
    assert_equal(rs2.error(), HtmlError.raw_text_breakout())
    assert_equal(rs2.written_len(), 0)

    var rbuf3 = Array[UInt8, 128](fill=UInt8(0))
    var rs3 = HtmlSink(Span(rbuf3))
    h.script_inline((), StringSpan("var s = '<!--';")).emit_node(rs3)
    assert_true(rs3.has_error())
    assert_equal(rs3.error(), HtmlError.raw_text_breakout())

    # Comment breakouts (--> and --!>)
    var cbuf1 = Array[UInt8, 64](fill=UInt8(0))
    var cs1 = HtmlSink(Span(cbuf1))
    h.comment(StringSpan("hello --> world")).emit_node(cs1)
    assert_true(cs1.has_error())
    assert_equal(cs1.error(), HtmlError.comment_breakout())
    assert_equal(cs1.written_len(), 0)

    var cbuf2 = Array[UInt8, 64](fill=UInt8(0))
    var cs2 = HtmlSink(Span(cbuf2))
    h.comment(StringSpan("hello --!> world")).emit_node(cs2)
    assert_true(cs2.has_error())
    assert_equal(cs2.error(), HtmlError.comment_breakout())

    # Script-safe JSON escaping
    var sj = _render_str(h.script_json((), StringSpan('{"v":"</script>&>"}')))
    assert_equal(
        sj,
        (
            '<script type="application/json"'
            ' nonce="nonce-xyz">{"v":"\\u003c/script\\u003e\\u0026\\u003e"}</script>'
        ),
    )

    # DynamicAttr invalid attribute name rejection
    var dbuf = Array[UInt8, 64](fill=UInt8(0))
    var dsink = HtmlSink(Span(dbuf))
    h.div((h.dyn_attr(StringSpan("bad name"), StringSpan("1")),), ()).emit_node(
        dsink
    )
    assert_true(dsink.has_error())
    assert_equal(dsink.error(), HtmlError.invalid_attribute_name())


# ---------------------------------------------------------------------------
# Suite 2: AttrBag Merging, Datastar Colons/__ , ARIA, SVG & Headless Primitives
# ---------------------------------------------------------------------------


def _field_view(var attrs: HeadlessFieldAttrs[ImmStaticOrigin]) -> _FieldView:
    var h = inert_html()
    var label_a, input_a, desc_a = attrs^.into_parts()
    _ = desc_a^
    return h.div(
        (h.cls(StringSpan("form-row")),),
        (
            h.label(
                (label_a^, h.cls(StringSpan("lbl"))),
                (h.text(StringSpan("Name")),),
            ),
            h.input((input_a^, h.cls(StringSpan("inp")))),
        ),
    )


comptime _FieldView = type_of(
    inert_html().div(
        (inert_html().cls(StringSpan("form-row")),),
        (
            inert_html().label(
                (
                    AttrBag[ImmStaticOrigin, HEADLESS_FIELD_LABEL_CAP](),
                    inert_html().cls(StringSpan("lbl")),
                ),
                (inert_html().text(StringSpan("Name")),),
            ),
            inert_html().input(
                (
                    AttrBag[ImmStaticOrigin, HEADLESS_FIELD_INPUT_CAP](),
                    inert_html().cls(StringSpan("inp")),
                )
            ),
        ),
    )
)


def test_attr_bag_and_headless() raises:
    var h = HtmlBuilder[HTML_CAP_DATASTAR, ImmStaticOrigin].with_datastar()

    var bag = AttrBag[ImmStaticOrigin, 16]()
    assert_true(bag.push_class(StringSpan("btn")))
    assert_true(bag.push_style(StringSpan("color:blue;")))
    assert_true(
        bag.push_event(StringSpan("data-on:click"), StringSpan("$a = 1"))
    )
    assert_true(
        bag.push_event(
            StringSpan("data-on:keydown__window"), StringSpan("$k = evt.key")
        )
    )

    var btn = _render_str(
        h.button(
            (
                bag^,
                h.cls(StringSpan("rounded px-4")),
                h.style(StringSpan("padding:4px")),
                h.on_click(StringSpan("$b = 2")),
                h.data_class["active"](StringSpan("$a === 1")),
                h.data_attr["aria-expanded"](StringSpan("$open")),
                role(StringSpan("button")),
                aria_label(StringSpan("Submit")),
                aria_expanded(True),
                aria_describedby(StringSpan("help")),
                aria_invalid(False),
                aria_hidden(False),
                aria_live(StringSpan("polite")),
                aria_controls(StringSpan("out")),
                aria_current(StringSpan("step")),
                aria_checked(StringSpan("true")),
                tabindex(0),
            ),
            (h.text(StringSpan("Save")),),
        )
    )
    assert_true('class="btn rounded px-4"' in btn)
    assert_true('style="color:blue; padding:4px"' in btn)
    assert_true('data-on:click="$a = 1; $b = 2"' in btn)
    assert_true('data-on:keydown__window="$k = evt.key"' in btn)
    assert_true('data-class:active="$a === 1"' in btn)
    assert_true('data-attr:aria-expanded="$open"' in btn)
    assert_true('tabindex="0"' in btn)

    # HeadlessFieldAttrs + to_view
    var field_html = _render_str(
        headless_text_field_view[ImmStaticOrigin, _FieldView, _field_view](
            id=StringSpan("username"),
            bind_signal=StringSpan("user.name"),
            description_id=StringSpan("username-desc"),
            is_invalid=True,
        )
    )
    assert_true('<label for="username" class="lbl">Name</label>' in field_html)
    assert_true('id="username"' in field_html)
    assert_true('aria-invalid="true"' in field_html)
    assert_true('aria-describedby="username-desc"' in field_html)
    assert_true('data-bind="user.name"' in field_html)
    assert_true('class="inp"' in field_html)

    # HeadlessDialogAttrs + consumer merging
    var dlg = headless_dialog(
        id=StringSpan("dlg"),
        title_id=StringSpan("dlg-title"),
        show_expr=StringSpan("$open"),
        on_escape_expr=StringSpan("evt.key === 'Escape' && ($open = false)"),
        close_label=StringSpan("Close"),
        close_expr=StringSpan("$open = false"),
    )
    var dlg_a, title_a, desc_a, close_a = dlg^.into_parts()
    _ = desc_a^
    var dlg_html = _render_str(
        h.dialog(
            (dlg_a^, h.cls(StringSpan("shadow-lg"))),
            (
                h.h2((title_a^,), (h.text(StringSpan("Title")),)),
                h.button((close_a^,), (h.text(StringSpan("Close")),)),
            ),
        )
    )
    assert_true('role="dialog"' in dlg_html)
    assert_true('aria-modal="true"' in dlg_html)
    assert_true('aria-labelledby="dlg-title"' in dlg_html)
    assert_true('data-show="$open"' in dlg_html)
    assert_true("data-on:keydown__window=" in dlg_html)
    assert_true('class="shadow-lg"' in dlg_html)


# ---------------------------------------------------------------------------
# Suite 3: RegionAllocation Overflow, Rollback, AsgiBytes, Effect & Datastar SSE
# ---------------------------------------------------------------------------


struct _UnitWorkSeg:
    pass


struct _UnitPaySeg:
    pass


struct _UnitEnv(HasAsgiPayloadMemory, UnsafeAuditedCapture):
    var work: PreparedMemory
    var pay: RegionAllocator

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, var work: PreparedMemory, var pay: RegionAllocator):
        self.work = work^
        self.pay = pay^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work

    def asgi_payload_allocator(ref self) -> ref[self] RegionAllocator:
        return self.pay


struct _HtmlErrPolicy(FailurePolicy):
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


def _mem_to_html(err: MemoryError) -> HtmlError:
    return HtmlError.memory(err)


def _id_html(var err: HtmlError) -> HtmlError:
    return err^


def test_region_overflow_asgi_bytes_effect_and_datastar_sse() raises:
    var plan = MemoryPlan(2 * 1024 * 1024, alignment=64)
    var work_reg = plan.partition(
        Partition[_UnitWorkSeg](64, 4096, alignment=64)
    )
    var pay_reg = plan.partition(Partition[_UnitPaySeg](8, 1024, alignment=64))
    var sealed = plan^.seal()

    var work_mem = work_reg.select(RegionKey[_UnitWorkSeg]()).try_clone()
    var pay_mem = pay_reg.select(RegionKey[_UnitPaySeg]()).try_clone()
    var pay_alloc = RegionAllocator(pay_mem)

    var h = inert_html()
    var card = h.article(
        (h.id(StringSpan("card-1")), h.cls(StringSpan("card"))),
        (h.h3((), (h.text(StringSpan("Order #42")),)),),
    )

    # 1. Overflow refusal & atomic rollback (0 bytes leaked)
    var refused = False
    try:
        _ = render_to_allocation(card, pay_alloc, 10)
    except err:
        refused = err.is_memory()
    assert_true(refused)
    assert_equal(pay_mem.usage().active, 0)

    var scratch = pay_alloc.allocate_bytes(20, 1)
    var sink = HtmlSink(scratch.mutable_span())
    sink.write_static["<p>ok</p>"]()
    var mark = sink.checkpoint()
    sink.write_static["<p>overflows twenty bytes</p>"]()
    assert_true(sink.has_error())
    sink.rollback(mark)
    assert_equal(String(sink.written_str()), "<p>ok</p>")
    _ = sink^
    _ = scratch^
    assert_equal(pay_mem.usage().active, 0)

    # 2. render_html_bytes -> zero-copy ASGI_BYTES_MOJO_OWNED
    var bytes = render_html_bytes(card, pay_alloc, 512)
    assert_equal(bytes.kind(), ASGI_BYTES_MOJO_OWNED)
    assert_equal(
        bytes.to_utf8_string(),
        '<article id="card-1" class="card"><h3>Order #42</h3></article>',
    )
    assert_true(pay_mem.usage().active >= 2)
    _ = bytes^
    assert_equal(pay_mem.usage().active, 0)

    # 3. Lazy Effect[AsgiBytes, HtmlError, _UnitEnv] execution
    var env = _UnitEnv(work_mem.try_clone(), pay_alloc.try_clone())
    var c = EffectConstruction[HtmlError, _UnitEnv](
        work_mem.try_clone(), _mem_to_html
    )
    var eff = render_html_effect[type_of(card), HtmlError, _UnitEnv, _id_html](
        c, card^, 512
    )
    var out = eff.run(env, _HtmlErrPolicy()).take()
    assert_equal(out.kind(), ASGI_BYTES_MOJO_OWNED)
    assert_equal(
        out.to_utf8_string(),
        '<article id="card-1" class="card"><h3>Order #42</h3></article>',
    )
    _ = out^
    _ = eff^
    _ = c^
    _ = env^
    assert_equal(pay_mem.usage().active, 0)
    assert_equal(work_mem.usage().active, 0)

    # 4. Datastar SSE frame wire formats (elements single-line + multi-line + signals)
    var patch_node = h.div(
        (h.id(StringSpan("orders")),),
        (h.text(StringSpan("line1\nline2")),),
    )
    var sse_el = datastar_patch_elements(
        patch_node,
        StringSpan("#orders"),
        pay_alloc,
        512,
        mode=StringSpan("outer"),
        event_id=StringSpan("evt-1"),
    )
    assert_equal(
        sse_el.to_utf8_string(),
        (
            "event: datastar-patch-elements\n"
            "id: evt-1\n"
            "data: selector #orders\n"
            "data: mode outer\n"
            'data: elements <div id="orders">line1\n'
            "data: elements line2</div>\n\n"
        ),
    )
    _ = sse_el^

    var sse_sig = datastar_patch_signals(
        StringSpan('{"count":7}'),
        pay_alloc,
        512,
        only_if_missing=True,
    )
    assert_equal(
        sse_sig.to_utf8_string(),
        (
            "event: datastar-patch-signals\n"
            "data: onlyIfMissing true\n"
            'data: signals {"count":7}\n\n'
        ),
    )
    _ = sse_sig^
    assert_equal(pay_mem.usage().active, 0)
    _ = sealed^


# ---------------------------------------------------------------------------
# Suite 4: Live ASGI Progressive Streaming SSR + Datastar SSE + Tier-1 fast_sync
# ---------------------------------------------------------------------------


struct _RustSeg:
    pass


struct _DriverSeg:
    pass


struct _PayloadSeg:
    pass


struct _CleanupSeg:
    pass


struct _LiveStats(Movable, UnsafeAuditedCapture):
    var quick_hits: Atomic[Int64]
    var stream_hits: Atomic[Int64]
    var sse_hits: Atomic[Int64]

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        self.quick_hits = Atomic[Int64](0)
        self.stream_hits = Atomic[Int64](0)
        self.sse_hits = Atomic[Int64](0)


struct _LiveServices(Movable, UnsafeAuditedCapture):
    var driver_mem: PreparedMemory
    var cleanup_mem: PreparedMemory
    var rust_alloc: RegionAllocator
    var payload_alloc: RegionAllocator
    var rt: AsgiTokioRuntime
    var clk: TokioSleepingClock
    var tasks: MAXCPUProvider[4]
    var stats: SharedSlot[_LiveStats]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var driver_mem: PreparedMemory,
        var cleanup_mem: PreparedMemory,
        var rust_alloc: RegionAllocator,
        var payload_alloc: RegionAllocator,
        var rt: AsgiTokioRuntime,
        var clk: TokioSleepingClock,
        var tasks: MAXCPUProvider[4],
        var stats: SharedSlot[_LiveStats],
    ):
        self.driver_mem = driver_mem^
        self.cleanup_mem = cleanup_mem^
        self.rust_alloc = rust_alloc^
        self.payload_alloc = payload_alloc^
        self.rt = rt^
        self.clk = clk^
        self.tasks = tasks^
        self.stats = stats^


struct _LiveEnv(
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasCancellation,
    HasClock,
    HasMAXTaskProvider,
    HasTaskEnvironment,
    HasTokioRuntime,
    UnsafeAuditedCapture,
):
    comptime SharedServices = SharedSlot[_LiveServices]
    comptime ClockType = TokioSleepingClock
    comptime task_width = 4

    var services: SharedSlot[_LiveServices]
    var cancel: RunCancellation
    var conn: Optional[AsgiConnection]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var services: SharedSlot[_LiveServices],
        var cancel: RunCancellation,
        conn: Optional[AsgiConnection],
    ):
        self.services = services^
        self.cancel = cancel^
        self.conn = conn

    def memory(ref self) -> ref[self] PreparedMemory:
        return Pointer[PreparedMemory, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self.services.value().driver_mem)
            )
        )[]

    def asgi_driver_memory(ref self) -> ref[self] PreparedMemory:
        return Pointer[PreparedMemory, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self.services.value().driver_mem)
            )
        )[]

    def asgi_cleanup_memory(ref self) -> ref[self] PreparedMemory:
        return Pointer[PreparedMemory, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self.services.value().cleanup_mem)
            )
        )[]

    def rust_server_allocator(ref self) -> ref[self] RegionAllocator:
        return Pointer[RegionAllocator, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self.services.value().rust_alloc)
            )
        )[]

    def asgi_payload_allocator(ref self) -> ref[self] RegionAllocator:
        return Pointer[RegionAllocator, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self.services.value().payload_alloc)
            )
        )[]

    def tokio_runtime(ref self) -> ref[self] AsgiTokioRuntime:
        return Pointer[AsgiTokioRuntime, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.services.value().rt))
        )[]

    def clock(ref self) -> ref[self] TokioSleepingClock:
        return Pointer[TokioSleepingClock, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.services.value().clk))
        )[]

    def task_provider(ref self) -> ref[self] MAXCPUProvider[4]:
        return Pointer[MAXCPUProvider[4], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.services.value().tasks))
        )[]

    def task_environment(self) raises MemoryError -> Self:
        return Self(
            self.services.try_clone(), self.cancel.try_clone(), self.conn
        )

    def stats_slot(ref self) -> ref[self] SharedSlot[_LiveStats]:
        return Pointer[SharedSlot[_LiveStats], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.services.value().stats))
        )[]

    def cancellation(ref self) -> ref[self] RunCancellation:
        return self.cancel

    def asgi_connection(self) -> Optional[AsgiConnection]:
        return self.conn

    def snapshot_host_services(
        self,
    ) raises MemoryError -> SharedSlot[_LiveServices]:
        return self.services.try_clone()

    @staticmethod
    def bind_request(
        services: SharedSlot[_LiveServices],
        var connection: AsgiConnection,
        var cancel: RunCancellation,
    ) raises MemoryError -> Self:
        return Self(services.try_clone(), cancel^, connection)


def _asgi_on_mem(err: MemoryError) -> AsgiError:
    return AsgiError.from_memory(err)


def _asgi_id_err(err: AsgiError) -> AsgiError:
    return err


def _html_to_asgi_err(var err: HtmlError) -> AsgiError:
    if case .some(mem) = err.memory_error():
        return AsgiError.from_memory(mem)
    return AsgiError.invalid()


def _noop_done(
    cap: Int, var done: HttpResponseHandle[HttpPhase.complete, False, True]
) -> NoneType:
    return None


def _noop_err(
    var err: AsgiError, c: EffectConstruction[AsgiError, _LiveEnv]
) -> Effect[NoneType, AsgiError, _LiveEnv]:
    try:
        var mem = c.memory().try_clone()
        return Effect[NoneType, AsgiError, _LiveEnv].succeed[_asgi_on_mem](
            NoneType(), mem
        )
    except mem_err:
        return Effect[NoneType, AsgiError, _LiveEnv].refused(
            mem_err^, _asgi_on_mem
        )


def _fast_sync_html(
    scope: AsgiScope,
    services: SharedSlot[_LiveServices],
    mut reply: CAsgiQuickReply,
) -> Int32:
    if scope.path_equals("/quick"):
        ref svc = services.value()
        _ = svc.stats._unsafe_mut_pointer()[].quick_hits.fetch_add(1)
        var h = inert_html()
        var node = h.main_el(
            (h.id(StringSpan("quick")),),
            (h.h1((), (h.text(StringSpan("Tier-1 Fast HTML")),)),),
        )
        try:
            return render_quick_html[200](
                reply, HttpStatus[200](), node, svc.payload_alloc, 512
            )
        except:
            return ASGI_PENDING
    return ASGI_PENDING


def _compute_slot_job(ctx: c_size_t) abi(.c) -> Int32:
    return Int32(42)


def _render_stream_slot(
    cap: Int,
    var slot_val: Int32,
    ref env: _LiveEnv,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> AsgiBytes:
    var h = inert_html()
    var frag = h.section(
        (h.id(StringSpan("slot")),),
        (
            h.p(
                (),
                (
                    h.text(StringSpan("Resolved slot=")),
                    h.int_text(Int(slot_val)),
                ),
            ),
        ),
    )
    return render_html_bytes(frag, alloc, max_bytes)


def _sse_step_finish(
    var cap: Int,
    var handle: HttpResponseHandle[HttpPhase.body_streaming, False, True],
    mut env: _LiveEnv,
) -> Effect[NoneType, AsgiError, _LiveEnv]:
    _ = cap
    var c: EffectConstruction[AsgiError, _LiveEnv]
    try:
        c = EffectConstruction[AsgiError, _LiveEnv](
            env.memory().try_clone(), _asgi_on_mem
        )
    except mem_err:
        handle^.abort()
        return Effect[NoneType, AsgiError, _LiveEnv].refused(
            mem_err^, _asgi_on_mem
        )
    return finish_datastar_sse[AsgiError, _LiveEnv](
        handle^, c, _asgi_id_err
    ).map_with_storage[Int, NoneType, _noop_done](c, 0)


def _sse_step_signals(
    var cap: Int,
    var handle: HttpResponseHandle[HttpPhase.body_streaming, False, True],
    mut env: _LiveEnv,
) -> Effect[NoneType, AsgiError, _LiveEnv]:
    _ = cap
    var c: EffectConstruction[AsgiError, _LiveEnv]
    try:
        c = EffectConstruction[AsgiError, _LiveEnv](
            env.memory().try_clone(), _asgi_on_mem
        )
    except mem_err:
        handle^.abort()
        return Effect[NoneType, AsgiError, _LiveEnv].refused(
            mem_err^, _asgi_on_mem
        )
    try:
        return send_datastar_patch_signals[
            Int, NoneType, AsgiError, _LiveEnv, _sse_step_finish
        ](
            handle^,
            c,
            _asgi_id_err,
            StringSpan('{"ready":true}'),
            env.asgi_payload_allocator(),
            512,
            0,
        )
    except html_err:
        return Effect[NoneType, AsgiError, _LiveEnv].fail_once[_asgi_on_mem](
            _html_to_asgi_err(html_err^), c.memory()
        )


def _sse_step_elements(
    var cap: Int,
    var handle: HttpResponseHandle[HttpPhase.started, False, True],
    mut env: _LiveEnv,
) -> Effect[NoneType, AsgiError, _LiveEnv]:
    _ = cap
    var c: EffectConstruction[AsgiError, _LiveEnv]
    try:
        c = EffectConstruction[AsgiError, _LiveEnv](
            env.memory().try_clone(), _asgi_on_mem
        )
    except mem_err:
        handle^.abort()
        return Effect[NoneType, AsgiError, _LiveEnv].refused(
            mem_err^, _asgi_on_mem
        )
    var h = inert_html()
    var patch = h.div(
        (h.id(StringSpan("feed")),), (h.text(StringSpan("live")),)
    )
    try:
        return send_datastar_patch_elements[
            type_of(patch), Int, NoneType, AsgiError, _LiveEnv, _sse_step_signals
        ](
            handle^,
            c,
            _asgi_id_err,
            patch,
            StringSpan("#feed"),
            env.asgi_payload_allocator(),
            512,
            0,
        )
    except html_err:
        return Effect[NoneType, AsgiError, _LiveEnv].fail_once[_asgi_on_mem](
            _html_to_asgi_err(html_err^), c.memory()
        )


def _render_nonced_page(
    cap: Int,
    ref env: _LiveEnv,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> AsgiBytes:
    var h = HtmlBuilder[HTML_CAP_NONCE, ImmStaticOrigin].with_nonce(
        StringSpan("req-nonce-99")
    )
    var doc = h.document(
        (),
        (
            h.head((), (h.title((), (h.text(StringSpan("Effect HTML")),)),)),
            h.body(
                (),
                (
                    h.h1((), (h.text(StringSpan("Hello <World>")),)),
                    h.script_inline((), StringSpan("window.__ok = 1;")),
                ),
            ),
        ),
    )
    return render_html_bytes(doc, alloc, max_bytes)


def _send_rendered_page(
    cap: Int, var body: AsgiBytes, mut env: _LiveEnv
) -> Effect[NoneType, AsgiError, _LiveEnv]:
    var c: EffectConstruction[AsgiError, _LiveEnv]
    try:
        c = EffectConstruction[AsgiError, _LiveEnv](
            env.memory().try_clone(), _asgi_on_mem
        )
    except mem_err:
        return Effect[NoneType, AsgiError, _LiveEnv].refused(
            mem_err^, _asgi_on_mem
        )
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[NoneType, AsgiError, _LiveEnv].succeed[_asgi_on_mem](
            NoneType(), c.memory()
        )
    return (
        HttpResponseHandle.begin(conn)
        .complete_bytes[200, "text/html; charset=utf-8", AsgiError, _LiveEnv](
            c, _asgi_id_err, body^
        )
        .map_with_storage[Int, NoneType, _noop_done](c, 0)
    )


comptime _LIVE_ROUTES: Array[RouteEntry, 4] = [
    RouteEntry("GET", "/page", 1),
    RouteEntry("GET", "/stream", 2),
    RouteEntry("GET", "/events", 3),
    RouteEntry("GET", "/suspense", 4),
]


def _render_suspense_ok(
    slot_name: StaticString,
    var val: NoneType,
    ref env: _LiveEnv,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> AsgiBytes:
    _ = val
    _ = env
    var h = inert_html()
    var slot_span = StringSpan[ImmStaticOrigin](
        unsafe_from_utf8=slot_name.as_bytes()
    )
    var node = h.section(
        (h.slot_attr(slot_span),),
        (h.text(StringSpan("resolved:")), h.text(slot_span)),
    )
    return render_html_bytes(node, alloc, max_bytes)


def _render_suspense_fallback(
    slot_name: StaticString,
    var err: Optional[AsgiError],
    timed_out: Bool,
    ref env: _LiveEnv,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> AsgiBytes:
    _ = err^
    _ = env
    var h = inert_html()
    var slot_span = StringSpan[ImmStaticOrigin](
        unsafe_from_utf8=slot_name.as_bytes()
    )
    var label_span = StringSpan("timeout:") if timed_out else StringSpan(
        "fallback:"
    )
    var node = h.section(
        (h.slot_attr(slot_span),),
        (h.text(label_span), h.text(slot_span)),
    )
    return render_html_bytes(node, alloc, max_bytes)


def _live_dispatch(
    cap: Int, var ignored: NoneType, mut env: _LiveEnv
) -> Effect[NoneType, AsgiError, _LiveEnv]:
    var c: EffectConstruction[AsgiError, _LiveEnv]
    try:
        c = EffectConstruction[AsgiError, _LiveEnv](
            env.memory().try_clone(), _asgi_on_mem
        )
    except mem_err:
        return Effect[NoneType, AsgiError, _LiveEnv].refused(
            mem_err^, _asgi_on_mem
        )
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[NoneType, AsgiError, _LiveEnv].succeed[_asgi_on_mem](
            NoneType(), c.memory()
        )
    var scope = conn.scope()
    var route = StaticRouteTable[4, _LIVE_ROUTES].dispatch(scope)

    if route == 1:
        return render_html_with_env_effect[
            Int, AsgiError, _LiveEnv, _render_nonced_page, _html_to_asgi_err
        ](c, 0, 2048).flat_map_with_storage[Int, NoneType, _send_rendered_page](
            c, 0
        )

    if route == 2:
        _ = env.stats_slot()._unsafe_mut_pointer()[].stream_hits.fetch_add(1)
        var h = inert_html()
        var page = h.document(
            (),
            (
                h.head((), (h.title((), (h.text(StringSpan("Stream")),)),)),
                h.body(
                    (),
                    (
                        h.header((), (h.text(StringSpan("Shell")),)),
                        h.stream_outlet(),
                        h.footer((), (h.text(StringSpan("Done")),)),
                    ),
                ),
            ),
        )
        var slot_eff = asgi_tokio_blocking[AsgiError, _LiveEnv](
            c, _asgi_id_err, c_size_t(0), _compute_slot_job
        )
        return stream_html_split_with_slot[
            type_of(page),
            Int32,
            Int,
            AsgiError,
            _LiveEnv,
            _render_stream_slot,
            _asgi_id_err,
            _html_to_asgi_err,
            _asgi_on_mem,
        ](
            HttpResponseHandle.begin(conn),
            c,
            env.asgi_payload_allocator(),
            512,
            512,
            256,
            page,
            slot_eff^,
            0,
        ).map_with_storage[
            Int, NoneType, _noop_done
        ](
            c, 0
        )

    if route == 4:
        var h = inert_html()
        var page = h.document(
            (),
            (
                h.head((), (h.title((), (h.text(StringSpan("Suspense")),)),)),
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
                                            (h.name(StringSpan("slow")),),
                                            (
                                                h.text(
                                                    StringSpan("Loading slow")
                                                ),
                                            ),
                                        ),
                                        h.slot(
                                            (h.name(StringSpan("fast")),),
                                            (
                                                h.text(
                                                    StringSpan("Loading fast")
                                                ),
                                            ),
                                        ),
                                        h.slot(
                                            (h.name(StringSpan("timed")),),
                                            (
                                                h.text(
                                                    StringSpan("Loading timed")
                                                ),
                                            ),
                                        ),
                                    ),
                                ),
                                h.stream_outlet(),
                            ),
                        ),
                        h.footer((), (h.text(StringSpan("All Settled")),)),
                    ),
                ),
            ),
        )
        var boundaries: PreparedValues[SuspenseBoundary[AsgiError, _LiveEnv]]
        try:
            _ = SuspenseStreamDemand.storage_bytes[AsgiError](3)
            boundaries = PreparedValues[SuspenseBoundary[AsgiError, _LiveEnv]](
                c.memory(), 3
            )
            boundaries.append(
                make_suspense_boundary[
                    NoneType,
                    AsgiError,
                    StaticString,
                    AsgiError,
                    _LiveEnv,
                    _render_suspense_ok,
                    _render_suspense_fallback,
                    _html_to_asgi_err,
                    _asgi_on_mem,
                ](
                    c,
                    sleep_with_storage[_LiveEnv, AsgiError](
                        c, Duration.from_milliseconds(UInt64(80))
                    ),
                    "slow",
                    512,
                )
            )
            boundaries.append(
                make_suspense_boundary[
                    NoneType,
                    AsgiError,
                    StaticString,
                    AsgiError,
                    _LiveEnv,
                    _render_suspense_ok,
                    _render_suspense_fallback,
                    _html_to_asgi_err,
                    _asgi_on_mem,
                ](
                    c,
                    sleep_with_storage[_LiveEnv, AsgiError](
                        c, Duration.from_milliseconds(UInt64(5))
                    ),
                    "fast",
                    512,
                )
            )
            boundaries.append(
                make_suspense_boundary_with_timeout[
                    NoneType,
                    AsgiError,
                    StaticString,
                    AsgiError,
                    _LiveEnv,
                    _render_suspense_ok,
                    _render_suspense_fallback,
                    _html_to_asgi_err,
                    _asgi_on_mem,
                ](
                    c,
                    sleep_with_storage[_LiveEnv, AsgiError](
                        c, Duration.from_milliseconds(UInt64(250))
                    ),
                    "timed",
                    512,
                    Duration.from_milliseconds(UInt64(20)),
                )
            )
        except mem_err:
            return Effect[NoneType, AsgiError, _LiveEnv].refused(
                mem_err^, _asgi_on_mem
            )
        return stream_html_suspense[
            type_of(page),
            AsgiError,
            _LiveEnv,
            _asgi_id_err,
            _html_to_asgi_err,
            _asgi_on_mem,
        ](
            HttpResponseHandle.begin(conn),
            c,
            env.asgi_payload_allocator(),
            SuspenseStreamPlan(max_prefix_bytes=1024, max_suffix_bytes=256),
            page,
            boundaries^,
        ).map_with_storage[
            Int, NoneType, _noop_done
        ](
            c, 0
        )

    if route == 3:
        _ = env.stats_slot()._unsafe_mut_pointer()[].sse_hits.fetch_add(1)
        return start_datastar_sse[
            Int, NoneType, AsgiError, _LiveEnv, _sse_step_elements
        ](HttpResponseHandle.begin(conn), c, _asgi_id_err, 0)

    return (
        HttpResponseHandle.begin(conn)
        .complete_static[404, "text/plain", AsgiError, _LiveEnv](
            c, _asgi_id_err, "not found"
        )
        .map_with_storage[Int, NoneType, _noop_done](c, 0)
    )


def _raw_http_exchange(port: UInt16, raw_req: String) -> String:
    var fd = external_call["socket", c_int](c_int(2), c_int(1), c_int(0))
    if fd < 0:
        return String("")
    var sa = Array[UInt8, 16](fill=UInt8(0))
    comptime if CompilationTarget.is_macos():
        sa[0] = UInt8(16)
        sa[1] = UInt8(2)
    else:
        sa[0] = UInt8(2)
        sa[1] = UInt8(0)
    sa[2] = UInt8((Int(port) >> 8) & 0xFF)
    sa[3] = UInt8(Int(port) & 0xFF)
    sa[4] = UInt8(127)
    sa[5] = UInt8(0)
    sa[6] = UInt8(0)
    sa[7] = UInt8(1)
    if external_call["connect", c_int](fd, Pointer(to=sa[0]), c_int(16)) != 0:
        _ = external_call["close", c_int](fd)
        return String("")
    var req_bytes = raw_req.as_bytes()
    _ = external_call["send", c_size_t](
        fd, req_bytes.unsafe_ptr(), c_size_t(len(req_bytes)), c_int(0)
    )
    var out = String()
    var buf = Array[UInt8, 512](fill=UInt8(0))
    while True:
        var n = external_call["recv", Int](
            fd, Pointer(to=buf[0]), c_size_t(512), c_int(0)
        )
        if n <= 0:
            break
        for i in range(n):
            out += chr(Int(buf[i]))
    _ = external_call["close", c_int](fd)
    return out^


def _probe_live_html_server(ctx: c_size_t) abi(.c) -> Int32:
    var port = UInt16(Int(ctx))
    # 1. GET /quick (Tier-1 1-FFI fast_sync)
    var r1 = _raw_http_exchange(
        port,
        "GET /quick HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    )
    if (
        "200 OK" not in r1
        or "text/html; charset=utf-8" not in r1
        or '<main id="quick"><h1>Tier-1 Fast HTML</h1></main>' not in r1
    ):
        return Int32(1)
    # 2. GET /page (lazy Effect[AsgiBytes] + nonced script)
    var r2 = _raw_http_exchange(
        port,
        "GET /page HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    )
    if (
        "200 OK" not in r2
        or "<h1>Hello &lt;World&gt;</h1>" not in r2
        or '<script nonce="req-nonce-99">window.__ok = 1;</script>' not in r2
    ):
        return Int32(2)
    # 3. GET /stream (Progressive Streaming SSR with async slot)
    var r3 = _raw_http_exchange(
        port,
        "GET /stream HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    )
    if (
        "200 OK" not in r3
        or "<!DOCTYPE html><html><head><title>Stream</title></head><body><header>Shell</header>"
        not in r3
        or '<section id="slot"><p>Resolved slot=42</p></section>' not in r3
        or "<footer>Done</footer></body></html>" not in r3
    ):
        return Int32(3)
    # 4. GET /events (Datastar SSE live frames)
    var r4 = _raw_http_exchange(
        port,
        "GET /events HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    )
    if (
        "200 OK" not in r4
        or "text/event-stream" not in r4
        or "event: datastar-patch-elements\n" not in r4
        or 'data: elements <div id="feed">live</div>\n' not in r4
        or "event: datastar-patch-signals\n" not in r4
        or 'data: signals {"ready":true}\n' not in r4
    ):
        return Int32(4)
    # 5. GET /suspense (Single-tree concurrent out-of-order DSD Suspense + timeout fallback)
    var r5 = _raw_http_exchange(
        port,
        (
            "GET /suspense HTTP/1.1\r\nHost: localhost\r\nConnection:"
            " close\r\n\r\n"
        ),
    )
    guard case .some(fast_pos) = r5.find(
        '<section slot="fast">resolved:fast</section>'
    ) else:
        return Int32(5)
    guard case .some(_) = r5.find(
        '<section slot="timed">timeout:timed</section>'
    ) else:
        return Int32(5)
    guard case .some(slow_pos) = r5.find(
        '<section slot="slow">resolved:slow</section>'
    ) else:
        return Int32(5)
    if (
        "200 OK" not in r5
        or '<template shadowrootmode="open">' not in r5
        or "</main><footer>All Settled</footer></body></html>" not in r5
        or not (fast_pos < slow_pos)
    ):
        return Int32(5)
    return Int32(0)


def _use_live_html_host(
    host: AsgiHost, c: EffectConstruction[AsgiError, _LiveEnv]
) -> Effect[Int32, AsgiError, _LiveEnv]:
    return asgi_tokio_blocking[AsgiError, _LiveEnv](
        c, _asgi_id_err, c_size_t(Int(host.port())), _probe_live_html_server
    )


def test_live_asgi_streaming_ssr_and_datastar_sse() raises:
    var tokio_cfg = AsgiTokioConfig(
        worker_threads=UInt32(2),
        max_blocking_threads=UInt32(2),
        task_admission_limit=UInt32(16),
        blocking_admission_limit=UInt32(4),
        prepared_timers=UInt32(16),
        install_os_signal_cancel=False,
        diag_entries=UInt32(64),
        diag_messages=UInt32(64),
        diag_bytes_per_message=UInt32(256),
        diag_snapshots=UInt32(2),
    )
    var cap = AsgiHostCapacities(
        max_connections=UInt32(16),
        max_concurrent_requests=UInt32(8),
        max_queued_requests=UInt32(4),
        queue_wait_ms=UInt32(1000),
        body_frames_per_request=UInt32(8),
        max_body_chunk_bytes=UInt32(16384),
        native_byte_buffers=UInt32(16),
        native_bytes_per_buffer=UInt32(16384),
        max_response_header_fields=UInt32(32),
        max_response_header_bytes=UInt32(4096),
        max_ws_connections=UInt32(4),
        ws_max_message_bytes=UInt32(65536),
        ws_read_buffer_bytes=UInt32(16384),
        ws_write_buffer_bytes=UInt32(16384),
        ws_max_write_buffer_bytes=UInt32(65536),
        ws_max_frame_bytes=UInt32(16384),
        max_scope_extensions=UInt32(4),
        drain_timeout_ms=UInt32(2000),
        http1_header_timeout_ms=UInt32(5000),
        idle_timeout_ms=UInt32(10000),
        protocols=ASGI_PROTOCOL_HTTP1_AND_HTTP2,
        enable_websockets=False,
        enable_lifespan=False,
    )
    var floor = query_rust_demand(tokio_cfg, cap)
    var align = max(64, floor.required_alignment)
    var host_meta = floor.min_host_meta_bytes + 512 * 1024
    var tokio_b = floor.min_tokio_bytes + 128 * 1024
    var reqs_b = floor.min_requests_bytes + 256 * 1024
    var bodies_b = floor.min_bodies_bytes + 256 * 1024
    var ws_b = floor.min_websocket_bytes + 64 * 1024
    var bridge_b = floor.min_bridge_bytes + 64 * 1024
    var rust_total = (
        host_meta + tokio_b + reqs_b + bodies_b + ws_b + bridge_b + 1024 * 1024
    )
    var budget = AsgiRustSegmentBudget(
        total_segment_bytes=rust_total,
        alignment=align,
        host_meta_bytes=host_meta,
        tokio_bytes=tokio_b,
        requests_bytes=reqs_b,
        bodies_bytes=bodies_b,
        websocket_bytes=ws_b,
        bridge_bytes=bridge_b,
        optional_process_bytes=0,
    )
    var rust_seg_cap = rust_total + 1024 * 1024
    var plan = MemoryPlan(rust_seg_cap + 24 * 1024 * 1024, alignment=align)
    var rust_reg = plan.partition(
        Partition[_RustSeg](1, rust_seg_cap, alignment=align)
    )
    var driver_reg = plan.partition(
        Partition[_DriverSeg](1024, 4096, alignment=64)
    )
    var payload_reg = plan.partition(
        Partition[_PayloadSeg](128, 4096, alignment=64)
    )
    var cleanup_reg = plan.partition(
        Partition[_CleanupSeg](256, 4096, alignment=64)
    )
    var sealed = plan^.seal()

    var rust_mem = rust_reg.select(RegionKey[_RustSeg]()).try_clone()
    var driver_mem = driver_reg.select(RegionKey[_DriverSeg]()).try_clone()
    var payload_mem = payload_reg.select(RegionKey[_PayloadSeg]()).try_clone()
    var cleanup_mem = cleanup_reg.select(RegionKey[_CleanupSeg]()).try_clone()

    var rust_alloc = RegionAllocator(rust_mem)
    var payload_alloc = RegionAllocator(payload_mem)
    var stats = (
        driver_mem.reserve[_LiveStats]().initialize(_LiveStats()).share()
    )

    var rt = AsgiTokioRuntime.prepare(rust_alloc, driver_mem, budget, tokio_cfg)
    var clk = TokioSleepingClock(rt.try_clone())
    var contexts: Array[DeviceContext.CPU, 4] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var tasks = MAXCPUProvider[4](contexts^, driver_mem)
    var cancel = RunCancellation.prepare(driver_mem)
    var svc = (
        driver_mem.reserve[_LiveServices]()
        .initialize(
            _LiveServices(
                driver_mem.try_clone(),
                cleanup_mem.try_clone(),
                rust_alloc^,
                payload_alloc^,
                rt^,
                clk^,
                tasks^,
                stats.try_clone(),
            )
        )
        .share()
    )

    var root_env = _LiveEnv(svc^, cancel^, None)
    var c = EffectConstruction[AsgiError, _LiveEnv](
        driver_mem.try_clone(), _asgi_on_mem
    )
    var app = (
        Effect[NoneType, AsgiError, _LiveEnv]
        .succeed[_asgi_on_mem](NoneType(), c.memory())
        .flat_map_with_storage[Int, NoneType, _live_dispatch](c, 0)
    )

    var policy = AsgiPolicy[AsgiError, _LiveEnv](
        HostPolicy(UInt32(2000), True, True), _asgi_id_err, _noop_err, None
    )
    var server = AsgiServer[AsgiError, _LiveEnv](
        "127.0.0.1:0", cap, policy, app^
    ).with_fast_sync[_fast_sync_html]()

    var run_eff = server^.with_host[Int32, _use_live_html_host, _asgi_on_mem](c)

    var exit = run_effect_exit(run_eff^, root_env^)
    assert_true(exit.is_success())
    var probe_rc: Int32
    try:
        probe_rc = exit^.take()
    except reason:
        _ = reason^
        raise Error("expected success exit in live ASGI effect_html test")
    assert_equal(probe_rc, Int32(0))
    assert_equal(Int(stats.value().quick_hits.load()), 1)
    assert_equal(Int(stats.value().stream_hits.load()), 1)
    assert_equal(Int(stats.value().sse_hits.load()), 1)

    # Release all handles & assert ZERO leaked bytes across every segment
    _ = c^
    _ = stats^
    assert_equal(payload_mem.usage().active, 0)
    assert_equal(cleanup_mem.usage().active, 0)
    assert_equal(driver_mem.usage().active, 0)
    assert_equal(rust_mem.usage().active, 0)
    _ = sealed^


def main() raises:
    test_security_and_escaping()
    test_attr_bag_and_headless()
    test_region_overflow_asgi_bytes_effect_and_datastar_sse()
    test_live_asgi_streaming_ssr_and_datastar_sse()
    print(
        "PASS: test_effect_html_runtime (4/4 suites: security,"
        " AttrBag/headless, RegionAllocation/Effect/SSE, live ASGI streaming"
        " SSR + Datastar SSE + 0-leak)"
    )
