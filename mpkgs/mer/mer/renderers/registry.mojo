"""Pluggable Pyramid-style renderer registry (`MerRenderer`), render context (`MerRenderContext`),
`BeforeRender` globals dispatch, `req.override_renderer` resolution, and imperative/effectful
rendering helpers (`render`, `render_to_response`, `render_to_response_effect`) for `@mpkgs/mer`.

Zero reinvented template/JSON engines, zero magic numbers, zero silent clamps, and zero
out-of-`R` allocations: every renderer draws payload storage strictly from the consumer's
`RegionAllocator` inside `R` and merges staged `req.response` (`MerResponseDraft`) metadata
deterministically.
"""

from effect import Effect, HasMemory, MemoryError, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from effect_html import HtmlError
from ..config import (
    ACTION_RENDERER,
    MerActionSpec,
    MerConfigSpec,
    resolve_conflicts,
    resolve_effective_renderer_name,
)
from ..events import (
    BeforeRenderEvent,
    EVENT_BEFORE_RENDER,
    MerRenderGlobals,
    MerSubscriberRegistry,
    notify_before_render_if_configured,
    notify_configured_before_render,
)
from ..http import (
    MER_ERR_CONFIG,
    MER_ERR_CSRF,
    MER_ERR_FORBIDDEN,
    MER_ERR_NOT_FOUND,
    MER_ERR_TRAVERSAL,
    MerError,
    MerRequest,
    MerResponse,
)


# ---------------------------------------------------------------------------
# Internal Exact-Byte Matching & Error-Lifting Helpers
# ---------------------------------------------------------------------------


def _bytes_eq_static(
    raw: Span[mut=False, UInt8, _], expected: StaticString
) -> Bool:
    var exp = expected.as_bytes()
    if len(raw) != len(exp):
        return False
    for i in range(len(exp)):
        if raw[i] != exp[i]:
            return False
    return True


def _match_builtin_renderer_static(name: String) -> Optional[StaticString]:
    """Match a runtime renderer name string to its built-in `StaticString` without pointer casts.
    """
    var raw = name.as_bytes()
    if _bytes_eq_static(raw, StaticString("string")):
        return StaticString("string")
    if _bytes_eq_static(raw, StaticString("json")):
        return StaticString("json")
    if _bytes_eq_static(raw, StaticString("problem_json")):
        return StaticString("problem_json")
    if _bytes_eq_static(raw, StaticString("html")):
        return StaticString("html")
    if _bytes_eq_static(raw, StaticString("html_stream")):
        return StaticString("html_stream")
    if _bytes_eq_static(raw, StaticString("suspense")):
        return StaticString("suspense")
    if _bytes_eq_static(raw, StaticString("datastar_sse")):
        return StaticString("datastar_sse")
    return None


def lift_renderer_error[
    E: Movable & Deinitable
](var err: MerError[NoneType]) -> MerError[E]:
    """Losslessly lift a renderer `MerError[NoneType]` into a view's `MerError[E]` channel.
    """
    if err.is_http():
        var opt_http = err^.take_http_error()
        if opt_http:
            return MerError[E].http(opt_http.take())
        return MerError[E].renderer_failed(String("missing HttpError payload"))
    if err.is_asgi():
        if case .some(asgi_err) = err.asgi_error():
            return MerError[E].from_asgi(asgi_err)
    if err.is_memory():
        if case .some(mem_err) = err.memory_error():
            return MerError[E].from_memory(mem_err)
    if err.is_budget():
        if case .some(bud_err) = err.budget_error():
            return MerError[E].from_budget(bud_err)
    if err.is_web():
        if case .some(web_err) = err.web_error():
            return MerError[E].from_web(web_err)
    if err.is_sql():
        if case .some(sql_err) = err.sql_error():
            return MerError[E].from_sql(sql_err)
    if err.is_identity():
        if case .some(id_err) = err.identity_error():
            return MerError[E].from_identity(id_err)
    var kind = err.kind()
    var detail = err.detail_message()
    if kind == MER_ERR_CONFIG:
        return MerError[E].config(detail)
    if kind == MER_ERR_CSRF:
        return MerError[E].csrf_rejected(detail)
    if kind == MER_ERR_FORBIDDEN:
        return MerError[E].forbidden(detail)
    if kind == MER_ERR_NOT_FOUND:
        return MerError[E].not_found(detail)
    if kind == MER_ERR_TRAVERSAL:
        return MerError[E].traversal_failed(detail)
    return MerError[E].renderer_failed(detail)


def map_html_error_to_mer[
    E: Movable & Deinitable = NoneType
](var err: HtmlError) -> MerError[E]:
    """Map an `effect_html.HtmlError` into a typed `MerError[E]` preserving memory refusals.
    """
    if err.is_memory():
        if case .some(mem_err) = err.memory_error():
            return MerError[E].from_memory(mem_err)
        return MerError[E].from_memory(MemoryError(MemoryError.InvalidLayout))
    return MerError[E].renderer_failed(String(err))


