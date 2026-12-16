"""Tier C (Core): Pure `mpkgs/effect` regional HTML rendering (zero ASGI/HTTP dependency).

Measures exact UTF-8 byte lengths before reserving ONE exact-fit `RegionAllocation` from
the consumer's `RegionAllocator`, enforcing consumer-supplied `max_bytes` with zero hidden
heap allocations and zero default budgets.
"""

from effect import (
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    HasMemory,
    MemoryError,
    RegionAllocation,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .elements import HtmlNode
from .sink import HtmlError, HtmlSink


trait HasHtmlMemory(HasMemory):
    """Optional capability trait supplying a consumer-owned `RegionAllocator` for standalone HTML rendering.
    """

    def html_allocator(ref self) -> ref[self] RegionAllocator:
        ...


@inline(.always)
def measure_html[
    Node: HtmlNode
](node: Node, max_bytes: Int) raises HtmlError -> Int:
    """Run all HTML security checks and return exact rendered UTF-8 byte length (<= `max_bytes`).
    """
    var sink = HtmlSink[MutUntrackedOrigin].measuring(max_bytes)
    node.emit_node(sink)
    return sink.finish()


@inline(.always)
def render_to_span[
    Node: HtmlNode, origin: MutOrigin
](node: Node, buf: Span[mut=True, UInt8, origin]) raises HtmlError -> Int:
    """Single-pass zero-allocation render straight into a consumer-supplied mutable byte span.
    """
    var sink = HtmlSink(buf)
    node.emit_node(sink)
    return sink.finish()


@inline(.always)
def render_to_allocation[
    Node: HtmlNode
](
    node: Node, alloc: RegionAllocator, max_bytes: Int
) raises HtmlError -> RegionAllocation:
    """Render `node` into ONE exact-fit `RegionAllocation` from consumer's `RegionAllocator`.

    Enforces `max_bytes` and all security checks before reserving regional storage so
    oversized or malicious inputs consume zero regional slots.
    """
    var needed = measure_html(node, max_bytes)
    var region_alloc: RegionAllocation
    try:
        region_alloc = alloc.allocate_bytes(needed, 1)
    except mem_err:
        raise HtmlError.memory(mem_err)
    if needed > 0:
        var sink = HtmlSink(region_alloc.mutable_span())
        node.emit_node(sink)
        _ = sink.finish()
    return region_alloc^


@inline(.always)
def measure_split_html[
    Node: HtmlNode
](
    node: Node, max_prefix_bytes: Int, max_suffix_bytes: Int
) raises HtmlError -> Tuple[Int, Int]:
    """Validate and measure `(prefix_bytes, suffix_bytes)` of one complete `HtmlNode` tree split at `StreamOutletNode`.

    Rejects missing (`0`) or duplicate (`> 1`) outlets, security breakouts, and byte-cap
    overflows across BOTH halves before allocating any regional memory.
    """
    var prefix_sink = HtmlSink[MutUntrackedOrigin].measuring_prefix(
        max_prefix_bytes
    )
    node.emit_node(prefix_sink)
    var prefix_len = prefix_sink.finish_split()

    var suffix_sink = HtmlSink[MutUntrackedOrigin].measuring_suffix(
        max_suffix_bytes
    )
    node.emit_node(suffix_sink)
    var suffix_len = suffix_sink.finish_split()
    return (prefix_len, suffix_len)


@inline(.always)
def render_split_allocations[
    Node: HtmlNode
](
    node: Node,
    alloc: RegionAllocator,
    max_prefix_bytes: Int,
    max_suffix_bytes: Int,
) raises HtmlError -> Tuple[RegionAllocation, RegionAllocation]:
    """Render one complete `HtmlNode` tree split at `StreamOutletNode` into exact-fit `(prefix, suffix)` `RegionAllocation`s.
    """
    var prefix_len, suffix_len = measure_split_html(
        node, max_prefix_bytes, max_suffix_bytes
    )
    var prefix_alloc: RegionAllocation
    try:
        prefix_alloc = alloc.allocate_bytes(prefix_len, 1)
    except mem_err:
        raise HtmlError.memory(mem_err)
    var suffix_alloc: RegionAllocation
    try:
        suffix_alloc = alloc.allocate_bytes(suffix_len, 1)
    except mem_err:
        _ = prefix_alloc^
        raise HtmlError.memory(mem_err)
    if prefix_len > 0:
        var psink = HtmlSink.prefix(prefix_alloc.mutable_span())
        node.emit_node(psink)
        _ = psink.finish_split()
    if suffix_len > 0:
        var ssink = HtmlSink.suffix(suffix_alloc.mutable_span())
        node.emit_node(ssink)
        _ = ssink.finish_split()
    return (prefix_alloc^, suffix_alloc^)


struct _RenderAllocCapture[Node: HtmlNode & UnsafeAuditedCapture](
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


def _exec_render_alloc[
    Node: HtmlNode & UnsafeAuditedCapture,
    E: Movable & Deinitable,
    R: HasHtmlMemory & Deinitable,
    on_html_error: def(var HtmlError) thin -> E,
](cap: _RenderAllocCapture[Node], mut env: R) -> Exit[RegionAllocation, E]:
    try:
        var out = render_to_allocation(
            cap.node, env.html_allocator(), cap.max_bytes
        )
        return Exit[RegionAllocation, E].success(out^)
    except err:
        return Exit[RegionAllocation, E].failure(
            FailureReason[E].expected(on_html_error(err^))
        )


def render_allocation_effect[
    Node: HtmlNode & UnsafeAuditedCapture,
    E: Movable & Deinitable,
    R: HasHtmlMemory & Deinitable,
    on_html_error: def(var HtmlError) thin -> E,
](
    construction: EffectConstruction[E, R],
    var node: Node,
    max_bytes: Int,
) -> Effect[RegionAllocation, E, R]:
    """Lazy `Effect[RegionAllocation, E, R]` rendering an owned/static `HtmlNode` into `HasHtmlMemory`.
    """
    return Effect[RegionAllocation, E, R].leaf_reason_with_storage[
        _RenderAllocCapture[Node],
        _exec_render_alloc[Node, E, R, on_html_error],
    ](construction, _RenderAllocCapture[Node](node^, max_bytes))


struct _RenderEnvAllocCapture[C: Movable & Deinitable](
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


def _exec_render_env_alloc[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasHtmlMemory & Deinitable,
    render: def(
        C, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> RegionAllocation,
    on_html_error: def(var HtmlError) thin -> E,
](cap: _RenderEnvAllocCapture[C], mut env: R) -> Exit[RegionAllocation, E]:
    try:
        var out = render(cap.ctx, env, env.html_allocator(), cap.max_bytes)
        return Exit[RegionAllocation, E].success(out^)
    except err:
        return Exit[RegionAllocation, E].failure(
            FailureReason[E].expected(on_html_error(err^))
        )


def render_allocation_with_env_effect[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasHtmlMemory & Deinitable,
    render: def(
        C, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> RegionAllocation,
    on_html_error: def(var HtmlError) thin -> E,
](
    construction: EffectConstruction[E, R],
    var capture: C,
    max_bytes: Int,
) -> Effect[RegionAllocation, E, R]:
    """Lazy `Effect` rendering request-dependent HTML using `R` into `HasHtmlMemory`.
    """
    return Effect[RegionAllocation, E, R].leaf_reason_with_storage[
        _RenderEnvAllocCapture[C],
        _exec_render_env_alloc[C, E, R, render, on_html_error],
    ](construction, _RenderEnvAllocCapture[C](capture^, max_bytes))
