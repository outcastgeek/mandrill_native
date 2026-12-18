"""Pure-Mojo Phase 6 unit tests for `@mpkgs/mer` pluggable renderers (`mer.renderers.*`).

Links with ZERO Rust archives (`isPureCoreTest` in `build.zig`):
- Verifies `ProblemJsonRenderer` trait conformance, `RendererName`, `Value == HttpError`,
  `default_content_type()`, `HttpError.to_http_problem()`, and `Configurator` wiring WITHOUT
  invoking `asgi_bridge_render_problem` FFI.
- Thoroughly verifies `StringRenderer`, `JsonRenderer` (over a real `EffectJsonSchema`
  `RecordSchemaBuilder` codec with round-trip parse), `HtmlRenderer` (over `effect_html`
  with XSS escaping, URL sanitization, `WebHtmlContext` nonce/locale/CSRF wiring, and
  `render_localized_nonced_response`), `SuspenseRenderer` & `HtmlStreamRenderer`
  (`StreamOutletNode` split prefix/suffix + `ShadowRootNode` DSD slot chunks),
  `DatastarSseRenderer` & `DatastarSignalsSseRenderer` (pure Datastar v1 SSE framing +
  schema-backed signals + `SsePolicy`), `BeforeRender` globals injection,
  `req.override_renderer` & compile-time `override_renderer`, `MerResponseDraft` merging,
  `render_to_response_effect`, and a consumer-defined custom `_CsvRenderer` implementing
  `MerRenderer` with strict 0-leak verification on both control and payload memory regions.
"""

from std.builtin.rebind import rebind_var
from std.collections.string import StringSpan
from std.testing import assert_equal, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    Defect,
    FailurePolicy,
    Finalization,
    HasMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    ProviderFailure,
    Refusal,
    RegionAllocator,
    RegionKey,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.schema import (
    EffectJsonSchema,
    HasSchemaAst,
    JsonValue,
    JsonWritingCodec,
    ParsePolicy,
    RecordResources,
    RecordSchemaBuilder,
    ReusablePureCodec,
    SchemaIssue,
    SchemaPolicy,
    SchemaString,
    ValidatingCodec,
    json_bool,
    json_i64,
    json_owned_string,
)
from asgi import PROBLEM_JSON_CONTENT_TYPE, SSE_CONTENT_TYPE, SsePolicy
from effect_html import (
    SHADOW_ROOT_CLOSED,
    inert_html,
)
from effect_server_web import (
    default_web_parse_policy,
    default_web_schema_policy,
    default_web_writer_policy,
    parse_json_with_schema,
)
from mer.config import (
    has_active_renderer,
    resolve_effective_renderer_name,
    static_str_eq,
)
from mer.configurator import Configurator
from mer.events import (
    BeforeRenderEvent,
    EVENT_BEFORE_RENDER,
    MerRenderGlobals,
    MerSubscriberRegistry,
)
from mer.http import (
    HttpError,
    MER_BODY_BYTES,
    MER_CT_APPLICATION_JSON,
    MER_CT_TEXT_HTML,
    MER_CT_TEXT_PLAIN,
    MerCookie,
    MerError,
    MerRequest,
    MerResponse,
)
from mer.renderers import (
    DATASTAR_MODE_INNER,
    DatastarElementsPatch,
    DatastarSignalsPatch,
    DatastarSignalsSseRenderer,
    DatastarSseRenderer,
    HtmlRenderer,
    HtmlStreamRenderer,
    JsonRenderer,
    MerRenderContext,
    MerRenderer,
    ProblemJsonRenderer,
    RENDERER_NAME_DATASTAR_SSE,
    RENDERER_NAME_HTML,
    RENDERER_NAME_HTML_STREAM,
    RENDERER_NAME_JSON,
    RENDERER_NAME_PROBLEM_JSON,
    RENDERER_NAME_STRING,
    RENDERER_NAME_SUSPENSE,
    StringRenderer,
    SuspenseRenderer,
    active_renderer_name,
    build_web_html_context,
    effective_renderer_name,
    effective_renderer_name_string,
    html_builder_for_request,
    html_builder_from_spans,
    make_dsd_shadow_slot,
    prepare_split_document,
    render,
    render_datastar_patch_signals_schema,
    render_dsd_shadow_root_chunk,
    render_dsd_slot_chunk,
    render_html_response,
    render_localized_nonced_response,
    render_schema_json,
    render_string_response,
    render_to_response,
    render_to_response_effect,
    render_to_response_for_config,
)


# ---------------------------------------------------------------------------
# Test Memory Segment Tags, Environment, FailurePolicy & Fixtures
# ---------------------------------------------------------------------------


struct _CtrlSeg:
    pass


struct _PaySeg:
    pass


struct _TestEnv(HasMemory, Movable, UnsafeAuditedCapture):
    var mem: PreparedMemory

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, var mem: PreparedMemory):
        self.mem = mem^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


struct _TestMerPolicy(Copyable, FailurePolicy, Movable):
    comptime E = MerError[NoneType]

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> MerError[NoneType]:
        return MerError[NoneType].from_memory(reason.memory_error())

    def interruption(self) -> MerError[NoneType]:
        return MerError[NoneType].renderer_failed(String("interrupted"))

    def provider_failure(self, reason: ProviderFailure) -> MerError[NoneType]:
        _ = reason
        return MerError[NoneType].renderer_failed(String("provider_failure"))

    def defect(self, var reason: Defect) -> MerError[NoneType]:
        _ = reason^
        return MerError[NoneType].renderer_failed(String("defect"))

    def finalization(
        self, var reason: Finalization[MerError[NoneType]]
    ) -> MerError[NoneType]:
        _ = reason^
        return MerError[NoneType].renderer_failed(String("finalization"))


def _response_bytes_str(resp: MerResponse) -> String:
    if case .some(ref body) = resp.body_bytes:
        return body.to_utf8_string()
    return String("")


# ---------------------------------------------------------------------------
# Real `EffectJsonSchema` Record Fixture (Zero Hand-Concatenated JSON)
# ---------------------------------------------------------------------------


@fieldwise_init
struct _OrderRecord(EffectJsonSchema, Movable):
    var item: SchemaString
    var quantity: Int64
    var paid: Bool


