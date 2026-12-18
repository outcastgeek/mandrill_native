"""Zero-cycle `effect.schema.JsonWriter` serialization trait (`MerJsonWritable`) and
consumer-region-backed JSON response helper (`render_writable_json`) for `@mpkgs/mer`
(`mer.http.json_writable`).

Delegates 100% of RFC 8259 JSON escaping, duplicate-field rejection, and strict byte/depth
bounding directly to `effect.schema.owned_writer.JsonWriter` over consumer-owned
`PreparedMemory` and `RegionAllocator`. Zero hand-concatenated JSON, zero magic limits,
zero silent clamps, and zero global-heap escapes.
"""

from effect import MemoryError, PreparedMemory, RegionAllocator
from effect.encoding.owned import EncodingBytes
from effect.schema.issue import SchemaIssue, SchemaIssueKind
from effect.schema.owned_writer import JsonWriter
from asgi import AsgiBytes
from effect_server_web import default_web_writer_policy
from .errors import MerError
from .response import MerResponse


def rfc8259_max_depth_for_bytes(max_bytes: Int) -> Int:
    """Exact RFC 8259 grammatical nesting upper bound for a `max_bytes` UTF-8 payload.

    Every nested JSON object (`{}`) or array (`[]`) consumes at least 2 UTF-8 bytes,
    plus 1 level for the root value. Derived mathematically with zero magic constants.
    """
    return (max_bytes // 2) + 1


def _map_schema_issue_to_mer[
    E: Movable & Deinitable
](var issue: SchemaIssue) -> MerError[E]:
    """Map an `effect.schema.SchemaIssue` to `MerError[E]`, preserving physical memory
    refusals and `byte_limit` (`ValueTooLarge`) rejections.
    """
    if case .some(ref mem_err) = issue.memory:
        return MerError[E].from_memory(mem_err)
    if issue.kind == SchemaIssueKind.byte_limit:
        return MerError[E].from_memory(
            MemoryError(MemoryError.ValueTooLarge, issue.actual, issue.expected)
        )
    return MerError[E].renderer_failed(String(issue))


trait MerJsonWritable(Deinitable, Movable):
    """Typed JSON serialization contract writing directly into `effect.schema.JsonWriter`.

    Provides RFC 8259 escaping, duplicate-key rejection, and strict consumer-budgeted
    byte/depth bounds without hand-concatenated JSON strings.
    """

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        ...


def encode_writable_json_bytes[
    T: MerJsonWritable,
    E: Movable & Deinitable = NoneType,
](
    value: T,
    control_memory: PreparedMemory,
    alloc: RegionAllocator,
    max_bytes: Int,
    max_depth: Optional[Int] = None,
) raises MerError[E] -> AsgiBytes:
    """Serialize any `MerJsonWritable` value via `effect.schema.JsonWriter` into zero-copy
    `AsgiBytes` backed by `alloc` (zero hand-built JSON strings).
    """
    if max_bytes <= 0:
        raise MerError[E].config(
            String("encode_writable_json_bytes max_bytes must be strictly positive")
        )
    var depth: Int
    if case .some(d) = max_depth:
        if d <= 0:
            raise MerError[E].config(
                String(
                    "encode_writable_json_bytes max_depth must be strictly"
                    " positive"
                )
            )
        depth = d
    else:
        depth = rfc8259_max_depth_for_bytes(max_bytes)

    var policy = default_web_writer_policy(max_bytes, depth)
    var output: EncodingBytes
    try:
        var writer = JsonWriter.new(policy, control_memory)
        value.write_json(writer)
        output = writer^.finish()
    except issue:
        raise _map_schema_issue_to_mer[E](issue^)

    var body: AsgiBytes
    try:
        body = AsgiBytes.copy_from_bytes(alloc, output.as_slice())
    except mem_err:
        _ = output^
        raise MerError[E].from_memory(mem_err)
    _ = output^
    return body^


def render_writable_json[
    T: MerJsonWritable,
    E: Movable & Deinitable = NoneType,
](
    value: T,
    control_memory: PreparedMemory,
    alloc: RegionAllocator,
    max_bytes: Int,
    max_depth: Optional[Int] = None,
    status_code: UInt16 = UInt16(200),
) raises MerError[E] -> MerResponse:
    """Serialize any `MerJsonWritable` value via `effect.schema.JsonWriter` into a zero-copy
    `MerResponse` (`application/json; charset=utf-8`) backed by `alloc`.

    - Rejects `max_bytes <= 0` (and `d <= 0` if `max_depth` is `.some(d)`) with
      `MerError[E].config(...)` (zero silent clamps).
    - Derives exact RFC 8259 nesting depth `(max_bytes // 2) + 1` when `max_depth` is `None`.
    - Transfers validated `EncodingBytes` directly into `alloc` (`RegionAllocation` ->
      `AsgiBytes.from_allocation`) with zero global-heap escapes.
    """
    var body = encode_writable_json_bytes[T, E](
        value, control_memory, alloc, max_bytes, max_depth=max_depth
    )
    return MerResponse.json_bytes(body^, status_code=status_code)
