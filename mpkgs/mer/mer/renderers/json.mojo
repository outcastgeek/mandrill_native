"""Typed `effect.schema` JSON renderer (`JsonRenderer[S]`, renderer name `"json"`) for `@mpkgs/mer`.

Delegates **100% directly** to `effect_server_web.json_schema` (`encode_json_with_schema_output`,
`encode_json_with_schema_bytes`, `encode_json_with_schema_string`, `json_output_to_asgi_bytes`,
`default_web_writer_policy`) over consumer-owned `PreparedMemory` and `RegionAllocator`.
Zero hand-concatenated JSON, zero magic caps, and zero silent clamps.
"""

from effect import MemoryError, PreparedMemory, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from effect.encoding.owned import EncodingBytes
from effect.schema.codec import JsonWritingCodec
from effect.schema.writer_state import JsonWriterPolicy
from asgi import AsgiBytes
from effect_server_web import (
    default_web_writer_policy,
    encode_json_with_schema_bytes,
    encode_json_with_schema_output,
    encode_json_with_schema_string,
    json_output_to_asgi_bytes,
)
from ..events import MerRenderGlobals
from ..http import (
    MER_CT_APPLICATION_JSON,
    MerError,
    MerJsonWritable,
    MerResponse,
    render_writable_json,
    rfc8259_max_depth_for_bytes,
)
from .registry import MerRenderer


comptime RENDERER_NAME_JSON: StaticString = StaticString("json")


struct JsonRenderer[S: JsonWritingCodec](MerRenderer, Movable):
    """Built-in Pyramid `"json"` renderer (`application/json; charset=utf-8`) backed by `effect.schema`.

    Accepts any `S: JsonWritingCodec` — including both move-only `EffectJsonSchema`
    `RecordCodec`s and copyable scalar/custom codecs — and enforces the consumer's
    `JsonWriterPolicy` and per-render `max_bytes` strictly without silent clamping.
    """

    comptime RendererName: StaticString = RENDERER_NAME_JSON
    comptime Value = Self.S.A

    var schema: Self.S
    var writer_policy: JsonWriterPolicy
    var control_memory: Optional[PreparedMemory]
    var status_code: UInt16

    def __init__(
        out self,
        var schema: Self.S,
        writer_policy: JsonWriterPolicy,
        var control_memory: Optional[PreparedMemory] = None,
        status_code: UInt16 = UInt16(200),
    ) raises MerError[NoneType]:
        try:
            writer_policy.validate()
        except mem_err:
            _ = schema^
            _ = control_memory^
            raise MerError[NoneType].config(
                String(
                    "JsonRenderer writer_policy requires strictly positive"
                    " bytes and depth: "
                )
                + String(mem_err)
            )
        self.schema = schema^
        self.writer_policy = writer_policy
        self.control_memory = control_memory^
        self.status_code = status_code

    @staticmethod
    def with_max_depth(
        var schema: Self.S,
        max_bytes: Int,
        max_depth: Int,
        var control_memory: Optional[PreparedMemory] = None,
        status_code: UInt16 = UInt16(200),
    ) raises MerError[NoneType] -> Self:
        """Construct a `JsonRenderer` with explicit `(max_bytes, max_depth)` via `default_web_writer_policy`.
        """
        return Self(
            schema^,
            default_web_writer_policy(max_bytes, max_depth),
            control_memory^,
            status_code=status_code,
        )

    @staticmethod
    def for_budget(
        var schema: Self.S,
        max_bytes: Int,
        var control_memory: Optional[PreparedMemory] = None,
        status_code: UInt16 = UInt16(200),
    ) raises MerError[NoneType] -> Self:
        """Construct a `JsonRenderer` sized for `max_bytes` with the exact RFC 8259 nesting bound.
        """
        if max_bytes <= 0:
            _ = schema^
            _ = control_memory^
            raise MerError[NoneType].config(
                String("JsonRenderer max_bytes must be strictly positive")
            )
        return Self(
            schema^,
            default_web_writer_policy(
                max_bytes, rfc8259_max_depth_for_bytes(max_bytes)
            ),
            control_memory^,
            status_code=status_code,
        )

    def policy(self) -> JsonWriterPolicy:
        return self.writer_policy

    def default_content_type(self) -> StaticString:
        return MER_CT_APPLICATION_JSON

    def render(
        self,
        value: Self.Value,
        globals: MerRenderGlobals,
        alloc: RegionAllocator,
        max_bytes: Int,
    ) raises MerError[NoneType] -> MerResponse:
        _ = globals
        if max_bytes <= 0:
            raise MerError[NoneType].config(
                String("JsonRenderer max_bytes must be strictly positive")
            )
        try:
            self.writer_policy.validate()
        except mem_err:
            raise MerError[NoneType].config(
                String("JsonRenderer writer_policy is invalid: ")
                + String(mem_err)
            )

        var encoded: EncodingBytes
        try:
            if case .some(ref ctrl) = self.control_memory:
                encoded = encode_json_with_schema_output(
                    self.schema, value, ctrl, self.writer_policy
                )
            else:
                encoded = encode_json_with_schema_output(
                    self.schema, value, alloc.memory(), self.writer_policy
                )
        except web_err:
            raise MerError[NoneType].from_web(web_err)

        var encoded_len = len(encoded.as_slice())
        if encoded_len > max_bytes:
            _ = encoded^
            raise MerError[NoneType].from_memory(
                MemoryError(MemoryError.ValueTooLarge, encoded_len, max_bytes)
            )

        var body: AsgiBytes
        try:
            body = json_output_to_asgi_bytes(encoded, alloc)
        except web_err:
            _ = encoded^
            raise MerError[NoneType].from_web(web_err)
        _ = encoded^
        return MerResponse.json_bytes(body^, status_code=self.status_code)