def _construct_order(
    var args: Tuple[SchemaString, Int64, Bool]
) -> _OrderRecord:
    var item, quantity, paid = args^
    return _OrderRecord(item^, quantity, paid)


# ---------------------------------------------------------------------------
# Consumer-Defined Custom `MerRenderer` Fixture (`_CsvRenderer`)
# ---------------------------------------------------------------------------


@fieldwise_init
struct _CsvRow(Copyable, Movable):
    var col1: String
    var col2: String
    var col3: String


struct _CsvRenderer(
    Copyable, ImplicitlyCopyable, MerRenderer, Movable, UnsafeAuditedCapture
):
    """Consumer-defined custom `"csv"` renderer demonstrating full Pyramid pluggability.
    """

    comptime RendererName: StaticString = StaticString("csv")
    comptime Value = _CsvRow

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def default_content_type(self) -> StaticString:
        return StaticString("text/csv; charset=utf-8")

    def render(
        self,
        value: Self.Value,
        globals: MerRenderGlobals,
        alloc: RegionAllocator,
        max_bytes: Int,
    ) raises MerError[NoneType] -> MerResponse:
        var delim = String(",")
        var maybe_delim = globals.get(String("csv_delimiter"))
        if case .some(ref d) = maybe_delim:
            if d.byte_length() > 0:
                delim = d.copy()
        var line = String("")
        var maybe_prefix = globals.get(String("header_prefix"))
        if case .some(ref p) = maybe_prefix:
            if p.byte_length() > 0:
                line += p
                line += delim
        line += value.col1
        line += delim
        line += value.col2
        line += delim
        line += value.col3
        var resp = render_string_response(
            line,
            alloc,
            max_bytes,
            content_type=self.default_content_type(),
        )
        var maybe_seen = globals.get(String("seen_renderer"))
        if case .some(ref seen) = maybe_seen:
            resp = resp^.set_header(String("X-Seen-Renderer"), seen.copy())
        var maybe_route = globals.get(String("seen_route"))
        if case .some(ref rname) = maybe_route:
            resp = resp^.set_header(String("X-Seen-Route"), rname.copy())
        return resp^


struct _DummyViewMarker:
    pass


def _inject_csv_globals(mut ev: BeforeRenderEvent):
    ev.set(String("csv_delimiter"), String(";"))
    ev.set(String("header_prefix"), String("REPORT"))
    ev.set(String("seen_renderer"), ev.renderer_name.copy())
    ev.set(String("seen_route"), ev.route_name.copy())
    ev.set(String("seen_view"), ev.view_name.copy())
    ev.set(String("seen_context"), ev.context_kind.copy())


def _inject_html_csrf_global(mut ev: BeforeRenderEvent):
    ev.set(String("csrf_token"), String("csrf-from-before-render"))


# ---------------------------------------------------------------------------
# 1. `StringRenderer` Tests (Normal, Empty, Overflow 0-Slot, Custom CT, 0-Leak)
# ---------------------------------------------------------------------------