# ---------------------------------------------------------------------------
# 1. Pluggable Renderer Trait (`MerRenderer`)
# ---------------------------------------------------------------------------


trait MerRenderer(Movable & Deinitable):
    """Typed Pyramid-style renderer contract for `@mpkgs/mer`.

    Both built-in renderers (`StringRenderer`, `JsonRenderer`, `ProblemJsonRenderer`,
    `HtmlRenderer`, `SuspenseRenderer`, `DatastarSseRenderer`) and consumer-defined custom
    renderers (registered via `MerConfig.add_renderer[name, CustomRenderer]()`) conform to
    this trait with zero vtables and consumer-bounded `RegionAllocator` output.
    """

    comptime RendererName: StaticString
    comptime Value: Movable & Deinitable

    def default_content_type(self) -> StaticString:
        ...

    def render(
        self,
        value: Self.Value,
        globals: MerRenderGlobals,
        alloc: RegionAllocator,
        max_bytes: Int,
    ) raises MerError[NoneType] -> MerResponse:
        ...


# ---------------------------------------------------------------------------
# 2. Render Context (`MerRenderContext`)
# ---------------------------------------------------------------------------


struct MerRenderContext(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Metadata describing a single renderer invocation (mirrors Pyramid renderer system dict).
    """

    var renderer_name: String
    var view_name: String
    var context_kind: String
    var route_name: String
    var max_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        renderer_name: String,
        view_name: String = String(""),
        context_kind: String = String(""),
        route_name: String = String(""),
        max_bytes: Int = 0,
    ):
        self.renderer_name = renderer_name.copy()
        self.view_name = view_name.copy()
        self.context_kind = context_kind.copy()
        self.route_name = route_name.copy()
        self.max_bytes = max_bytes

    def __init__(out self, *, copy: Self):
        self.renderer_name = copy.renderer_name.copy()
        self.view_name = copy.view_name.copy()
        self.context_kind = copy.context_kind.copy()
        self.route_name = copy.route_name.copy()
        self.max_bytes = copy.max_bytes

    @staticmethod
    def from_request(
        req: MerRequest,
        renderer_name: String,
        max_bytes: Int,
        context_kind: String = String(""),
    ) -> Self:
        """Build a `MerRenderContext` from request routing/traversal metadata and explicit `max_bytes`.
        """
        return Self(
            renderer_name=renderer_name,
            view_name=req.view_name,
            context_kind=context_kind,
            route_name=req.matched_route_name(),
            max_bytes=max_bytes,
        )

    def to_before_render_event(
        self, globals: MerRenderGlobals = MerRenderGlobals()
    ) -> BeforeRenderEvent:
        """Construct a mutable `BeforeRenderEvent` carrying this context and `globals`.
        """
        return BeforeRenderEvent(
            renderer_name=self.renderer_name,
            view_name=self.view_name,
            context_kind=self.context_kind,
            route_name=self.route_name,
            globals=globals,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.renderer_name == other.renderer_name
            and self.view_name == other.view_name
            and self.context_kind == other.context_kind
            and self.route_name == other.route_name
            and self.max_bytes == other.max_bytes
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerRenderContext(renderer_name=",
            self.renderer_name,
            ", view_name=",
            self.view_name,
            ", context_kind=",
            self.context_kind,
            ", route_name=",
            self.route_name,
            ", max_bytes=",
            self.max_bytes,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 3. Renderer Name & Override Resolution
# ---------------------------------------------------------------------------


def active_renderer_name[
    Rend: MerRenderer
](req: MerRequest) -> String:
    """Resolve the active renderer name string, honoring `req.override_renderer` over `Rend.RendererName`.
    """
    if req.override_renderer.byte_length() > 0:
        return req.override_renderer.copy()
    return String(Rend.RendererName)


def effective_renderer_name[
    Cfg: MerConfigSpec,
    ConfiguredName: StaticString,
](req: MerRequest) -> StaticString:
    """Resolve the active `StaticString` renderer name for `req` against committed `Cfg`.

    Checks `req.override_renderer` first (matching active custom `ACTION_RENDERER` entries
    registered in `Cfg` or built-in renderer names with zero dangling pointer casts), and
    otherwise returns `resolve_effective_renderer_name[Cfg.ActionsType, ConfiguredName]()`.
    """
    if req.override_renderer.byte_length() > 0:
        var req_bytes = req.override_renderer.as_bytes()
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime resolved = resolve_conflicts[Cfg.ActionsType]()
        comptime for i in range(len(flat)):
            comptime if flat[i].Kind == ACTION_RENDERER:
                comptime if resolved.is_active(i):
                    if _bytes_eq_static(req_bytes, flat[i].Name):
                        return flat[i].Name
        if case .some(builtin_name) = _match_builtin_renderer_static(
            req.override_renderer
        ):
            return builtin_name
    return resolve_effective_renderer_name[Cfg.ActionsType, ConfiguredName]()


def effective_renderer_name_string[
    Cfg: MerConfigSpec,
    ConfiguredName: StaticString,
](req: MerRequest) -> String:
    """Resolve the active renderer name as an owned `String` (respecting any `req.override_renderer`).
    """
    if req.override_renderer.byte_length() > 0:
        return req.override_renderer.copy()
    return String(
        resolve_effective_renderer_name[Cfg.ActionsType, ConfiguredName]()
    )


# ---------------------------------------------------------------------------
# 4. Imperative & Effectful Pyramid Rendering Functions
# ---------------------------------------------------------------------------


def render[
    Rend: MerRenderer
](
    renderer: Rend,
    value: Rend.Value,
    globals: MerRenderGlobals,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises MerError[NoneType] -> MerResponse:
    """Imperatively render `value` with explicit `globals`, consumer `alloc`, and `max_bytes`.

    Mirrors `pyramid.renderers.render` with strict regional-memory bounding and zero silent clamps.
    """
    if max_bytes <= 0:
        raise MerError[NoneType].config(
            String("renderer max_bytes must be strictly positive")
        )
    return renderer.render(value, globals, alloc, max_bytes)


def render_to_response[
    Rend: MerRenderer,
](
    renderer: Rend,
    value: Rend.Value,
    mut req: MerRequest,
    subscribers: MerSubscriberRegistry,
    max_bytes: Int,
    context_kind: String = String(""),
) raises MerError[NoneType] -> MerResponse:
    """Imperatively render `value` into a `MerResponse` following full Pyramid semantics.

    1. Validates `max_bytes > 0` (zero silent clamps).
    2. Resolves the active renderer name respecting `req.override_renderer`.
    3. Emits `BeforeRenderEvent` carrying mutable `MerRenderGlobals` to `subscribers`.
    4. Renders `value` into `req.payload_allocator()` under `max_bytes`.
    5. Merges staged `req.response` (`MerResponseDraft` headers, cookies, status, cache fields).
    """
    if max_bytes <= 0:
        raise MerError[NoneType].config(
            String("render_to_response max_bytes must be strictly positive")
        )
    var active_name = active_renderer_name[Rend](req)
    var ctx = MerRenderContext.from_request(
        req, active_name, max_bytes, context_kind
    )
    var ev = ctx.to_before_render_event()
    subscribers.notify_before_render(ev)
    var resp = renderer.render(
        value, ev.globals, req.payload_allocator(), max_bytes
    )
    return resp^.merge_draft(req.response)


def render_to_response_for_config[
    Cfg: MerConfigSpec,
    ConfiguredName: StaticString,
    Rend: MerRenderer,
](
    renderer: Rend,
    value: Rend.Value,
    mut req: MerRequest,
    subscribers: MerSubscriberRegistry,
    max_bytes: Int,
    context_kind: String = String(""),
) raises MerError[NoneType] -> MerResponse:
    """Config-aware `render_to_response` with zero-cost `comptime if` `BeforeRender` skip
    and compile-time `override_renderer` / runtime `req.override_renderer` resolution.
    """
    if max_bytes <= 0:
        raise MerError[NoneType].config(
            String(
                "render_to_response_for_config max_bytes must be strictly"
                " positive"
            )
        )
    var active_name = effective_renderer_name_string[Cfg, ConfiguredName](
        req
    )
    var ctx = MerRenderContext.from_request(
        req, active_name, max_bytes, context_kind
    )
    var ev = ctx.to_before_render_event()
    if subscribers.subscriber_count(EVENT_BEFORE_RENDER) > 0:
        notify_before_render_if_configured[Cfg](subscribers, ev)
    else:
        notify_configured_before_render[Cfg](ev)
    var resp = renderer.render(
        value, ev.globals, req.payload_allocator(), max_bytes
    )
    return resp^.merge_draft(req.response)


def render_to_response_effect[
    Rend: MerRenderer,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    renderer: Rend,
    value: Rend.Value,
    mut req: MerRequest,
    subscribers: MerSubscriberRegistry,
    max_bytes: Int,
    context_kind: String = String(""),
) -> Effect[MerResponse, MerError[E], R]:
    """Effectful wrapper around `render_to_response` lifting result/errors into `Effect[MerResponse, MerError[E], R]`.
    """
    try:
        var resp = render_to_response[Rend](
            renderer, value, req, subscribers, max_bytes, context_kind
        )
        return req.succeed[MerResponse, E, R](resp^)
    except err:
        return req.fail[MerResponse, E, R](lift_renderer_error[E](err^))