def render_schema_json[
    S: JsonWritingCodec
](
    schema: S,
    value: S.A,
    alloc: RegionAllocator,
    max_bytes: Int,
    max_depth: Optional[Int] = None,
    status_code: UInt16 = UInt16(200),
) raises MerError[NoneType] -> MerResponse:
    """Convenience helper encoding `value` with `schema` straight into a zero-copy JSON `MerResponse`.

    Uses explicit `max_depth` when provided, or the exact RFC 8259 grammatical ceiling
    `(max_bytes // 2) + 1` when omitted. Zero silent clamps and zero hand-concatenated JSON.
    """
    if max_bytes <= 0:
        raise MerError[NoneType].config(
            String("render_schema_json max_bytes must be strictly positive")
        )
    var depth: Int
    if case .some(d) = max_depth:
        if d <= 0:
            raise MerError[NoneType].config(
                String("render_schema_json max_depth must be strictly positive")
            )
        depth = d
    else:
        depth = rfc8259_max_depth_for_bytes(max_bytes)

    var writer_policy = default_web_writer_policy(max_bytes, depth)
    var body: AsgiBytes
    try:
        body = encode_json_with_schema_bytes(
            schema, value, alloc.memory(), alloc, writer_policy
        )
    except web_err:
        raise MerError[NoneType].from_web(web_err)
    return MerResponse.json_bytes(body^, status_code=status_code)


def render_schema_json_with_policy[
    S: JsonWritingCodec
](
    schema: S,
    value: S.A,
    control_memory: PreparedMemory,
    alloc: RegionAllocator,
    writer_policy: JsonWriterPolicy,
    status_code: UInt16 = UInt16(200),
) raises MerError[NoneType] -> MerResponse:
    """Encode `value` with separate `control_memory` and payload `alloc` under an explicit `JsonWriterPolicy`.
    """
    try:
        writer_policy.validate()
    except mem_err:
        raise MerError[NoneType].config(
            String("render_schema_json_with_policy invalid writer_policy: ")
            + String(mem_err)
        )
    var body: AsgiBytes
    try:
        body = encode_json_with_schema_bytes(
            schema, value, control_memory, alloc, writer_policy
        )
    except web_err:
        raise MerError[NoneType].from_web(web_err)
    return MerResponse.json_bytes(body^, status_code=status_code)


def render_schema_json_string[
    S: JsonWritingCodec
](
    schema: S,
    value: S.A,
    control_memory: PreparedMemory,
    writer_policy: JsonWriterPolicy,
) raises MerError[NoneType] -> String:
    """Encode a typed `effect.schema` value into a validated RFC 8259 JSON `String` via `effect_server_web`.
    """
    try:
        writer_policy.validate()
    except mem_err:
        raise MerError[NoneType].config(
            String("render_schema_json_string invalid writer_policy: ")
            + String(mem_err)
        )
    try:
        return encode_json_with_schema_string(
            schema, value, control_memory, writer_policy
        )
    except web_err:
        raise MerError[NoneType].from_web(web_err)


struct JsonWritableRenderer[T: MerJsonWritable](
    Copyable, ImplicitlyCopyable, MerRenderer, Movable, UnsafeAuditedCapture
):
    """Built-in Pyramid `"json"` renderer (`application/json; charset=utf-8`) over any
    `MerJsonWritable` value backed directly by `effect.schema.JsonWriter`.
    """

    comptime RendererName: StaticString = RENDERER_NAME_JSON
    comptime Value = Self.T

    var status_code: UInt16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, status_code: UInt16 = UInt16(200)):
        self.status_code = status_code

    def default_content_type(self) -> StaticString:
        return MER_CT_APPLICATION_JSON

    def render(
        self,
        value: Self.Value,
        globals: MerRenderGlobals,
        alloc: RegionAllocator,
        max_bytes: Int,
    ) raises MerError[NoneType] -> MerResponse:
        _ = globals
        return render_writable_json[Self.T, NoneType](
            value,
            alloc.memory(),
            alloc,
            max_bytes,
            status_code=self.status_code,
        )