def test_string_renderer_and_zero_leak() raises:
    comptime assert static_str_eq(
        StringRenderer.RendererName, RENDERER_NAME_STRING
    )
    comptime assert conforms_to(StringRenderer, MerRenderer)

    var plan = MemoryPlan(512 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var pay_reg = plan.partition(
        Partition[_PaySeg](16, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    var pay_mem = pay_reg.select(RegionKey[_PaySeg]()).try_clone()
    var pay_alloc = RegionAllocator(pay_mem)

    var renderer = StringRenderer()
    assert_equal(
        String(renderer.default_content_type()), String(MER_CT_TEXT_PLAIN)
    )

    var resp = render(
        renderer,
        String("Hello, Pyramid in Mojo!"),
        MerRenderGlobals(),
        pay_alloc,
        128,
    )
    assert_equal(resp.status_code, UInt16(200))
    assert_equal(resp.content_type, String(MER_CT_TEXT_PLAIN))
    assert_equal(resp.body_kind, MER_BODY_BYTES)
    assert_equal(_response_bytes_str(resp), "Hello, Pyramid in Mojo!")
    assert_true(pay_mem.usage().active > 0)
    _ = resp^
    assert_equal(pay_mem.usage().active, 0)

    # Empty string consumes zero regional slots.
    var empty_resp = render(
        renderer, String(""), MerRenderGlobals(), pay_alloc, 64
    )
    assert_equal(empty_resp.status_code, UInt16(200))
    assert_equal(_response_bytes_str(empty_resp), "")
    assert_equal(pay_mem.usage().active, 0)
    _ = empty_resp^

    # Custom status + media type.
    var md_renderer = StringRenderer(
        content_type=StaticString("text/markdown; charset=utf-8"),
        status_code=UInt16(201),
    )
    var md_resp = render(
        md_renderer, String("# Title"), MerRenderGlobals(), pay_alloc, 64
    )
    assert_equal(md_resp.status_code, UInt16(201))
    assert_equal(md_resp.content_type, "text/markdown; charset=utf-8")
    assert_equal(_response_bytes_str(md_resp), "# Title")
    _ = md_resp^
    assert_equal(pay_mem.usage().active, 0)

    # Overflow rejects with ValueTooLarge BEFORE reserving a regional slot.
    var saw_overflow = False
    try:
        var bad = render(
            renderer, String("123456789"), MerRenderGlobals(), pay_alloc, 4
        )
        _ = bad^
    except err:
        if case .some(mem_err) = err.memory_error():
            saw_overflow = (
                mem_err.code == MemoryError.ValueTooLarge
                and mem_err.requested == 9
                and mem_err.available == 4
            )
    assert_true(saw_overflow)
    assert_equal(pay_mem.usage().active, 0)

    # Non-positive max_bytes fails with MerError.Config (zero silent clamps).
    var saw_bad_max = False
    try:
        var bad2 = render(
            renderer, String("ok"), MerRenderGlobals(), pay_alloc, 0
        )
        _ = bad2^
    except err:
        saw_bad_max = err.is_config()
    assert_true(saw_bad_max)
    assert_equal(pay_mem.usage().active, 0)

    _ = pay_alloc^
    _ = pay_mem^
    _ = sealed^


# ---------------------------------------------------------------------------
# 2. `JsonRenderer` + Real `EffectJsonSchema` Record Codec + Round-Trip Tests
# ---------------------------------------------------------------------------


def _verify_order_json_codec_suite[
    C: ValidatingCodec & JsonWritingCodec
](
    var codec: C,
    ctrl_mem: PreparedMemory,
    pay_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
    parse_policy: ParsePolicy,
    schema_policy: SchemaPolicy,
) raises:
    comptime assert C.A == _OrderRecord, "expected _OrderRecord codec"
    comptime assert C.Encoded == JsonValue, "expected JsonValue codec"

    var writer_policy = default_web_writer_policy(1024, 8)
    var renderer = JsonRenderer(
        codec^, writer_policy, Optional(ctrl_mem.try_clone())
    )
    comptime assert static_str_eq(
        type_of(renderer).RendererName, RENDERER_NAME_JSON
    )
    comptime assert conforms_to(type_of(renderer), MerRenderer)
    assert_equal(
        String(renderer.default_content_type()), String(MER_CT_APPLICATION_JSON)
    )

    var order = _OrderRecord(
        SchemaString.from_text(StringSpan('espresso "double"'), ctrl_mem),
        Int64(3),
        True,
    )
    var order_as_a = rebind_var[C.A](order^)

    # Render through `MerRenderer` interface.
    # `RecordSchemaBuilder` prepends fields onto `RecordFields`, so `write_json_fields`
    # emits fields in reverse builder order: paid, quantity, item.
    var resp = render(renderer, order_as_a, MerRenderGlobals(), pay_alloc, 1024)
    assert_equal(resp.status_code, UInt16(200))
    assert_equal(resp.content_type, String(MER_CT_APPLICATION_JSON))
    var json_text = _response_bytes_str(resp)
    assert_equal(
        json_text,
        '{"paid":true,"quantity":3,"item":"espresso \\"double\\""}',
    )

    # Round-trip decode & validate through `effect_server_web.parse_json_with_schema`.
    var decoded_raw = parse_json_with_schema(
        renderer.schema,
        json_text.as_bytes(),
        parse_policy,
        ctrl_mem,
        schema_policy,
    )
    var decoded = rebind_var[_OrderRecord](decoded_raw^)
    assert_equal(String(decoded.item.as_str()), 'espresso "double"')
    assert_equal(decoded.quantity, Int64(3))
    assert_true(decoded.paid)
    _ = decoded^
    _ = resp^
    assert_equal(pay_mem.usage().active, 0)

    # Convenience `render_schema_json` (auto-derived RFC 8259 depth ceiling, 0 magic numbers).
    var conv_resp = render_schema_json(
        renderer.schema, order_as_a, pay_alloc, 512, status_code=UInt16(201)
    )
    assert_equal(conv_resp.status_code, UInt16(201))
    assert_equal(
        _response_bytes_str(conv_resp),
        '{"paid":true,"quantity":3,"item":"espresso \\"double\\""}',
    )
    _ = conv_resp^
    assert_equal(pay_mem.usage().active, 0)

    # Tight `max_bytes` overflow rejects with ValueTooLarge and 0 payload slots leaked.
    var saw_overflow = False
    try:
        var too_small = render(
            renderer, order_as_a, MerRenderGlobals(), pay_alloc, 12
        )
        _ = too_small^
    except err:
        if case .some(mem_err) = err.memory_error():
            saw_overflow = mem_err.code == MemoryError.ValueTooLarge
    assert_true(saw_overflow)
    assert_equal(pay_mem.usage().active, 0)

    # Non-positive max_bytes fails with MerError.Config.
    var saw_cfg = False
    try:
        var bad = render_schema_json(renderer.schema, order_as_a, pay_alloc, 0)
        _ = bad^
    except err:
        saw_cfg = err.is_config()
    assert_true(saw_cfg)

    _ = order_as_a^
    _ = renderer^


def _build_and_run_order_json_defect_step[
    CItem: ReusablePureCodec
    & HasSchemaAst
    & ValidatingCodec
    & JsonWritingCodec,
    CQty: ReusablePureCodec & HasSchemaAst & ValidatingCodec & JsonWritingCodec,
    CPaid: ReusablePureCodec
    & HasSchemaAst
    & ValidatingCodec
    & JsonWritingCodec,
](
    var item_codec: CItem,
    var qty_codec: CQty,
    var paid_codec: CPaid,
    ctrl_mem: PreparedMemory,
    pay_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
    parse_policy: ParsePolicy,
    schema_policy: SchemaPolicy,
    var resources: RecordResources,
) raises Defect -> Optional[Error]:
    var codec = (
        RecordSchemaBuilder[_OrderRecord]
        .new("order_record", ctrl_mem)
        .field(item_codec^)
        .field(qty_codec^)
        .field(paid_codec^)
        .finish(_construct_order, parse_policy, resources^)
    )
    try:
        _verify_order_json_codec_suite(
            codec^, ctrl_mem, pay_mem, pay_alloc, parse_policy, schema_policy
        )
        return None
    except err:
        return Optional(err^)


def _build_and_run_order_json_issue_step(
    ctrl_mem: PreparedMemory,
    pay_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
    parse_policy: ParsePolicy,
    schema_policy: SchemaPolicy,
    var resources: RecordResources,
) raises SchemaIssue -> Optional[Error]:
    var item_codec = json_owned_string(ctrl_mem)
    var qty_codec = json_i64(ctrl_mem)
    var paid_codec = json_bool(ctrl_mem)
    try:
        return _build_and_run_order_json_defect_step(
            item_codec^,
            qty_codec^,
            paid_codec^,
            ctrl_mem,
            pay_mem,
            pay_alloc,
            parse_policy,
            schema_policy,
            resources^,
        )
    except defect:
        _ = defect^
        return Optional(Error("failed to construct _OrderRecord codec"))


def test_json_renderer_effect_schema_and_roundtrip() raises:
    var plan = MemoryPlan(2 * 1024 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var ctrl_reg = plan.partition(
        Partition[_CtrlSeg](256, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var pay_reg = plan.partition(
        Partition[_PaySeg](32, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    var ctrl_mem = ctrl_reg.select(RegionKey[_CtrlSeg]()).try_clone()
    var pay_mem = pay_reg.select(RegionKey[_PaySeg]()).try_clone()
    var pay_alloc = RegionAllocator(pay_mem)

    var parse_policy = default_web_parse_policy(4096, 8, 64, 32, 8)
    var schema_policy = default_web_schema_policy(parse_policy, 8, 256, 20, 64)
    var resources = RecordResources.ordinary(ctrl_mem, parse_policy)

    var suite_err: Optional[Error]
    try:
        suite_err = _build_and_run_order_json_issue_step(
            ctrl_mem,
            pay_mem,
            pay_alloc,
            parse_policy,
            schema_policy,
            resources^,
        )
    except issue:
        _ = issue^
        raise Error("failed to construct scalar JSON field codecs")
    if suite_err:
        raise suite_err.take()

    _ = pay_alloc^
    assert_equal(pay_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)
    _ = pay_mem^
    _ = ctrl_mem^
    _ = sealed^


# ---------------------------------------------------------------------------
# 3. `ProblemJsonRenderer` Pure Metadata & `Configurator` Wiring (0 Rust FFI Calls)
# ---------------------------------------------------------------------------


def test_problem_json_renderer_metadata_and_wiring() raises:
    comptime assert static_str_eq(
        ProblemJsonRenderer.RendererName, RENDERER_NAME_PROBLEM_JSON
    )
    comptime assert ProblemJsonRenderer.Value == HttpError
    comptime assert conforms_to(ProblemJsonRenderer, MerRenderer)

    var renderer = ProblemJsonRenderer()
    assert_equal(
        String(renderer.default_content_type()),
        String(PROBLEM_JSON_CONTENT_TYPE),
    )

    var http_err = (
        HttpError.unprocessable_entity(String("Invalid order payload"))
        .with_type_uri(StaticString("https://example.test/problems/validation"))
        .with_instance(String("/orders/42"))
        .with_validation_error(String("quantity"), String("must be positive"))
    )
    var problem = http_err.to_http_problem()
    assert_equal(problem.status, UInt16(422))
    assert_equal(problem.type_uri, "https://example.test/problems/validation")
    assert_equal(problem.title, "Unprocessable Entity")
    assert_true(problem.has_detail)
    assert_equal(problem.detail, "Invalid order payload")
    assert_true(problem.has_instance)
    assert_equal(problem.instance, "/orders/42")
    assert_true(http_err.has_validation_errors())

    comptime ProblemCfg = (
        Configurator()
        .add_route["orders", "/orders"]()
        .add_view[_DummyViewMarker, route="orders", renderer="problem_json"]()
        .commit()
    )
    comptime assert has_active_renderer[
        type_of(ProblemCfg).ActionsType, "problem_json"
    ]()


# ---------------------------------------------------------------------------
# 4. `HtmlRenderer` XSS Escaping + `WebHtmlContext` Nonce / Locale / CSRF Wiring
# ---------------------------------------------------------------------------


def test_html_renderer_xss_and_web_html_context() raises:
    var plan = MemoryPlan(1024 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var ctrl_reg = plan.partition(
        Partition[_CtrlSeg](64, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var pay_reg = plan.partition(
        Partition[_PaySeg](16, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    var ctrl_mem = ctrl_reg.select(RegionKey[_CtrlSeg]()).try_clone()
    var pay_mem = pay_reg.select(RegionKey[_PaySeg]()).try_clone()
    var pay_alloc = RegionAllocator(pay_mem)

    # 1. XSS text escaping + javascript: URL neutralization via `HtmlRenderer`.
    var h_inert = inert_html()
    var xss_node = h_inert.div(
        (h_inert.id(StringSpan("card")),),
        (
            h_inert.p(
                (), (h_inert.text(StringSpan('<script>alert("xss")</script>')),)
            ),
            h_inert.a(
                (h_inert.href(StringSpan("javascript:alert(1)")),),
                (h_inert.text(StringSpan("click")),),
            ),
        ),
    )
    var html_renderer = HtmlRenderer[type_of(xss_node)]()
    comptime assert static_str_eq(
        type_of(html_renderer).RendererName, RENDERER_NAME_HTML
    )
    comptime assert conforms_to(type_of(html_renderer), MerRenderer)
    assert_equal(
        String(html_renderer.default_content_type()), String(MER_CT_TEXT_HTML)
    )

    var xss_resp = render(
        html_renderer, xss_node, MerRenderGlobals(), pay_alloc, 1024
    )
    assert_equal(xss_resp.status_code, UInt16(200))
    assert_equal(xss_resp.content_type, String(MER_CT_TEXT_HTML))
    assert_equal(
        _response_bytes_str(xss_resp),
        (
            '<div id="card"><p>&lt;script&gt;alert(&quot;xss&quot;)&lt;/script&gt;</p><a'
            ' href="">click</a></div>'
        ),
    )
    _ = xss_resp^
    assert_equal(pay_mem.usage().active, 0)

    # 2. Overflow refusal allocates zero payload slots.
    var saw_html_overflow = False
    try:
        var too_small = render(
            html_renderer, xss_node, MerRenderGlobals(), pay_alloc, 8
        )
        _ = too_small^
    except err:
        saw_html_overflow = err.is_memory()
    assert_true(saw_html_overflow)
    assert_equal(pay_mem.usage().active, 0)

    # 3. `build_web_html_context` + `html_builder_for_request` auto-wires nonce, locale, CSRF.
    var req = MerRequest.dummy(
        String("GET"), String("/dashboard"), ctrl_mem, pay_alloc
    )
    req.set_dummy_nonce(String("nonce-abc123"))
    req.locale_name = String("fr-CA")

    var subs = MerSubscriberRegistry()
    subs.add_before_render(_inject_html_csrf_global)
    var ev = MerRenderContext.from_request(
        req, String("html"), 2048
    ).to_before_render_event()
    subs.notify_before_render(ev)

    var web_ctx = build_web_html_context(req, ev.globals)
    assert_equal(web_ctx.nonce, "nonce-abc123")
    assert_equal(web_ctx.locale, "fr-CA")
    assert_equal(web_ctx.csrf_token, "csrf-from-before-render")

    var hb = html_builder_for_request(web_ctx, StaticString("_csrf"))
    var page_node = hb.document(
        (hb.locale_attr(),),
        (
            hb.head(
                (),
                (hb.script_inline((), StringSpan("window.__ready=1;")),),
            ),
            hb.body(
                (),
                (
                    hb.form(
                        (hb.method(StringSpan("post")),),
                        (hb.csrf_hidden_input(),),
                    ),
                ),
            ),
        ),
    )
    var page_resp = render_html_response(
        page_node, req.payload_allocator(), 2048
    )
    assert_equal(
        _response_bytes_str(page_resp),
        (
            '<!DOCTYPE html><html lang="fr-CA"><head>'
            '<script nonce="nonce-abc123">window.__ready=1;</script></head>'
            '<body><form method="post">'
            '<input type="hidden" name="_csrf" value="csrf-from-before-render">'
            "</form></body></html>"
        ),
    )
    _ = page_resp^

    # 4. Direct `render_localized_nonced_response` delegation to `effect_server_web`.
    var loc_resp = render_localized_nonced_response(
        req,
        StringSpan("Bonjour"),
        StringSpan("Tableau"),
        StringSpan("Contenu <ok>"),
        StringSpan("console.log(1);"),
        2048,
    )
    assert_equal(loc_resp.status_code, UInt16(200))
    assert_equal(loc_resp.content_type, String(MER_CT_TEXT_HTML))
    var loc_html = _response_bytes_str(loc_resp)
    assert_equal(
        loc_html,
        (
            '<!DOCTYPE html><html lang="fr-CA"><head><meta charset="utf-8">'
            '<title>Bonjour</title><script nonce="nonce-abc123">'
            'console.log(1);</script></head><body><main id="app">'
            "<h1>Tableau</h1><p>Contenu &lt;ok&gt;</p></main></body></html>"
        ),
    )
    _ = loc_resp^

    # 5. Borrowed spans builder helper.
    var hb_spans = html_builder_from_spans(
        StringSpan("n-99"), StringSpan("en-US")
    )
    var span_node = hb_spans.script_inline((), StringSpan("1+1"))
    var span_resp = render_html_response(span_node, pay_alloc, 256)
    assert_equal(
        _response_bytes_str(span_resp), '<script nonce="n-99">1+1</script>'
    )
    _ = span_resp^

    _ = req^
    _ = pay_alloc^
    assert_equal(pay_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)
    _ = pay_mem^
    _ = ctrl_mem^
    _ = sealed^


# ---------------------------------------------------------------------------
# 5. `SuspenseRenderer` & `HtmlStreamRenderer` Split + WHATWG DSD Slot Tests
# ---------------------------------------------------------------------------


def test_suspense_renderer_split_and_dsd_slots() raises:
    var plan = MemoryPlan(512 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var pay_reg = plan.partition(
        Partition[_PaySeg](16, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    var pay_mem = pay_reg.select(RegionKey[_PaySeg]()).try_clone()
    var pay_alloc = RegionAllocator(pay_mem)

    var h = inert_html()
    var full_page = h.document(
        (h.lang(StringSpan("en-US")),),
        (
            h.head((), (h.title((), (h.text(StringSpan("Mer Suspense")),)),)),
            h.body(
                (),
                (
                    h.main_el(
                        (h.id(StringSpan("host")),),
                        (
                            make_dsd_shadow_slot(
                                StaticString("orders"),
                                h.p((), (h.text(StringSpan("Loading...")),)),
                            ),
                            h.stream_outlet(),
                        ),
                    ),
                    h.footer((), (h.text(StringSpan("Done")),)),
                ),
            ),
        ),
    )

    var susp_renderer = SuspenseRenderer[type_of(full_page)]()
    comptime StreamRend = HtmlStreamRenderer[type_of(full_page)]
    comptime assert static_str_eq(
        type_of(susp_renderer).RendererName, RENDERER_NAME_SUSPENSE
    )
    comptime assert static_str_eq(
        StreamRend.RendererName, RENDERER_NAME_HTML_STREAM
    )
    comptime assert conforms_to(type_of(susp_renderer), MerRenderer)
    comptime assert conforms_to(StreamRend, MerRenderer)

    # Split ONE complete tree around `StreamOutletNode` (ZERO `"</body></html>"` hacks!).
    var split = susp_renderer.prepare_split(full_page, pay_alloc, 1024, 1024)
    assert_equal(
        split.prefix_string(),
        (
            '<!DOCTYPE html><html lang="en-US"><head><title>Mer'
            ' Suspense</title></head><body><main id="host"><template'
            ' shadowrootmode="open"><slot'
            ' name="orders"><p>Loading...</p></slot></template>'
        ),
    )
    assert_equal(
        split.suffix_string(), "</main><footer>Done</footer></body></html>"
    )
    assert_equal(split.total_len(), split.prefix_len() + split.suffix_len())

    # Transfer split allocations zero-copy into `(AsgiBytes, AsgiBytes)`.
    var p_bytes, s_bytes = split^.into_asgi_bytes(pay_alloc)
    assert_true(
        p_bytes.equals_static(
            '<!DOCTYPE html><html lang="en-US"><head><title>Mer'
            ' Suspense</title></head><body><main id="host"><template'
            ' shadowrootmode="open"><slot'
            ' name="orders"><p>Loading...</p></slot></template>'
        )
    )
    assert_true(
        s_bytes.equals_static("</main><footer>Done</footer></body></html>")
    )
    _ = p_bytes^
    _ = s_bytes^
    assert_equal(pay_mem.usage().active, 0)

    # DSD slot projection chunk (`<div slot="orders">...</div>` & `<section slot="orders">`).
    var slot_content = h.p((), (h.text(StringSpan("Order #42")),))
    var div_chunk = SuspenseRenderer[type_of(full_page)].render_dsd_slot_chunk(
        StaticString("orders"), slot_content, pay_alloc, 512
    )
    assert_equal(
        div_chunk.to_utf8_string(), '<div slot="orders"><p>Order #42</p></div>'
    )
    _ = div_chunk^

    var sec_chunk = render_dsd_slot_chunk[
        type_of(slot_content), StaticString("section")
    ](StaticString("orders"), slot_content, pay_alloc, 512)
    assert_equal(
        sec_chunk.to_utf8_string(),
        '<section slot="orders"><p>Order #42</p></section>',
    )
    _ = sec_chunk^

    # Closed shadow-root DSD template helper.
    var closed_fallback = h.span((), (h.text(StringSpan("Pending")),))
    var closed_chunk = render_dsd_shadow_root_chunk[
        type_of(closed_fallback), SHADOW_ROOT_CLOSED
    ](
        StaticString("secret"),
        closed_fallback^,
        pay_alloc,
        512,
    )
    assert_equal(
        closed_chunk.to_utf8_string(),
        (
            '<template shadowrootmode="closed"><slot'
            ' name="secret"><span>Pending</span></slot></template>'
        ),
    )
    _ = closed_chunk^
    assert_equal(pay_mem.usage().active, 0)

    # Missing outlet (0) and duplicate outlet (2) reject cleanly with 0 leaked slots.
    var no_outlet = h.div((), (h.text(StringSpan("plain")),))
    var saw_missing = False
    try:
        var bad_split = prepare_split_document(no_outlet, pay_alloc, 256, 256)
        _ = bad_split^
    except err:
        saw_missing = err.is_renderer()
    assert_true(saw_missing)

    var dup_outlet = h.div((), (h.stream_outlet(), h.stream_outlet()))
    var saw_dup = False
    try:
        var bad_split2 = prepare_split_document(dup_outlet, pay_alloc, 256, 256)
        _ = bad_split2^
    except err:
        saw_dup = err.is_renderer()
    assert_true(saw_dup)
    assert_equal(pay_mem.usage().active, 0)

    _ = pay_alloc^
    _ = pay_mem^
    _ = sealed^


# ---------------------------------------------------------------------------
# 6. `DatastarSseRenderer` & `DatastarSignalsSseRenderer` Framing & Policy Tests
# ---------------------------------------------------------------------------


def _verify_datastar_signals_codec_suite[
    C: ValidatingCodec & JsonWritingCodec
](
    var codec: C,
    ctrl_mem: PreparedMemory,
    pay_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
) raises:
    comptime assert C.A == _OrderRecord, "expected _OrderRecord codec"
    comptime assert C.Encoded == JsonValue, "expected JsonValue codec"

    var order = _OrderRecord(
        SchemaString.from_text(StringSpan("cortado"), ctrl_mem),
        Int64(2),
        False,
    )
    var order_as_a = rebind_var[C.A](order^)
    var writer_policy = default_web_writer_policy(512, 8)
    var sig_patch = DatastarSignalsPatch.from_schema(
        codec,
        order_as_a,
        ctrl_mem,
        writer_policy,
        only_if_missing=True,
        event_id=String("sig-1"),
    )
    var sig_renderer = DatastarSignalsSseRenderer(
        policy=Optional(SsePolicy(1024, 128))
    )
    comptime assert static_str_eq(
        DatastarSignalsSseRenderer.RendererName, RENDERER_NAME_DATASTAR_SSE
    )
    comptime assert conforms_to(DatastarSignalsSseRenderer, MerRenderer)

    var sig_resp = render(
        sig_renderer, sig_patch, MerRenderGlobals(), pay_alloc, 1024
    )
    assert_equal(sig_resp.status_code, UInt16(200))
    assert_equal(sig_resp.content_type, String(SSE_CONTENT_TYPE))
    assert_equal(sig_resp.cache_control, "no-cache")
    assert_equal(
        _response_bytes_str(sig_resp),
        (
            "event: datastar-patch-signals\n"
            "id: sig-1\n"
            "data: onlyIfMissing true\n"
            'data: signals {"paid":false,"quantity":2,"item":"cortado"}\n\n'
        ),
    )
    _ = sig_resp^

    # Direct `render_datastar_patch_signals_schema` helper.
    var direct_sig = render_datastar_patch_signals_schema(
        codec,
        order_as_a,
        ctrl_mem,
        pay_alloc,
        writer_policy,
        1024,
        only_if_missing=False,
    )
    assert_equal(
        direct_sig.to_utf8_string(),
        (
            "event: datastar-patch-signals\n"
            'data: signals {"paid":false,"quantity":2,"item":"cortado"}\n\n'
        ),
    )
    _ = direct_sig^
    assert_equal(pay_mem.usage().active, 0)

    # 3. `SsePolicy.frame_bytes` exceeded rejects with ValueTooLarge and 0 leaked slots.
    var tight_renderer = DatastarSignalsSseRenderer(
        policy=Optional(SsePolicy(16, 64))
    )
    var saw_policy_limit = False
    try:
        var too_big = render(
            tight_renderer, sig_patch, MerRenderGlobals(), pay_alloc, 1024
        )
        _ = too_big^
    except err:
        if case .some(mem_err) = err.memory_error():
            saw_policy_limit = (
                mem_err.code == MemoryError.ValueTooLarge
                and mem_err.available == 16
            )
    assert_true(saw_policy_limit)
    assert_equal(pay_mem.usage().active, 0)

    # 4. Invalid `SsePolicy` (`frame_bytes <= 0`) rejects with AsgiError.Config.
    var bad_pol_renderer = DatastarSignalsSseRenderer(
        policy=Optional(SsePolicy(0, 64))
    )
    var saw_bad_pol = False
    try:
        var bad_resp = render(
            bad_pol_renderer, sig_patch, MerRenderGlobals(), pay_alloc, 1024
        )
        _ = bad_resp^
    except err:
        saw_bad_pol = err.is_asgi()
    assert_true(saw_bad_pol)
    assert_equal(pay_mem.usage().active, 0)

    _ = order_as_a^
    _ = codec^


def _build_and_run_datastar_signals_defect_step[
    CItem: ReusablePureCodec
    & HasSchemaAst
    & ValidatingCodec
    & JsonWritingCodec,
    CQty: ReusablePureCodec & HasSchemaAst & ValidatingCodec & JsonWritingCodec,
    CPaid: ReusablePureCodec
    & HasSchemaAst
    & ValidatingCodec
    & JsonWritingCodec,
](
    var item_codec: CItem,
    var qty_codec: CQty,
    var paid_codec: CPaid,
    ctrl_mem: PreparedMemory,
    pay_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
    parse_policy: ParsePolicy,
    var resources: RecordResources,
) raises Defect -> Optional[Error]:
    var codec = (
        RecordSchemaBuilder[_OrderRecord]
        .new("order_signal", ctrl_mem)
        .field(item_codec^)
        .field(qty_codec^)
        .field(paid_codec^)
        .finish(_construct_order, parse_policy, resources^)
    )
    try:
        _verify_datastar_signals_codec_suite(
            codec^, ctrl_mem, pay_mem, pay_alloc
        )
        return None
    except err:
        return Optional(err^)


def _build_and_run_datastar_signals_issue_step(
    ctrl_mem: PreparedMemory,
    pay_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
    parse_policy: ParsePolicy,
    var resources: RecordResources,
) raises SchemaIssue -> Optional[Error]:
    var item_codec = json_owned_string(ctrl_mem)
    var qty_codec = json_i64(ctrl_mem)
    var paid_codec = json_bool(ctrl_mem)
    try:
        return _build_and_run_datastar_signals_defect_step(
            item_codec^,
            qty_codec^,
            paid_codec^,
            ctrl_mem,
            pay_mem,
            pay_alloc,
            parse_policy,
            resources^,
        )
    except defect:
        _ = defect^
        return Optional(Error("failed to construct order_signal codec"))


def test_datastar_sse_renderer_framing_and_policy() raises:
    var plan = MemoryPlan(2 * 1024 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var ctrl_reg = plan.partition(
        Partition[_CtrlSeg](256, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var pay_reg = plan.partition(
        Partition[_PaySeg](32, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    var ctrl_mem = ctrl_reg.select(RegionKey[_CtrlSeg]()).try_clone()
    var pay_mem = pay_reg.select(RegionKey[_PaySeg]()).try_clone()
    var pay_alloc = RegionAllocator(pay_mem)

    # 1. `DatastarSseRenderer` elements patch (including multi-line HTML element prefixing).
    var h = inert_html()
    var frag = h.div(
        (h.id(StringSpan("feed")),),
        (h.text(StringSpan("line1\nline2")),),
    )
    var elem_renderer = DatastarSseRenderer[type_of(frag)](
        policy=Optional(SsePolicy(1024, 128))
    )
    comptime assert static_str_eq(
        type_of(elem_renderer).RendererName, RENDERER_NAME_DATASTAR_SSE
    )
    comptime assert conforms_to(type_of(elem_renderer), MerRenderer)
    assert_equal(
        String(elem_renderer.default_content_type()), String(SSE_CONTENT_TYPE)
    )

    var patch = DatastarElementsPatch[type_of(frag)].from_static(
        frag^,
        selector=StaticString("#orders"),
        mode=DATASTAR_MODE_INNER,
        event_id=StaticString("evt-7"),
    )
    var elem_resp = render(
        elem_renderer, patch, MerRenderGlobals(), pay_alloc, 1024
    )
    assert_equal(elem_resp.status_code, UInt16(200))
    assert_equal(elem_resp.content_type, String(SSE_CONTENT_TYPE))
    assert_equal(elem_resp.cache_control, "no-cache")
    assert_equal(
        _response_bytes_str(elem_resp),
        (
            "event: datastar-patch-elements\n"
            "id: evt-7\n"
            "data: selector #orders\n"
            "data: mode inner\n"
            'data: elements <div id="feed">line1\n'
            "data: elements line2</div>\n\n"
        ),
    )
    _ = elem_resp^
    assert_equal(pay_mem.usage().active, 0)

    # 2. Schema-backed `DatastarSignalsSseRenderer` (zero hand-concatenated JSON!).
    var parse_policy = default_web_parse_policy(4096, 8, 64, 32, 8)
    var resources = RecordResources.ordinary(ctrl_mem, parse_policy)
    var sig_err: Optional[Error]
    try:
        sig_err = _build_and_run_datastar_signals_issue_step(
            ctrl_mem, pay_mem, pay_alloc, parse_policy, resources^
        )
    except issue:
        _ = issue^
        raise Error("failed to build scalar field codecs for Datastar signals")
    if sig_err:
        raise sig_err.take()

    _ = pay_alloc^
    assert_equal(pay_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)
    _ = pay_mem^
    _ = ctrl_mem^
    _ = sealed^


# ---------------------------------------------------------------------------
# 7. Custom `CsvRenderer`, `BeforeRender`, `override_renderer`, `MerResponseDraft`
#    Merge & `render_to_response_effect`
# ---------------------------------------------------------------------------


def test_before_render_override_renderer_draft_merge_and_custom_csv() raises:
    comptime CsvCfg = (
        Configurator()
        .add_renderer["csv", _CsvRenderer]()
        .override_renderer["string", "csv"]()
        .add_route["report", "/report"]()
        .add_view[_DummyViewMarker, route="report", renderer="csv"]()
        .add_subscriber[EVENT_BEFORE_RENDER, _inject_csv_globals]()
        .commit()
    )
    comptime assert has_active_renderer[type_of(CsvCfg).ActionsType, "csv"]()
    comptime assert static_str_eq(
        resolve_effective_renderer_name[
            type_of(CsvCfg).ActionsType, "string"
        ](),
        StaticString("csv"),
    )

    var plan = MemoryPlan(1024 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var ctrl_reg = plan.partition(
        Partition[_CtrlSeg](128, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var pay_reg = plan.partition(
        Partition[_PaySeg](16, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    var ctrl_mem = ctrl_reg.select(RegionKey[_CtrlSeg]()).try_clone()
    var pay_mem = pay_reg.select(RegionKey[_PaySeg]()).try_clone()
    var pay_alloc = RegionAllocator(pay_mem)

    var req = MerRequest.dummy(
        String("GET"), String("/report"), ctrl_mem, pay_alloc
    )
    req.set_matched_route(UInt32(1), String("report"))
    req.view_name = String("export")

    # 1. Compile-time `override_renderer["string", "csv"]` takes effect when `req.override_renderer` is empty.
    assert_equal(
        String(effective_renderer_name[type_of(CsvCfg), "string"](req)),
        "csv",
    )
    assert_equal(
        effective_renderer_name_string[type_of(CsvCfg), "string"](req),
        "csv",
    )
    assert_equal(active_renderer_name[_CsvRenderer](req), "csv")

    # 2. Runtime `req.override_renderer` takes precedence over compile-time config override!
    req.set_override_renderer(String("json"))
    assert_equal(
        String(effective_renderer_name[type_of(CsvCfg), "string"](req)),
        "json",
    )
    assert_equal(active_renderer_name[_CsvRenderer](req), "json")

    # Also test custom registered renderer name via `req.override_renderer`.
    req.set_override_renderer(String("csv"))
    assert_equal(
        String(effective_renderer_name[type_of(CsvCfg), "html"](req)),
        "csv",
    )

    # Clear runtime override back to empty for config-driven test below.
    req.set_override_renderer(String(""))

    # 3. Stage `req.response` (`MerResponseDraft`: status, headers, cookie, cache headers).
    req.response.set_status(UInt16(201))
    req.response.set_header(String("X-Request-Id"), String("req-99"))
    req.response.set_cookie(MerCookie.create(String("sid"), String("abc123")))
    req.response.set_cache_control(String("private, max-age=60"))
    req.response.set_etag(String('"v1"'))
    req.response.set_vary(String("Accept"))

    var subs = MerSubscriberRegistry()
    subs.add_before_render(_inject_csv_globals)

    var row = _CsvRow(String("latte"), String("4"), String("ok"))
    var csv_renderer = _CsvRenderer()

    # 4. Imperative `render_to_response` fires `BeforeRender`, renders via custom `_CsvRenderer`,
    #    and merges `req.response` draft cleanly!
    var resp = render_to_response(
        csv_renderer,
        row,
        req,
        subs,
        512,
        context_kind=String("ReportResource"),
    )
    assert_equal(resp.status_code, UInt16(201))
    assert_equal(resp.content_type, "text/csv; charset=utf-8")
    assert_equal(_response_bytes_str(resp), "REPORT;latte;4;ok")
    if case .some(seen_rend) = resp.header(StaticString("X-Seen-Renderer")):
        assert_equal(seen_rend, "csv")
    else:
        assert_true(False)
    if case .some(seen_route) = resp.header(StaticString("X-Seen-Route")):
        assert_equal(seen_route, "report")
    else:
        assert_true(False)
    if case .some(req_id) = resp.header(StaticString("X-Request-Id")):
        assert_equal(req_id, "req-99")
    else:
        assert_true(False)
    assert_equal(len(resp.cookies), 1)
    assert_equal(resp.cookies[0].name(), "sid")
    assert_equal(resp.cache_control, "private, max-age=60")
    assert_equal(resp.etag, '"v1"')
    assert_equal(resp.vary, "Accept")
    _ = resp^
    assert_equal(pay_mem.usage().active, 0)

    # 4b. Verify `req.override_renderer` propagates into `BeforeRenderEvent.renderer_name` inside `render_to_response`.
    req.set_override_renderer(String("csv_override"))
    var ov_resp = render_to_response(
        csv_renderer,
        row,
        req,
        subs,
        512,
        context_kind=String("ReportResource"),
    )
    if case .some(ov_rend) = ov_resp.header(StaticString("X-Seen-Renderer")):
        assert_equal(ov_rend, "csv_override")
    else:
        assert_true(False)
    _ = ov_resp^
    req.set_override_renderer(String(""))
    assert_equal(pay_mem.usage().active, 0)

    # 5. Config-aware `render_to_response_for_config` fires configured `BeforeRender` subscriber
    #    both via runtime `subs` and directly via comptime `Configurator.add_subscriber`.
    var cfg_resp = render_to_response_for_config[type_of(CsvCfg), "string"](
        csv_renderer, row, req, subs, 512, context_kind=String("ReportResource")
    )
    assert_equal(_response_bytes_str(cfg_resp), "REPORT;latte;4;ok")
    assert_equal(cfg_resp.status_code, UInt16(201))
    _ = cfg_resp^
    assert_equal(pay_mem.usage().active, 0)

    var empty_subs = MerSubscriberRegistry()
    var comptime_cfg_resp = render_to_response_for_config[
        type_of(CsvCfg), "string"
    ](
        csv_renderer,
        row,
        req,
        empty_subs,
        512,
        context_kind=String("ReportResource"),
    )
    assert_equal(_response_bytes_str(comptime_cfg_resp), "REPORT;latte;4;ok")
    assert_equal(comptime_cfg_resp.status_code, UInt16(201))
    if case .some(ct_rend) = comptime_cfg_resp.header(
        StaticString("X-Seen-Renderer")
    ):
        assert_equal(ct_rend, "csv")
    else:
        assert_true(False)
    if case .some(ct_route) = comptime_cfg_resp.header(
        StaticString("X-Seen-Route")
    ):
        assert_equal(ct_route, "report")
    else:
        assert_true(False)
    _ = comptime_cfg_resp^
    assert_equal(pay_mem.usage().active, 0)

    # 6. `render_to_response_effect` runs cleanly inside consumer `R` memory with 0 leaks.
    var eff = render_to_response_effect[_CsvRenderer, NoneType, _TestEnv](
        csv_renderer,
        row,
        req,
        subs,
        512,
        context_kind=String("ReportResource"),
    )
    var env = _TestEnv(ctrl_mem.try_clone())
    var outcome = eff.run(env, _TestMerPolicy())
    assert_true(outcome.is_success())
    var eff_resp = outcome^.take()
    assert_equal(eff_resp.status_code, UInt16(201))
    assert_equal(_response_bytes_str(eff_resp), "REPORT;latte;4;ok")
    if case .some(eff_req_id) = eff_resp.header(StaticString("X-Request-Id")):
        assert_equal(eff_req_id, "req-99")
    else:
        assert_true(False)
    _ = eff_resp^
    _ = eff^
    _ = env^
    _ = req^
    _ = pay_alloc^
    assert_equal(pay_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)
    _ = pay_mem^
    _ = ctrl_mem^
    _ = sealed^


def main() raises:
    test_string_renderer_and_zero_leak()
    test_json_renderer_effect_schema_and_roundtrip()
    test_problem_json_renderer_metadata_and_wiring()
    test_html_renderer_xss_and_web_html_context()
    test_suspense_renderer_split_and_dsd_slots()
    test_datastar_sse_renderer_framing_and_policy()
    test_before_render_override_renderer_draft_merge_and_custom_csv()
    print("PASS: test_mer_renderers (7/7 suites, 0 leaked bytes)")
