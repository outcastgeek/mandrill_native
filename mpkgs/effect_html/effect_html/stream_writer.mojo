"""Tier C (ASGI): Single-tree split rendering and linear multi-chunk HTML streaming.

Eliminates manual partial-HTML strings (`"</body></html>"`) by splitting ONE complete,
statically balanced `HtmlNode` tree around `h.stream_outlet()` into exact-fit
`(prefix_bytes, suffix_bytes)` before committing HTTP `200`, then streaming any number
of typed `HtmlNode` chunks over linear `HttpResponseHandle`.
"""

from std.builtin.rebind import rebind_var
from effect import (
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    MemoryError,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    AsgiBytes,
    AsgiError,
    CAsgiSlice,
    HTTP_DONE,
    HTTP_STREAMING,
    HTTP_UNSTARTED,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HeaderBuf,
    HttpResponseHandle,
)
from .effect import render_split_allocations
from .elements import HtmlNode
from .sink import HtmlError


def render_split_html[
    PageNode: HtmlNode
](
    page: PageNode,
    alloc: RegionAllocator,
    max_prefix_bytes: Int,
    max_suffix_bytes: Int,
) raises HtmlError -> Tuple[AsgiBytes, AsgiBytes]:
    """Split one complete `page` at `h.stream_outlet()` into exact-fit zero-copy `(prefix, suffix)` `AsgiBytes`.

    Validates `outlet_count == 1`, all escaping/breakout checks, and both byte caps
    before reserving regional memory.
    """
    var prefix_alloc, suffix_alloc = render_split_allocations(
        page, alloc, max_prefix_bytes, max_suffix_bytes
    )
    var prefix_bytes: AsgiBytes
    if len(prefix_alloc) == 0:
        _ = prefix_alloc^
        prefix_bytes = AsgiBytes.empty()
    else:
        try:
            prefix_bytes = AsgiBytes.from_allocation(alloc, prefix_alloc^)
        except mem_err:
            _ = suffix_alloc^
            raise HtmlError.memory(mem_err)
    var suffix_bytes: AsgiBytes
    if len(suffix_alloc) == 0:
        _ = suffix_alloc^
        suffix_bytes = AsgiBytes.empty()
    else:
        try:
            suffix_bytes = AsgiBytes.from_allocation(alloc, suffix_alloc^)
        except mem_err:
            _ = prefix_bytes^
            raise HtmlError.memory(mem_err)
    return (prefix_bytes^, suffix_bytes^)


def start_html_stream[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
](
    var handle: HttpResponseHandle[HTTP_UNSTARTED, False, True],
    construction: EffectConstruction[E, R],
    native_error: def(AsgiError) thin -> E,
    content_language: StaticString = StaticString(""),
    vary: StaticString = StaticString(""),
) -> Effect[HttpResponseHandle[HTTP_STREAMING, False, True], E, R]:
    """Commit `200 text/html; charset=utf-8` + `cache-control: no-cache` (plus optional static
    `content-language` and `vary` headers) on a linear `HttpResponseHandle`.
    """
    var headers = HeaderBuf[4]()
    _ = headers.push_static["content-type", "text/html; charset=utf-8"]()
    _ = headers.push_static["cache-control", "no-cache"]()
    if len(content_language.as_bytes()) > 0:
        _ = headers.push_raw(
            CAsgiSlice.from_static("content-language"),
            CAsgiSlice.from_static(content_language),
        )
    if len(vary.as_bytes()) > 0:
        _ = headers.push_raw(
            CAsgiSlice.from_static("vary"),
            CAsgiSlice.from_static(vary),
        )
    return rebind_var[
        Effect[HttpResponseHandle[HTTP_STREAMING, False, True], E, R]
    ](handle^.start[200, False, E, R, 4](construction, native_error, headers))


def send_html_chunk[
    Node: HtmlNode,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
](
    var handle: HttpResponseHandle[HTTP_STREAMING, False, True],
    construction: EffectConstruction[E, R],
    native_error: def(AsgiError) thin -> E,
    node: Node,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> Effect[
    HttpResponseHandle[HTTP_STREAMING, False, True], E, R
]:
    """Render `node` into ONE exact-fit `AsgiBytes` chunk and flush it (`more_body=True`).
    """
    from .asgi import render_html_bytes

    var chunk = render_html_bytes(node, alloc, max_bytes)
    return handle^.send_chunk[E, R](construction, native_error, chunk^)


def finish_html_bytes[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
](
    var handle: HttpResponseHandle[HTTP_STREAMING, False, True],
    construction: EffectConstruction[E, R],
    native_error: def(AsgiError) thin -> E,
    var suffix_bytes: AsgiBytes = AsgiBytes.empty(),
) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R]:
    """Flush final `suffix_bytes` and complete the linear `HttpResponseHandle` (`HTTP_DONE`).
    """
    return handle^.finish_body[E, R](construction, native_error, suffix_bytes^)


