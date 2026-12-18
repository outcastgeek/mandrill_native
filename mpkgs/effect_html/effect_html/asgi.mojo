"""Tier C (ASGI): Zero-copy `AsgiBytes`, Tier-1 `fast_sync`, Progressive Streaming SSR & Datastar SSE.

Integrates `effect_html` with `mpkgs/asgi` without any additional FFI or hidden allocations:
- `render_html_bytes`: renders directly into one exact-fit `RegionAllocation` -> `ASGI_BYTES_MOJO_OWNED`
- `render_html_effect` / `render_html_with_env_effect`: lazy `Effect[AsgiBytes, E, R]` over `HasAsgiPayloadMemory`
- `render_quick_html`: Tier-1 1-FFI `fast_sync` into `CAsgiQuickReply` (0 spinlocks)
- `HtmlStreamPlan` + `stream_html_with_slot`: Progressive Streaming SSR over linear `HttpResponseHandle`
- `datastar_patch_elements` + `datastar_patch_signals` + linear SSE senders: Datastar v1 SSE frames
"""

from std.collections.string import StringSpan
from std.ffi import c_size_t
from effect import (
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    MemoryError,
    RegionAllocation,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    AsgiBytes,
    AsgiError,
    AsgiQuickReply,
    BodyStatus,
    CAsgiQuickReply,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HeaderBuf,
    HttpPhase,
    HttpResponseHandle,
    HttpStatus,
)
from .effect import render_to_allocation
from .elements import HtmlNode
from .sink import HtmlError, HtmlSink
from .stream_writer import (
    _suspend_http_handle,
    finish_html_bytes,
    finish_html_stream,
    render_split_html,
    send_html_chunk,
    start_html_stream,
    stream_html_split_with_slot,
)
from .suspense import (
    SuspenseBoundary,
    SuspenseStreamDemand,
    SuspenseStreamPlan,
    make_suspense_boundary,
    make_suspense_boundary_with_timeout,
    stream_html_suspense,
)


# ---------------------------------------------------------------------------
# 1. Zero-Copy AsgiBytes & Lazy Effect Rendering
# ---------------------------------------------------------------------------


def render_html_bytes[
    Node: HtmlNode
](
    node: Node, alloc: RegionAllocator, max_bytes: Int
) raises HtmlError -> AsgiBytes:
    """Render `node` into ONE exact-fit `RegionAllocation` wrapped zero-copy as `ASGI_BYTES_MOJO_OWNED`.
    """
    var region_alloc = render_to_allocation(node, alloc, max_bytes)
    if len(region_alloc) == 0:
        _ = region_alloc^
        return AsgiBytes.empty()
    try:
        return AsgiBytes.from_allocation(alloc, region_alloc^)
    except mem_err:
        raise HtmlError.memory(mem_err)


struct _RenderBytesCapture[Node: HtmlNode & UnsafeAuditedCapture](
    Movable, UnsafeAuditedCapture
):
    var node: Self.Node
    var max_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Node]()

    def __init__(out self, var node: Self.Node, max_bytes: Int):
        self.node = node^
        self.max_bytes = max_bytes


def _exec_render_bytes[
    Node: HtmlNode & UnsafeAuditedCapture,
    E: Movable & Deinitable,
    R: HasAsgiPayloadMemory & Deinitable,
    on_html_error: def(var HtmlError) thin -> E,
](cap: _RenderBytesCapture[Node], mut env: R) -> Exit[AsgiBytes, E]:
    try:
        var out = render_html_bytes(
            cap.node, env.asgi_payload_allocator(), cap.max_bytes
        )
        return Exit[AsgiBytes, E].success(out^)
    except err:
        return Exit[AsgiBytes, E].failure(
            FailureReason[E].expected(on_html_error(err^))
        )


def render_html_effect[
    Node: HtmlNode & UnsafeAuditedCapture,
    E: Movable & Deinitable,
    R: HasAsgiPayloadMemory & Deinitable,
    on_html_error: def(var HtmlError) thin -> E,
](
    construction: EffectConstruction[E, R],
    var node: Node,
    max_bytes: Int,
) -> Effect[AsgiBytes, E, R]:
    """Lazy `Effect[AsgiBytes, E, R]` rendering `node` directly into `HasAsgiPayloadMemory`.
    """
    return Effect[AsgiBytes, E, R].leaf_reason_with_storage[
        _RenderBytesCapture[Node],
        _exec_render_bytes[Node, E, R, on_html_error],
    ](construction, _RenderBytesCapture[Node](node^, max_bytes))


