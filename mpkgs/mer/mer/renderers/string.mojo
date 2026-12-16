"""Plain-text UTF-8 renderer (`StringRenderer`, renderer name `"string"`) for `@mpkgs/mer`.

Validates consumer-supplied `max_bytes > 0` and exact UTF-8 byte length `<= max_bytes`
BEFORE reserving ONE exact-fit regional `RegionAllocation` -> zero-copy `AsgiBytes` ->
`MerResponse.bytes(...)`. Zero leaks, zero silent clamps, zero slots consumed on overflow.
"""

from std.memory import unsafe_memcpy
from effect import MemoryError, RegionAllocation, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiBytes
from ..events import MerRenderGlobals
from ..http import MER_CT_TEXT_PLAIN, MerError, MerResponse
from .registry import MerRenderer


comptime RENDERER_NAME_STRING: StaticString = StaticString("string")


def render_string_span_response(
    raw: Span[mut=False, UInt8, _],
    alloc: RegionAllocator,
    max_bytes: Int,
    content_type: StaticString = MER_CT_TEXT_PLAIN,
    status_code: UInt16 = UInt16(200),
) raises MerError[NoneType] -> MerResponse:
    """Render UTF-8 byte span into ONE exact-fit regional `RegionAllocation` -> `AsgiBytes` -> `MerResponse`.
    """
    if max_bytes <= 0:
        raise MerError[NoneType].config(
            String("StringRenderer max_bytes must be strictly positive")
        )
    var n = len(raw)
    if n > max_bytes:
        raise MerError[NoneType].from_memory(
            MemoryError(MemoryError.ValueTooLarge, n, max_bytes)
        )
    if n == 0:
        return MerResponse.bytes(
            AsgiBytes.empty(),
            content_type=String(content_type),
            status_code=status_code,
        )
    var region_alloc: RegionAllocation
    try:
        region_alloc = alloc.allocate_bytes(n, 1)
    except mem_err:
        raise MerError[NoneType].from_memory(mem_err)
    unsafe_memcpy(
        dest=region_alloc.mutable_span().unsafe_ptr(),
        src=raw.unsafe_ptr(),
        count=n,
    )
    var body: AsgiBytes
    try:
        body = AsgiBytes.from_allocation(alloc, region_alloc^)
    except mem_err:
        raise MerError[NoneType].from_memory(mem_err)
    return MerResponse.bytes(
        body^,
        content_type=String(content_type),
        status_code=status_code,
    )


def render_string_response(
    value: String,
    alloc: RegionAllocator,
    max_bytes: Int,
    content_type: StaticString = MER_CT_TEXT_PLAIN,
    status_code: UInt16 = UInt16(200),
) raises MerError[NoneType] -> MerResponse:
    """Render a UTF-8 `String` into ONE exact-fit regional `AsgiBytes` `MerResponse`.
    """
    return render_string_span_response(
        value.as_bytes(),
        alloc,
        max_bytes,
        content_type=content_type,
        status_code=status_code,
    )


struct StringRenderer(
    Copyable, ImplicitlyCopyable, MerRenderer, Movable, UnsafeAuditedCapture
):
    """Built-in Pyramid `"string"` renderer (`text/plain; charset=utf-8`)."""

    comptime RendererName: StaticString = RENDERER_NAME_STRING
    comptime Value = String

    var content_type: StaticString
    var status_code: UInt16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        content_type: StaticString = MER_CT_TEXT_PLAIN,
        status_code: UInt16 = UInt16(200),
    ):
        self.content_type = content_type
        self.status_code = status_code

    def default_content_type(self) -> StaticString:
        return self.content_type

    def render(
        self,
        value: Self.Value,
        globals: MerRenderGlobals,
        alloc: RegionAllocator,
        max_bytes: Int,
    ) raises MerError[NoneType] -> MerResponse:
        _ = globals
        return render_string_span_response(
            value.as_bytes(),
            alloc,
            max_bytes,
            content_type=self.content_type,
            status_code=self.status_code,
        )
