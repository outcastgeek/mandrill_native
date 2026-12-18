"""Progressive Streaming SSR & WHATWG HTML5 Declarative Shadow DOM Suspense renderer
(`SuspenseRenderer`, `HtmlStreamRenderer`, `SplitHtmlDocument`) for `@mpkgs/mer`.

Built **100% directly** on `effect_html` (`StreamOutletNode`, `ShadowRootNode`, `slot_attr`,
`render_split_allocations`) and `effect_html.asgi` (`render_html_bytes`, `render_split_html`,
`stream_html_split_with_slot`, `stream_html_suspense`, `SuspenseBoundary`, `SuspenseStreamPlan`):
- ZERO raw `"</body></html>"` partial string hacks: ONE statically balanced `HtmlNode` tree
  containing ONE `StreamOutletNode` splits cleanly into exact-fit regional `(prefix, suffix)`.
- ZERO client-side JS runtime: uses standard HTML5 `<template shadowrootmode="open|closed">`
  and `<div slot="...">` projection via `effect_html.ShadowRootNode` + `slot_attr`.
- Drives linear `HttpResponseHandle[HttpPhase.unstarted]` to `HttpPhase.complete` and returns
  `MerResponse.already_committed()`.
"""

from std.collections.string import StringSpan
from std.memory import Pointer
from effect import (
    Effect,
    EffectConstruction,
    HasMAXTaskProvider,
    HasTaskEnvironment,
    Outcome,
    PreparedValues,
    RegionAllocation,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    AsgiBytes,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HttpPhase,
    HttpResponseHandle,
)
from effect_html import (
    Element,
    HtmlError,
    HtmlNode,
    HtmlSink,
    SHADOW_ROOT_OPEN,
    ShadowRootNode,
    StaticAttr,
    inert_html,
    render_split_allocations,
    slot_attr,
)
from effect_html.asgi import (
    SuspenseBoundary,
    SuspenseStreamPlan,
    render_html_bytes,
    stream_html_split_with_slot,
    stream_html_suspense,
)
from ..events import MerRenderGlobals
from ..http import MER_CT_TEXT_HTML, MerError, MerResponse
from ..http.response import _mer_on_asgi, _mer_on_memory
from .html import render_html_response
from .registry import MerRenderer, map_html_error_to_mer


comptime RENDERER_NAME_SUSPENSE: StaticString = StaticString("suspense")
comptime RENDERER_NAME_HTML_STREAM: StaticString = StaticString("html_stream")


# ---------------------------------------------------------------------------
# Internal Borrowed Node Adapter & Linear Handle Retirement Helper
# ---------------------------------------------------------------------------


struct _BorrowedHtmlNode[Node: HtmlNode, origin: ImmOrigin](
    Copyable, HtmlNode, ImplicitlyCopyable
):
    """Non-owning zero-copy `HtmlNode` adapter forwarding `emit_node` to a borrowed node.
    """

    var _ptr: Pointer[Self.Node, Self.origin]

    def __init__(out self, ptr: Pointer[Self.Node, Self.origin]):
        self._ptr = ptr

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        self._ptr[].emit_node(sink)


def _retire_done_to_committed(
    unused: Int, var done: HttpResponseHandle[HttpPhase.complete, False, True]
) -> MerResponse:
    _ = unused
    _ = done^
    return MerResponse.already_committed()


# ---------------------------------------------------------------------------
# 1. Exact-Fit Split HTML Document (`SplitHtmlDocument`)
# ---------------------------------------------------------------------------