def finish_html_stream[
    Node: HtmlNode,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
](
    var handle: HttpResponseHandle[HTTP_STREAMING, False, True],
    construction: EffectConstruction[E, R],
    native_error: def(AsgiError) thin -> E,
    node: Node,
    alloc: RegionAllocator,
    max_bytes: Int,
) raises HtmlError -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R]:
    """Render a final `HtmlNode` chunk and complete the linear `HttpResponseHandle` (`HTTP_DONE`).
    """
    from .asgi import render_html_bytes

    var tail = render_html_bytes(node, alloc, max_bytes)
    return handle^.finish_body[E, R](construction, native_error, tail^)


# ---------------------------------------------------------------------------
# Single-tree progressive streaming with 1 async slot (zero partial HTML)
# ---------------------------------------------------------------------------


struct _SplitPrefixCap[
    SlotVal: Movable & Deinitable,
    SlotCtx: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var prefix_bytes: AsgiBytes
    var suffix_bytes: AsgiBytes
    var max_slot_bytes: Int
    var slot_effect: Effect[Self.SlotVal, Self.E, Self.R]
    var slot_ctx: Self.SlotCtx

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.SlotVal]()
        require_owned_capture[Self.SlotCtx]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var prefix_bytes: AsgiBytes,
        var suffix_bytes: AsgiBytes,
        max_slot_bytes: Int,
        var slot_effect: Effect[Self.SlotVal, Self.E, Self.R],
        var slot_ctx: Self.SlotCtx,
    ):
        self.prefix_bytes = prefix_bytes^
        self.suffix_bytes = suffix_bytes^
        self.max_slot_bytes = max_slot_bytes
        self.slot_effect = slot_effect^
        self.slot_ctx = slot_ctx^

    def into_parts(
        deinit self,
    ) -> Tuple[
        AsgiBytes,
        AsgiBytes,
        Int,
        Effect[Self.SlotVal, Self.E, Self.R],
        Self.SlotCtx,
    ]:
        return (
            self.prefix_bytes^,
            self.suffix_bytes^,
            self.max_slot_bytes,
            self.slot_effect^,
            self.slot_ctx^,
        )


struct _SplitAfterPrefixCap[
    SlotVal: Movable & Deinitable,
    SlotCtx: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var suffix_bytes: AsgiBytes
    var max_slot_bytes: Int
    var slot_effect: Effect[Self.SlotVal, Self.E, Self.R]
    var slot_ctx: Self.SlotCtx

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.SlotVal]()
        require_owned_capture[Self.SlotCtx]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var suffix_bytes: AsgiBytes,
        max_slot_bytes: Int,
        var slot_effect: Effect[Self.SlotVal, Self.E, Self.R],
        var slot_ctx: Self.SlotCtx,
    ):
        self.suffix_bytes = suffix_bytes^
        self.max_slot_bytes = max_slot_bytes
        self.slot_effect = slot_effect^
        self.slot_ctx = slot_ctx^

    def into_parts(
        deinit self,
    ) -> Tuple[
        AsgiBytes, Int, Effect[Self.SlotVal, Self.E, Self.R], Self.SlotCtx
    ]:
        return (
            self.suffix_bytes^,
            self.max_slot_bytes,
            self.slot_effect^,
            self.slot_ctx^,
        )


struct _SplitRenderCap[SlotCtx: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var handle: HttpResponseHandle[HTTP_STREAMING, False, True]
    var suffix_bytes: AsgiBytes
    var max_slot_bytes: Int
    var slot_ctx: Self.SlotCtx

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.SlotCtx]()

    def __init__(
        out self,
        var handle: HttpResponseHandle[HTTP_STREAMING, False, True],
        var suffix_bytes: AsgiBytes,
        max_slot_bytes: Int,
        var slot_ctx: Self.SlotCtx,
    ):
        self.handle = handle^
        self.suffix_bytes = suffix_bytes^
        self.max_slot_bytes = max_slot_bytes
        self.slot_ctx = slot_ctx^

    def into_parts(
        deinit self,
    ) -> Tuple[
        HttpResponseHandle[HTTP_STREAMING, False, True],
        AsgiBytes,
        Int,
        Self.SlotCtx,
    ]:
        return (
            self.handle^,
            self.suffix_bytes^,
            self.max_slot_bytes,
            self.slot_ctx^,
        )


def _split_finish_suffix[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var suffix_bytes: AsgiBytes,
    var handle: HttpResponseHandle[HTTP_STREAMING, False, True],
    mut env: R,
) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R]:
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        return Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R].refused(
            mem_err^, on_memory
        )
    return handle^.finish_body[E, R](c, native_error, suffix_bytes^)