struct _RenderEnvBytesCapture[C: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var ctx: Self.C
    var max_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()

    def __init__(out self, var ctx: Self.C, max_bytes: Int):
        self.ctx = ctx^
        self.max_bytes = max_bytes


def _exec_render_env_bytes[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiPayloadMemory & Deinitable,
    render: def(
        C, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> AsgiBytes,
    on_html_error: def(var HtmlError) thin -> E,
](cap: _RenderEnvBytesCapture[C], mut env: R) -> Exit[AsgiBytes, E]:
    try:
        var out = render(
            cap.ctx, env, env.asgi_payload_allocator(), cap.max_bytes
        )
        return Exit[AsgiBytes, E].success(out^)
    except err:
        return Exit[AsgiBytes, E].failure(
            FailureReason[E].expected(on_html_error(err^))
        )


def render_html_with_env_effect[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiPayloadMemory & Deinitable,
    render: def(
        C, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> AsgiBytes,
    on_html_error: def(var HtmlError) thin -> E,
](
    construction: EffectConstruction[E, R],
    var capture: C,
    max_bytes: Int,
) -> Effect[AsgiBytes, E, R]:
    """Lazy `Effect[AsgiBytes, E, R]` invoking `render(capture, env, payload_alloc, max_bytes)`.
    """
    return Effect[AsgiBytes, E, R].leaf_reason_with_storage[
        _RenderEnvBytesCapture[C],
        _exec_render_env_bytes[C, E, R, render, on_html_error],
    ](construction, _RenderEnvBytesCapture[C](capture^, max_bytes))


# ---------------------------------------------------------------------------
# 2. Tier-1 1-FFI fast_sync Quick Reply (`render_quick_html`)
# ---------------------------------------------------------------------------


def render_quick_html[
    status: Int,
    Node: HtmlNode,
    content_type: StaticString = "text/html; charset=utf-8",
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
](
    mut reply: CAsgiQuickReply,
    node: Node,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> Int32:
    """Tier-1 1-FFI `fast_sync` HTML reply directly into `CAsgiQuickReply` (0 spinlocks).
    """
    var body = render_html_bytes(node, alloc, max_bytes)
    return AsgiQuickReply.write_bytes[status, content_type, protocols](
        reply, body^
    )


def render_quick_html[
    status: Int,
    Node: HtmlNode,
    content_type: StaticString = "text/html; charset=utf-8",
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
](
    mut reply: CAsgiQuickReply,
    http_status: HttpStatus[status],
    node: Node,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> Int32:
    """Tier-1 1-FFI `fast_sync` HTML reply taking an explicit `HttpStatus[status]` witness.
    """
    _ = http_status
    var body = render_html_bytes(node, alloc, max_bytes)
    return AsgiQuickReply.write_bytes[status, content_type, protocols](
        reply, body^
    )


def render_quick_html[
    status: Int,
    Node: HtmlNode,
    content_type: StaticString = "text/html; charset=utf-8",
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
](
    mut reply: CAsgiQuickReply,
    body_status: BodyStatus[status],
    node: Node,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> Int32:
    """Tier-1 1-FFI `fast_sync` HTML reply taking an explicit `BodyStatus[status]` witness.
    """
    _ = body_status
    var body = render_html_bytes(node, alloc, max_bytes)
    return AsgiQuickReply.write_bytes[status, content_type, protocols](
        reply, body^
    )


# ---------------------------------------------------------------------------
# 3. Progressive Streaming SSR (`HtmlStreamPlan` + `stream_html_with_slot`)
# ---------------------------------------------------------------------------


@fieldwise_init
struct HtmlStreamPlan(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Consumer-supplied per-chunk byte caps for progressive streaming SSR (zero defaults).
    """

    var max_head_bytes: Int
    var max_slot_bytes: Int
    var max_tail_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


struct _StreamStepHeadCap[
    HeadNode: HtmlNode & UnsafeAuditedCapture,
    TailNode: HtmlNode & UnsafeAuditedCapture,
    SlotVal: Movable & Deinitable,
    SlotCtx: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var plan: HtmlStreamPlan
    var head_node: Self.HeadNode
    var slot_effect: Effect[Self.SlotVal, Self.E, Self.R]
    var slot_ctx: Self.SlotCtx
    var tail_node: Self.TailNode

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.HeadNode]()
        require_owned_capture[Self.TailNode]()
        require_owned_capture[Self.SlotVal]()
        require_owned_capture[Self.SlotCtx]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        plan: HtmlStreamPlan,
        var head_node: Self.HeadNode,
        var slot_effect: Effect[Self.SlotVal, Self.E, Self.R],
        var slot_ctx: Self.SlotCtx,
        var tail_node: Self.TailNode,
    ):
        self.plan = plan
        self.head_node = head_node^
        self.slot_effect = slot_effect^
        self.slot_ctx = slot_ctx^
        self.tail_node = tail_node^

    def into_parts(
        deinit self,
    ) -> Tuple[
        HtmlStreamPlan,
        Self.HeadNode,
        Effect[Self.SlotVal, Self.E, Self.R],
        Self.SlotCtx,
        Self.TailNode,
    ]:
        return (
            self.plan,
            self.head_node^,
            self.slot_effect^,
            self.slot_ctx^,
            self.tail_node^,
        )


struct _StreamStepSlotCap[
    TailNode: HtmlNode & UnsafeAuditedCapture,
    SlotVal: Movable & Deinitable,
    SlotCtx: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var plan: HtmlStreamPlan
    var slot_effect: Effect[Self.SlotVal, Self.E, Self.R]
    var slot_ctx: Self.SlotCtx
    var tail_node: Self.TailNode

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.TailNode]()
        require_owned_capture[Self.SlotVal]()
        require_owned_capture[Self.SlotCtx]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        plan: HtmlStreamPlan,
        var slot_effect: Effect[Self.SlotVal, Self.E, Self.R],
        var slot_ctx: Self.SlotCtx,
        var tail_node: Self.TailNode,
    ):
        self.plan = plan
        self.slot_effect = slot_effect^
        self.slot_ctx = slot_ctx^
        self.tail_node = tail_node^

    def into_parts(
        deinit self,
    ) -> Tuple[
        HtmlStreamPlan,
        Effect[Self.SlotVal, Self.E, Self.R],
        Self.SlotCtx,
        Self.TailNode,
    ]:
        return (
            self.plan,
            self.slot_effect^,
            self.slot_ctx^,
            self.tail_node^,
        )


struct _StreamStepRenderSlotCap[
    TailNode: HtmlNode & UnsafeAuditedCapture,
    SlotCtx: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var plan: HtmlStreamPlan
    var invocation: c_size_t
    var slot_ctx: Self.SlotCtx
    var tail_node: Self.TailNode

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.TailNode]()
        require_owned_capture[Self.SlotCtx]()

    def __init__(
        out self,
        plan: HtmlStreamPlan,
        invocation: c_size_t,
        var slot_ctx: Self.SlotCtx,
        var tail_node: Self.TailNode,
    ):
        self.plan = plan
        self.invocation = invocation
        self.slot_ctx = slot_ctx^
        self.tail_node = tail_node^

    def into_parts(
        deinit self,
    ) -> Tuple[
        HtmlStreamPlan,
        c_size_t,
        Self.SlotCtx,
        Self.TailNode,
    ]:
        return (
            self.plan,
            self.invocation,
            self.slot_ctx^,
            self.tail_node^,
        )


struct _StreamStepTailCap[TailNode: HtmlNode & UnsafeAuditedCapture](
    Movable, UnsafeAuditedCapture
):
    var max_tail_bytes: Int
    var tail_node: Self.TailNode

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.TailNode]()

    def __init__(out self, max_tail_bytes: Int, var tail_node: Self.TailNode):
        self.max_tail_bytes = max_tail_bytes
        self.tail_node = tail_node^


def _stream_finish_tail[
    TailNode: HtmlNode & UnsafeAuditedCapture,
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_html_error: def(var HtmlError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _StreamStepTailCap[TailNode],
    var handle: HttpResponseHandle[HttpPhase.body_streaming, False, True],
    mut env: R,
) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R]:
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        handle^.abort()
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].refused(mem_err^, on_memory)
    var tail_bytes: AsgiBytes
    try:
        tail_bytes = render_html_bytes(
            cap.tail_node, env.asgi_payload_allocator(), cap.max_tail_bytes
        )
    except html_err:
        handle^.abort()
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].fail_once[on_memory](on_html_error(html_err^), c.memory())
    return handle^.finish_body[E, R](c, native_error, tail_bytes^)


def _stream_after_slot_value[
    TailNode: HtmlNode & UnsafeAuditedCapture,
    SlotVal: Movable & Deinitable,
    SlotCtx: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    render_slot: def(
        SlotCtx, var SlotVal, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> AsgiBytes,
    native_error: def(AsgiError) thin -> E,
    on_html_error: def(var HtmlError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _StreamStepRenderSlotCap[TailNode, SlotCtx],
    var slot_val: SlotVal,
    mut env: R,
) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R]:
    var plan, inv, slot_ctx, tail_node = cap^.into_parts()
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].refused(mem_err^, on_memory)
    var slot_bytes: AsgiBytes
    try:
        slot_bytes = render_slot(
            slot_ctx,
            slot_val^,
            env,
            env.asgi_payload_allocator(),
            plan.max_slot_bytes,
        )
    except html_err:
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].fail_once[on_memory](on_html_error(html_err^), c.memory())
    var handle = HttpResponseHandle[HttpPhase.body_streaming, False, True](inv)
    return handle^.send_chunk[
        _StreamStepTailCap[TailNode],
        HttpResponseHandle[HttpPhase.complete, False, True],
        E,
        R,
        _stream_finish_tail[
            TailNode, E, R, native_error, on_html_error, on_memory
        ],
    ](
        c,
        native_error,
        slot_bytes^,
        _StreamStepTailCap[TailNode](plan.max_tail_bytes, tail_node^),
    )


def _stream_after_head_chunk[
    TailNode: HtmlNode & UnsafeAuditedCapture,
    SlotVal: Movable & Deinitable,
    SlotCtx: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    render_slot: def(
        SlotCtx, var SlotVal, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> AsgiBytes,
    native_error: def(AsgiError) thin -> E,
    on_html_error: def(var HtmlError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _StreamStepSlotCap[TailNode, SlotVal, SlotCtx, E, R],
    var handle: HttpResponseHandle[HttpPhase.body_streaming, False, True],
    mut env: R,
) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R]:
    var inv = _suspend_http_handle(handle^)
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].refused(mem_err^, on_memory)
    var plan, slot_effect, slot_ctx, tail_node = cap^.into_parts()
    return slot_effect^.flat_map_once_with_storage[
        _StreamStepRenderSlotCap[TailNode, SlotCtx],
        HttpResponseHandle[HttpPhase.complete, False, True],
        _stream_after_slot_value[
            TailNode,
            SlotVal,
            SlotCtx,
            E,
            R,
            render_slot,
            native_error,
            on_html_error,
            on_memory,
        ],
    ](
        c,
        _StreamStepRenderSlotCap[TailNode, SlotCtx](
            plan, inv, slot_ctx^, tail_node^
        ),
    )


def _stream_after_start[
    HeadNode: HtmlNode & UnsafeAuditedCapture,
    TailNode: HtmlNode & UnsafeAuditedCapture,
    SlotVal: Movable & Deinitable,
    SlotCtx: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    render_slot: def(
        SlotCtx, var SlotVal, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> AsgiBytes,
    native_error: def(AsgiError) thin -> E,
    on_html_error: def(var HtmlError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _StreamStepHeadCap[HeadNode, TailNode, SlotVal, SlotCtx, E, R],
    var handle: HttpResponseHandle[HttpPhase.started, False, True],
    mut env: R,
) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R]:
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        handle^.abort()
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].refused(mem_err^, on_memory)
    var plan, head_node, slot_effect, slot_ctx, tail_node = cap^.into_parts()
    var head_bytes: AsgiBytes
    try:
        head_bytes = render_html_bytes(
            head_node,
            env.asgi_payload_allocator(),
            plan.max_head_bytes,
        )
    except html_err:
        handle^.abort()
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].fail_once[on_memory](on_html_error(html_err^), c.memory())
    return handle^.send_chunk[
        _StreamStepSlotCap[TailNode, SlotVal, SlotCtx, E, R],
        HttpResponseHandle[HttpPhase.complete, False, True],
        E,
        R,
        _stream_after_head_chunk[
            TailNode,
            SlotVal,
            SlotCtx,
            E,
            R,
            render_slot,
            native_error,
            on_html_error,
            on_memory,
        ],
    ](
        c,
        native_error,
        head_bytes^,
        _StreamStepSlotCap[TailNode, SlotVal, SlotCtx, E, R](
            plan, slot_effect^, slot_ctx^, tail_node^
        ),
    )


def stream_html_with_slot[
    HeadNode: HtmlNode & UnsafeAuditedCapture,
    TailNode: HtmlNode & UnsafeAuditedCapture,
    SlotVal: Movable & Deinitable,
    SlotCtx: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    render_slot: def(
        SlotCtx, var SlotVal, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> AsgiBytes,
    native_error: def(AsgiError) thin -> E,
    on_html_error: def(var HtmlError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var handle: HttpResponseHandle[HttpPhase.unstarted, False, True],
    construction: EffectConstruction[E, R],
    plan: HtmlStreamPlan,
    var head_node: HeadNode,
    var slot_effect: Effect[SlotVal, E, R],
    var slot_ctx: SlotCtx,
    var tail_node: TailNode,
) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R]:
    """Progressive Streaming SSR over linear `HttpResponseHandle`.

    1. Commits `200 text/html; charset=utf-8` + `cache-control: no-cache`
    2. Flushes `head_node` immediately (`more_body=True`) so the browser renders `<head>` + shell
    3. Suspends on `slot_effect: Effect[SlotVal, E, R]` (e.g. SQL/blocking/CPU query)
    4. Renders the resolved slot into `AsgiPayloadSegment` and streams it
    5. Streams `tail_node` and completes the linear handle (`HttpPhase.complete`) with zero leaked bytes
    """
    var headers = HeaderBuf[2]()
    _ = headers.push_static["content-type", "text/html; charset=utf-8"]()
    _ = headers.push_static["cache-control", "no-cache"]()
    return handle^.start[
        200,
        False,
        _StreamStepHeadCap[HeadNode, TailNode, SlotVal, SlotCtx, E, R],
        HttpResponseHandle[HttpPhase.complete, False, True],
        E,
        R,
        _stream_after_start[
            HeadNode,
            TailNode,
            SlotVal,
            SlotCtx,
            E,
            R,
            render_slot,
            native_error,
            on_html_error,
            on_memory,
        ],
        2,
    ](
        construction,
        native_error,
        _StreamStepHeadCap[HeadNode, TailNode, SlotVal, SlotCtx, E, R](
            plan, head_node^, slot_effect^, slot_ctx^, tail_node^
        ),
        headers,
    )


# ---------------------------------------------------------------------------
# 4. Datastar v1 Zero-Copy SSE Frame Builders & Linear HttpResponseHandle Senders
# ---------------------------------------------------------------------------


def _validate_sse_single_line(
    bytes: Span[mut=False, UInt8, _]
) raises HtmlError:
    for i in range(len(bytes)):
        var c = bytes[i]
        if c == UInt8(0):
            raise HtmlError.null_byte()
        if c == UInt8(0x0A) or c == UInt8(0x0D):
            raise HtmlError.invalid_attribute_name()


def _emit_datastar_patch_elements_into[
    Node: HtmlNode, origin: MutOrigin
](
    mut sink: HtmlSink[origin],
    node: Node,
    selector: StringSpan,
    mode: StringSpan,
    event_id: StringSpan,
):
    sink.write_static["event: datastar-patch-elements\n"]()
    if len(event_id.as_bytes()) > 0:
        sink.write_static["id: "]()
        sink.write_bytes(event_id.as_bytes())
        sink.write_byte(UInt8(0x0A))
    if len(selector.as_bytes()) > 0:
        sink.write_static["data: selector "]()
        sink.write_bytes(selector.as_bytes())
        sink.write_byte(UInt8(0x0A))
    if len(mode.as_bytes()) > 0:
        sink.write_static["data: mode "]()
        sink.write_bytes(mode.as_bytes())
        sink.write_byte(UInt8(0x0A))
    sink.write_static["data: elements "]()
    sink._set_sse_prefix_mode(.elements)
    node.emit_node(sink)
    sink._set_sse_prefix_mode(.none)
    sink.write_static["\n\n"]()


def datastar_patch_elements[
    Node: HtmlNode
](
    node: Node,
    selector: StringSpan,
    alloc: RegionAllocator,
    max_frame_bytes: Int,
    mode: StringSpan = StringSpan("outer"),
    event_id: StringSpan = StringSpan(""),
) raises HtmlError -> AsgiBytes:
    """Build a zero-copy `datastar-patch-elements` SSE frame directly in one `RegionAllocation`.

    Wire format:
      `event: datastar-patch-elements\\n`
      `[id: <event_id>\\n]`
      `[data: selector <selector>\\n]`
      `[data: mode <mode>\\n]`
      `data: elements <html line 1>\\n`
      `[data: elements <html line 2>\\n...]`
      `\\n`
    """
    _validate_sse_single_line(selector.as_bytes())
    _validate_sse_single_line(mode.as_bytes())
    _validate_sse_single_line(event_id.as_bytes())
    var measure_sink = HtmlSink[MutUnsafeUntrackedOrigin].measuring(max_frame_bytes)
    _emit_datastar_patch_elements_into(
        measure_sink, node, selector, mode, event_id
    )
    var needed = measure_sink.finish()
    var region_alloc: RegionAllocation
    try:
        region_alloc = alloc.allocate_bytes(needed, 1)
    except mem_err:
        raise HtmlError.memory(mem_err)
    var sink = HtmlSink(region_alloc.mutable_span())
    _emit_datastar_patch_elements_into(sink, node, selector, mode, event_id)
    _ = sink.finish()
    try:
        return AsgiBytes.from_allocation(alloc, region_alloc^)
    except mem_err:
        raise HtmlError.memory(mem_err)


def _emit_datastar_patch_signals_into[
    origin: MutOrigin
](
    mut sink: HtmlSink[origin],
    signals_json: StringSpan,
    only_if_missing: Bool,
    event_id: StringSpan,
):
    var raw = signals_json.as_bytes()
    for i in range(len(raw)):
        if raw[i] == UInt8(0):
            sink.set_error(HtmlError.null_byte())
            return
        if raw[i] == UInt8(0x0D):
            sink.set_error(HtmlError.invalid_attribute_name())
            return
    sink.write_static["event: datastar-patch-signals\n"]()
    if len(event_id.as_bytes()) > 0:
        sink.write_static["id: "]()
        sink.write_bytes(event_id.as_bytes())
        sink.write_byte(UInt8(0x0A))
    if only_if_missing:
        sink.write_static["data: onlyIfMissing true\n"]()
    sink.write_static["data: signals "]()
    sink._set_sse_prefix_mode(.signals)
    sink.write_bytes(raw)
    sink._set_sse_prefix_mode(.none)
    sink.write_static["\n\n"]()


def datastar_patch_signals(
    signals_json: StringSpan,
    alloc: RegionAllocator,
    max_frame_bytes: Int,
    only_if_missing: Bool = False,
    event_id: StringSpan = StringSpan(""),
) raises HtmlError -> AsgiBytes:
    """Build a zero-copy `datastar-patch-signals` SSE frame directly in one `RegionAllocation`.

    Wire format:
      `event: datastar-patch-signals\\n`
      `[id: <event_id>\\n]`
      `[data: onlyIfMissing true\\n]`
      `data: signals <json>\\n`
      `\\n`
    """
    _validate_sse_single_line(event_id.as_bytes())
    var measure_sink = HtmlSink[MutUnsafeUntrackedOrigin].measuring(max_frame_bytes)
    _emit_datastar_patch_signals_into(
        measure_sink, signals_json, only_if_missing, event_id
    )
    var needed = measure_sink.finish()
    var region_alloc: RegionAllocation
    try:
        region_alloc = alloc.allocate_bytes(needed, 1)
    except mem_err:
        raise HtmlError.memory(mem_err)
    var sink = HtmlSink(region_alloc.mutable_span())
    _emit_datastar_patch_signals_into(
        sink, signals_json, only_if_missing, event_id
    )
    _ = sink.finish()
    try:
        return AsgiBytes.from_allocation(alloc, region_alloc^)
    except mem_err:
        raise HtmlError.memory(mem_err)


def start_datastar_sse[
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    cont: def(
        var C,
        var HttpResponseHandle[HttpPhase.started, False, True],
        mut R,
    ) thin -> Effect[B, E, R],
](
    var handle: HttpResponseHandle[HttpPhase.unstarted, False, True],
    construction: EffectConstruction[E, R],
    native_error: def(AsgiError) thin -> E,
    var capture: C,
) -> Effect[B, E, R]:
    """Commit `200 text/event-stream` + `cache-control: no-cache` and deliver linear `.started` handle to `cont`.
    """
    var headers = HeaderBuf[2]()
    _ = headers.push_static["content-type", "text/event-stream"]()
    _ = headers.push_static["cache-control", "no-cache"]()
    return handle^.start[200, False, C, B, E, R, cont, 2](
        construction, native_error, capture^, headers
    )


def send_datastar_patch_elements[
    phase: Int,
    //,
    Node: HtmlNode,
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    cont: def(
        var C,
        var HttpResponseHandle[HttpPhase.body_streaming, False, True],
        mut R,
    ) thin -> Effect[B, E, R],
](
    var handle: HttpResponseHandle[phase, False, True],
    construction: EffectConstruction[E, R],
    native_error: def(AsgiError) thin -> E,
    node: Node,
    selector: StringSpan,
    alloc: RegionAllocator,
    max_frame_bytes: Int,
    var capture: C,
    mode: StringSpan = StringSpan("outer"),
    event_id: StringSpan = StringSpan(""),
) raises HtmlError -> Effect[B, E, R] where (
    phase == HttpPhase.started or phase == HttpPhase.body_streaming
):
    """Render and stream a `datastar-patch-elements` SSE chunk on a linear `HttpResponseHandle`.
    """
    var frame: AsgiBytes
    try:
        frame = datastar_patch_elements(
            node, selector, alloc, max_frame_bytes, mode, event_id
        )
    except html_err:
        handle^.abort()
        raise html_err^
    return handle^.send_chunk[C, B, E, R, cont](
        construction, native_error, frame^, capture^
    )


def send_datastar_patch_signals[
    phase: Int,
    //,
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    cont: def(
        var C,
        var HttpResponseHandle[HttpPhase.body_streaming, False, True],
        mut R,
    ) thin -> Effect[B, E, R],
](
    var handle: HttpResponseHandle[phase, False, True],
    construction: EffectConstruction[E, R],
    native_error: def(AsgiError) thin -> E,
    signals_json: StringSpan,
    alloc: RegionAllocator,
    max_frame_bytes: Int,
    var capture: C,
    only_if_missing: Bool = False,
    event_id: StringSpan = StringSpan(""),
) raises HtmlError -> Effect[B, E, R] where (
    phase == HttpPhase.started or phase == HttpPhase.body_streaming
):
    """Build and stream a `datastar-patch-signals` SSE chunk on a linear `HttpResponseHandle`.
    """
    var frame: AsgiBytes
    try:
        frame = datastar_patch_signals(
            signals_json, alloc, max_frame_bytes, only_if_missing, event_id
        )
    except html_err:
        handle^.abort()
        raise html_err^
    return handle^.send_chunk[C, B, E, R, cont](
        construction, native_error, frame^, capture^
    )


def finish_datastar_sse[
    phase: Int,
    //,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
](
    var handle: HttpResponseHandle[phase, False, True],
    construction: EffectConstruction[E, R],
    native_error: def(AsgiError) thin -> E,
    var final_frame: AsgiBytes = AsgiBytes.empty(),
) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R] where (
    phase == HttpPhase.started or phase == HttpPhase.body_streaming
):
    """Finish a Datastar SSE stream cleanly (`more_body=False`) transitioning to `HttpPhase.complete`.
    """
    return handle^.finish_body[E, R](construction, native_error, final_frame^)