struct SplitHtmlDocument(Movable, UnsafeAuditedCapture):
    """Exact-fit regional `(prefix, suffix)` pair split around ONE `effect_html.StreamOutletNode`.

    Guarantees statically balanced HTML with ZERO raw `"</body></html>"` string fragments;
    both regional allocations live inside consumer-owned `R` memory and reclaim cleanly on drop.
    """

    var prefix: RegionAllocation
    var suffix: RegionAllocation

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RegionAllocation]()

    def __init__(
        out self, var prefix: RegionAllocation, var suffix: RegionAllocation
    ):
        self.prefix = prefix^
        self.suffix = suffix^

    def prefix_alloc(ref self) -> ref[self] RegionAllocation:
        return self.prefix

    def suffix_alloc(ref self) -> ref[self] RegionAllocation:
        return self.suffix

    def prefix_len(self) -> Int:
        return len(self.prefix)

    def suffix_len(self) -> Int:
        return len(self.suffix)

    def total_len(self) -> Int:
        return len(self.prefix) + len(self.suffix)

    def prefix_string(self) -> String:
        """Decode prefix UTF-8 bytes into an owned `String` (primarily for inspection/tests).
        """
        if len(self.prefix) == 0:
            return String("")
        return String(StringSpan(unsafe_from_utf8=self.prefix.as_span()))

    def suffix_string(self) -> String:
        """Decode suffix UTF-8 bytes into an owned `String` (primarily for inspection/tests).
        """
        if len(self.suffix) == 0:
            return String("")
        return String(StringSpan(unsafe_from_utf8=self.suffix.as_span()))

    def into_allocations(
        deinit self,
    ) -> Tuple[RegionAllocation, RegionAllocation]:
        """Unwrap ownership of the exact-fit `(prefix, suffix)` regional allocations.
        """
        return (self.prefix^, self.suffix^)

    def into_asgi_bytes(
        deinit self, alloc: RegionAllocator
    ) raises MerError[NoneType] -> Tuple[AsgiBytes, AsgiBytes]:
        """Transfer `(prefix, suffix)` zero-copy into `AsgiBytes` backed by `alloc`.
        """
        var prefix_bytes: AsgiBytes
        if len(self.prefix) == 0:
            _ = self.prefix^
            prefix_bytes = AsgiBytes.empty()
        else:
            try:
                prefix_bytes = AsgiBytes.from_allocation(alloc, self.prefix^)
            except mem_err:
                _ = self.suffix^
                raise MerError[NoneType].from_memory(mem_err)

        var suffix_bytes: AsgiBytes
        if len(self.suffix) == 0:
            _ = self.suffix^
            suffix_bytes = AsgiBytes.empty()
        else:
            try:
                suffix_bytes = AsgiBytes.from_allocation(alloc, self.suffix^)
            except mem_err:
                _ = prefix_bytes^
                raise MerError[NoneType].from_memory(mem_err)

        return (prefix_bytes^, suffix_bytes^)


def prepare_split_document[
    Node: HtmlNode
](
    node: Node,
    alloc: RegionAllocator,
    max_prefix_bytes: Int,
    max_suffix_bytes: Int,
) raises MerError[NoneType] -> SplitHtmlDocument:
    """Validate and split ONE complete `HtmlNode` containing ONE `StreamOutletNode` into
    exact-fit regional `SplitHtmlDocument(prefix, suffix)` via `effect_html.render_split_allocations`.
    """
    if max_prefix_bytes <= 0 or max_suffix_bytes <= 0:
        raise MerError[NoneType].config(
            String(
                "prepare_split_document requires strictly positive"
                " max_prefix_bytes and max_suffix_bytes"
            )
        )
    try:
        var prefix_alloc, suffix_alloc = render_split_allocations(
            node, alloc, max_prefix_bytes, max_suffix_bytes
        )
        return SplitHtmlDocument(prefix_alloc^, suffix_alloc^)
    except html_err:
        raise map_html_error_to_mer[NoneType](html_err^)


# ---------------------------------------------------------------------------
# 2. WHATWG Declarative Shadow DOM Slot Helpers (`ShadowRootNode` + `slot_attr`)
# ---------------------------------------------------------------------------