def _split_after_slot_val[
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
    var cap: _SplitRenderCap[SlotCtx],
    var slot_val: SlotVal,
    mut env: R,
) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R]:
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        return Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R].refused(
            mem_err^, on_memory
        )
    var handle, suffix_bytes, max_slot_bytes, slot_ctx = cap^.into_parts()
    var slot_bytes: AsgiBytes
    try:
        slot_bytes = render_slot(
            slot_ctx,
            slot_val^,
            env,
            env.asgi_payload_allocator(),
            max_slot_bytes,
        )
    except html_err:
        _ = suffix_bytes^
        return Effect[
            HttpResponseHandle[HTTP_DONE, False, True], E, R
        ].fail_once[on_memory](on_html_error(html_err^), c.memory())
    return handle^.send_chunk[E, R](
        c, native_error, slot_bytes^
    ).flat_map_once_with_storage[
        AsgiBytes,
        HttpResponseHandle[HTTP_DONE, False, True],
        _split_finish_suffix[E, R, native_error, on_memory],
    ](
        c, suffix_bytes^
    )


def _split_after_prefix[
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
    var cap: _SplitAfterPrefixCap[SlotVal, SlotCtx, E, R],
    var handle: HttpResponseHandle[HTTP_STREAMING, False, True],
    mut env: R,
) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R]:
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        return Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R].refused(
            mem_err^, on_memory
        )
    var suffix_bytes, max_slot_bytes, slot_effect, slot_ctx = cap^.into_parts()
    return slot_effect^.flat_map_once_with_storage[
        _SplitRenderCap[SlotCtx],
        HttpResponseHandle[HTTP_DONE, False, True],
        _split_after_slot_val[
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
        _SplitRenderCap[SlotCtx](
            handle^, suffix_bytes^, max_slot_bytes, slot_ctx^
        ),
    )


def _split_after_start[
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
    var cap: _SplitPrefixCap[SlotVal, SlotCtx, E, R],
    var handle: HttpResponseHandle[HTTP_STREAMING, False, True],
    mut env: R,
) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R]:
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        return Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R].refused(
            mem_err^, on_memory
        )
    var (
        prefix_bytes,
        suffix_bytes,
        max_slot_bytes,
        slot_effect,
        slot_ctx,
    ) = (
        cap^.into_parts()
    )
    return handle^.send_chunk[E, R](
        c, native_error, prefix_bytes^
    ).flat_map_once_with_storage[
        _SplitAfterPrefixCap[SlotVal, SlotCtx, E, R],
        HttpResponseHandle[HTTP_DONE, False, True],
        _split_after_prefix[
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
        _SplitAfterPrefixCap[SlotVal, SlotCtx, E, R](
            suffix_bytes^, max_slot_bytes, slot_effect^, slot_ctx^
        ),
    )


def stream_html_split_with_slot[
    PageNode: HtmlNode,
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
    var handle: HttpResponseHandle[HTTP_UNSTARTED, False, True],
    construction: EffectConstruction[E, R],
    alloc: RegionAllocator,
    max_prefix_bytes: Int,
    max_slot_bytes: Int,
    max_suffix_bytes: Int,
    page: PageNode,
    var slot_effect: Effect[SlotVal, E, R],
    var slot_ctx: SlotCtx,
) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R]:
    """Single-tree progressive SSR: splits ONE complete `page` at `h.stream_outlet()` before HTTP 200.

    `page` may borrow zero-copy `StringSpan`s and needs no manual closing tags or `"</body></html>"`.
    """
    var prefix_bytes: AsgiBytes
    var suffix_bytes: AsgiBytes
    try:
        prefix_bytes, suffix_bytes = render_split_html(
            page, alloc, max_prefix_bytes, max_suffix_bytes
        )
    except html_err:
        return Effect[
            HttpResponseHandle[HTTP_DONE, False, True], E, R
        ].from_exit_once_with_storage(
            construction,
            Exit[HttpResponseHandle[HTTP_DONE, False, True], E].failure(
                FailureReason[E].expected(on_html_error(html_err^))
            ),
        )
    return start_html_stream[E, R](
        handle^, construction, native_error
    ).flat_map_once_with_storage[
        _SplitPrefixCap[SlotVal, SlotCtx, E, R],
        HttpResponseHandle[HTTP_DONE, False, True],
        _split_after_start[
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
        construction,
        _SplitPrefixCap[SlotVal, SlotCtx, E, R](
            prefix_bytes^,
            suffix_bytes^,
            max_slot_bytes,
            slot_effect^,
            slot_ctx^,
        ),
    )