def make_dsd_shadow_slot[
    FallbackNode: HtmlNode,
    Mode: StaticString = SHADOW_ROOT_OPEN,
](slot_name: StaticString, var fallback: FallbackNode) -> ShadowRootNode[
    Mode,
    Tuple[],
    Tuple[
        Element[
            "slot",
            Tuple[StaticAttr["name", ImmStaticOrigin]],
            Tuple[FallbackNode],
        ]
    ],
]:
    """Construct `<template shadowrootmode="open|closed"><slot name="..."><fallback></slot></template>`
    directly using `effect_html.ShadowRootNode` + `Element["slot"]`.
    """
    return ShadowRootNode[
        Mode,
        Tuple[],
        Tuple[
            Element[
                "slot",
                Tuple[StaticAttr["name", ImmStaticOrigin]],
                Tuple[FallbackNode],
            ]
        ],
    ](
        (),
        (
            Element[
                "slot",
                Tuple[StaticAttr["name", ImmStaticOrigin]],
                Tuple[FallbackNode],
            ](
                (StaticAttr["name", ImmStaticOrigin](StringSpan(slot_name)),),
                (fallback^,),
            ),
        ),
    )


def render_dsd_shadow_root_chunk[
    FallbackNode: HtmlNode,
    Mode: StaticString = SHADOW_ROOT_OPEN,
](
    slot_name: StaticString,
    var fallback: FallbackNode,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises MerError[NoneType] -> AsgiBytes:
    """Render a Declarative Shadow DOM `<template shadowrootmode=...><slot name=...>` chunk
    into ONE exact-fit regional `AsgiBytes` via `effect_html.asgi.render_html_bytes`.
    """
    if max_bytes <= 0:
        _ = fallback^
        raise MerError[NoneType].config(
            String(
                "render_dsd_shadow_root_chunk max_bytes must be strictly"
                " positive"
            )
        )
    if len(slot_name.as_bytes()) == 0:
        _ = fallback^
        raise MerError[NoneType].config(
            String("render_dsd_shadow_root_chunk slot_name must be non-empty")
        )
    var shadow = make_dsd_shadow_slot[FallbackNode, Mode](slot_name, fallback^)
    try:
        return render_html_bytes(shadow, alloc, max_bytes)
    except html_err:
        raise map_html_error_to_mer[NoneType](html_err^)


def render_dsd_slot_chunk[
    SlotNode: HtmlNode,
    WrapperTag: StaticString = StaticString("div"),
](
    slot_name: StaticString,
    content: SlotNode,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises MerError[NoneType] -> AsgiBytes:
    """Render a streamed Declarative Shadow DOM light-DOM projection chunk (`<div slot="..."><content></div>`)
    zero-copy into `alloc` using `effect_html.slot_attr` + `effect_html.asgi.render_html_bytes`.
    """
    if max_bytes <= 0:
        raise MerError[NoneType].config(
            String("render_dsd_slot_chunk max_bytes must be strictly positive")
        )
    if len(slot_name.as_bytes()) == 0:
        raise MerError[NoneType].config(
            String("render_dsd_slot_chunk slot_name must be non-empty")
        )
    var h = inert_html()
    var wrapper = h.element[WrapperTag](
        (slot_attr(StringSpan(slot_name)),),
        (_BorrowedHtmlNode[SlotNode, origin_of(content)](Pointer(to=content)),),
    )
    try:
        return render_html_bytes(wrapper, alloc, max_bytes)
    except html_err:
        raise map_html_error_to_mer[NoneType](html_err^)


# ---------------------------------------------------------------------------
# 3. `SuspenseRenderer` & `"html_stream"` Alias (`HtmlStreamRenderer`)
# ---------------------------------------------------------------------------


struct SuspenseRenderer[
    Node: HtmlNode,
    Name: StaticString = RENDERER_NAME_SUSPENSE,
](Copyable, ImplicitlyCopyable, MerRenderer, Movable, UnsafeAuditedCapture):
    """Built-in Pyramid `"suspense"` (and `"html_stream"` via `HtmlStreamRenderer`) renderer.

    - `prepare_split` splits ONE complete `HtmlNode` around `StreamOutletNode` into `SplitHtmlDocument`.
    - `render_dsd_slot_chunk` emits Declarative Shadow DOM slot projection chunks via `slot_attr`.
    - `render` supports full single-pass HTML rendering when invoked imperatively (where
      `StreamOutletNode` renders as a 0-byte no-op per `effect_html`).
    """

    comptime RendererName: StaticString = Self.Name
    comptime Value = Self.Node

    var status_code: UInt16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, status_code: UInt16 = UInt16(200)):
        self.status_code = status_code

    def default_content_type(self) -> StaticString:
        return MER_CT_TEXT_HTML

    def render(
        self,
        value: Self.Value,
        globals: MerRenderGlobals,
        alloc: RegionAllocator,
        max_bytes: Int,
    ) raises MerError[NoneType] -> MerResponse:
        _ = globals
        return render_html_response[Self.Node](
            value, alloc, max_bytes, status_code=self.status_code
        )

    def prepare_split(
        self,
        node: Self.Node,
        alloc: RegionAllocator,
        max_prefix_bytes: Int,
        max_suffix_bytes: Int,
    ) raises MerError[NoneType] -> SplitHtmlDocument:
        """Split `node` around `StreamOutletNode` into exact-fit regional `(prefix, suffix)`.
        """
        return prepare_split_document[Self.Node](
            node, alloc, max_prefix_bytes, max_suffix_bytes
        )

    @staticmethod
    def render_dsd_slot_chunk[
        SlotNode: HtmlNode,
        WrapperTag: StaticString = StaticString("div"),
    ](
        slot_name: StaticString,
        content: SlotNode,
        alloc: RegionAllocator,
        max_bytes: Int,
    ) raises MerError[NoneType] -> AsgiBytes:
        """Emit a Declarative Shadow DOM `<div slot="<slot_name>"><content></div>` chunk.
        """
        return render_dsd_slot_chunk[SlotNode, WrapperTag](
            slot_name, content, alloc, max_bytes
        )


comptime HtmlStreamRenderer[Node: HtmlNode] = SuspenseRenderer[
    Node, RENDERER_NAME_HTML_STREAM
]


# ---------------------------------------------------------------------------
# 4. Linear `HttpResponseHandle` Progressive & Concurrent Suspense Streaming
# ---------------------------------------------------------------------------


def stream_suspense_response[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    Node: HtmlNode,
    SlotVal: Movable & Deinitable,
    SlotCtx: Movable & Deinitable,
    render_slot: def(
        SlotCtx, var SlotVal, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> AsgiBytes,
](
    var handle: HttpResponseHandle[HttpPhase.unstarted, False, True],
    construction: EffectConstruction[MerError[E], R],
    alloc: RegionAllocator,
    max_prefix_bytes: Int,
    max_slot_bytes: Int,
    max_suffix_bytes: Int,
    page: Node,
    var slot_effect: Effect[SlotVal, MerError[E], R],
    var slot_ctx: SlotCtx,
) -> Effect[MerResponse, MerError[E], R]:
    """Stream a single-tree progressive HTML response over linear `HttpResponseHandle[HttpPhase.unstarted]`,
    delegating 100% directly to `effect_html.asgi.stream_html_split_with_slot` and returning
    `MerResponse.already_committed()`.
    """
    if max_prefix_bytes <= 0 or max_slot_bytes <= 0 or max_suffix_bytes <= 0:
        handle^.abort()
        _ = slot_effect^
        _ = slot_ctx^
        return Effect[
            MerResponse, MerError[E], R
        ].from_result_once_with_storage(
            construction,
            Outcome[MerResponse, MerError[E]].failure(
                MerError[E].config(
                    String(
                        "stream_suspense_response requires strictly positive"
                        " prefix, slot, and suffix byte bounds"
                    )
                )
            ),
        )
    return stream_html_split_with_slot[
        Node,
        SlotVal,
        SlotCtx,
        MerError[E],
        R,
        render_slot,
        _mer_on_asgi[E],
        map_html_error_to_mer[E],
        _mer_on_memory[E],
    ](
        handle^,
        construction,
        alloc,
        max_prefix_bytes,
        max_slot_bytes,
        max_suffix_bytes,
        page,
        slot_effect^,
        slot_ctx^,
    ).map_with_storage[
        Int, MerResponse, _retire_done_to_committed
    ](
        construction, 0
    )


@fieldwise_init
struct _DsdSlotStreamCtx(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var slot_name: StaticString

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def _render_dsd_slot_node_for_stream[
    SlotNode: HtmlNode,
    WrapperTag: StaticString,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
](
    ctx: _DsdSlotStreamCtx,
    var content: SlotNode,
    ref env: R,
    alloc: RegionAllocator,
    max_slot_bytes: Int,
) raises HtmlError -> AsgiBytes:
    _ = env
    var h = inert_html()
    var wrapper = h.element[WrapperTag](
        (slot_attr(StringSpan(ctx.slot_name)),),
        (_BorrowedHtmlNode[SlotNode, origin_of(content)](Pointer(to=content)),),
    )
    return render_html_bytes(wrapper, alloc, max_slot_bytes)


def stream_suspense_dsd_slot_response[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    Node: HtmlNode,
    SlotNode: HtmlNode,
    WrapperTag: StaticString = StaticString("div"),
](
    var handle: HttpResponseHandle[HttpPhase.unstarted, False, True],
    construction: EffectConstruction[MerError[E], R],
    alloc: RegionAllocator,
    max_prefix_bytes: Int,
    max_slot_bytes: Int,
    max_suffix_bytes: Int,
    page: Node,
    slot_name: StaticString,
    var slot_effect: Effect[SlotNode, MerError[E], R],
) -> Effect[MerResponse, MerError[E], R]:
    """Stream a single-tree DSD Suspense response where `slot_effect` yields an `HtmlNode`,
    automatically wrapping it in `<div slot="<slot_name>">...</div>` and returning
    `MerResponse.already_committed()`.
    """
    if len(slot_name.as_bytes()) == 0:
        handle^.abort()
        _ = slot_effect^
        return Effect[
            MerResponse, MerError[E], R
        ].from_result_once_with_storage(
            construction,
            Outcome[MerResponse, MerError[E]].failure(
                MerError[E].config(
                    String(
                        "stream_suspense_dsd_slot_response slot_name must be"
                        " non-empty"
                    )
                )
            ),
        )
    return stream_suspense_response[
        E,
        R,
        Node,
        SlotNode,
        _DsdSlotStreamCtx,
        _render_dsd_slot_node_for_stream[SlotNode, WrapperTag, R],
    ](
        handle^,
        construction,
        alloc,
        max_prefix_bytes,
        max_slot_bytes,
        max_suffix_bytes,
        page,
        slot_effect^,
        _DsdSlotStreamCtx(slot_name),
    )


def stream_concurrent_suspense_response[
    E: Movable & Deinitable,
    R: HasAsgiRequest
    & HasAsgiPayloadMemory
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
    Node: HtmlNode,
](
    var handle: HttpResponseHandle[HttpPhase.unstarted, False, True],
    construction: EffectConstruction[MerError[E], R],
    alloc: RegionAllocator,
    plan: SuspenseStreamPlan,
    page: Node,
    var boundaries: PreparedValues[SuspenseBoundary[MerError[E], R]],
    content_language: StaticString = StaticString(""),
    vary: StaticString = StaticString(""),
) -> Effect[MerResponse, MerError[E], R]:
    """Stream N concurrent out-of-order HTML5 Suspense boundaries over linear `HttpResponseHandle`,
    delegating 100% directly to `effect_html.asgi.stream_html_suspense` and returning
    `MerResponse.already_committed()`.
    """
    if plan.max_prefix_bytes <= 0 or plan.max_suffix_bytes <= 0:
        handle^.abort()
        _ = boundaries^
        return Effect[
            MerResponse, MerError[E], R
        ].from_result_once_with_storage(
            construction,
            Outcome[MerResponse, MerError[E]].failure(
                MerError[E].config(
                    String(
                        "stream_concurrent_suspense_response requires strictly"
                        " positive prefix and suffix byte bounds"
                    )
                )
            ),
        )
    return stream_html_suspense[
        Node,
        MerError[E],
        R,
        _mer_on_asgi[E],
        map_html_error_to_mer[E],
        _mer_on_memory[E],
    ](
        handle^,
        construction,
        alloc,
        plan,
        page,
        boundaries^,
        content_language=content_language,
        vary=vary,
    ).map_with_storage[
        Int, MerResponse, _retire_done_to_committed
    ](
        construction, 0
    )
