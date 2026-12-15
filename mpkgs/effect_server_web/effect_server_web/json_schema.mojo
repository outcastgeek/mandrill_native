"""Effectful Schema JSON HTTP parsing and response encoding built directly on `mpkgs/effect`'s `effect.schema`.

Eliminates manual JSON string concatenation and hand-rolled field scanning:
- Request bodies parse and validate through `effect.schema.JsonParser`, `ParsePolicy`, `ParseContext`,
  and typed `EffectJsonSchema` / `RecordSchemaBuilder` codecs inside consumer-owned `PreparedMemory`.
- JSON responses encode through `effect.schema.JsonWriter` + `JsonWriterPolicy` inside consumer-owned
  `PreparedMemory` into `EncodingBytes` and transfer into `AsgiPayloadSegment` (`AsgiBytes`) via
  `asgi_send_http_complete`.
"""

from std.builtin.rebind import rebind_var
from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    MemoryError,
    PreparedMemory,
    RegionAllocator,
)
from effect.encoding.owned import EncodingBytes
from effect.schema.codec import JsonWritingCodec, ValidatingCodec
from effect.schema.context import (
    DuplicateFields,
    ParseContext,
    ParseLimits,
    ParsePolicy,
    SchemaErrorMode,
    SchemaPolicy,
    UnknownFields,
)
from effect.schema.json import (
    JsonParser,
    JsonValue,
    PreparedJsonParserPool,
)
from effect.schema.owned_writer import JsonWriter
from effect.schema.writer import PreparedJsonWriterPool
from effect.schema.writer_state import JsonWriterPolicy
from asgi import (
    AsgiBytes,
    AsgiError,
    HasAsgiRequest,
    HeaderBuf,
    asgi_send_http_complete,
)
from .errors import WEB_ERR_MEMORY, WebError


# Exact JSON nesting depth for `{"error":"..."}`: 1 root object container + 1 scalar value level.
comptime _API_ERROR_JSON_DEPTH = 2


def default_web_parse_policy(
    max_bytes: Int,
    max_depth: Int,
    max_nodes: Int,
    max_collection: Int,
    max_issues: Int,
) raises WebError -> ParsePolicy:
    """Strict RFC 8259 parse policy rejecting duplicate & unknown fields (caller-supplied bounds).
    """
    try:
        return ParsePolicy(
            ParseLimits(
                max_bytes, max_depth, max_nodes, max_collection, max_issues
            ),
            SchemaErrorMode.first(),
            UnknownFields.reject(),
            DuplicateFields.reject(),
        )
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.configuration(String("invalid JSON parse policy limits"))


def permissive_web_parse_policy(
    max_bytes: Int,
    max_depth: Int,
    max_nodes: Int,
    max_collection: Int,
    max_issues: Int,
) raises WebError -> ParsePolicy:
    """RFC 8259 HTTP API parse policy ignoring extra fields while rejecting duplicates (caller-supplied bounds).
    """
    try:
        return ParsePolicy(
            ParseLimits(
                max_bytes, max_depth, max_nodes, max_collection, max_issues
            ),
            SchemaErrorMode.first(),
            UnknownFields.ignore(),
            DuplicateFields.reject(),
        )
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.configuration(String("invalid JSON parse policy limits"))


def default_web_schema_policy(
    parse_policy: ParsePolicy,
    json_depth: Int,
    string_length: Int,
    integer_digits: Int,
    pattern_steps: Int,
) raises WebError -> SchemaPolicy:
    """Explicit caller-configured `SchemaPolicy` wrapping `parse_policy`."""
    try:
        return SchemaPolicy(
            parse_policy,
            json_depth,
            string_length,
            integer_digits,
            pattern_steps,
        )
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.configuration(String("invalid JSON schema policy"))


def default_web_writer_policy(
    max_bytes: Int, max_depth: Int
) -> JsonWriterPolicy:
    """Caller-bounded `JsonWriterPolicy` enforced strictly inside consumer `PreparedMemory`.
    """
    return JsonWriterPolicy(max_bytes, max_depth)


def parse_json_document(
    raw: Span[mut=False, UInt8, _],
    policy: ParsePolicy,
    control_memory: PreparedMemory,
) raises WebError -> JsonValue:
    """Parse raw UTF-8 JSON bytes into a validated regional `JsonValue` via `effect.schema.JsonParser`.
    """
    var parser: JsonParser
    try:
        parser = JsonParser(control_memory)
    except mem_err:
        raise WebError.memory(mem_err)
    try:
        return parser.parse(raw, policy)
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.metadata(String("invalid JSON payload"))


def parse_json_document_pooled(
    pool: PreparedJsonParserPool,
    raw: Span[mut=False, UInt8, _],
    policy: ParsePolicy,
) raises WebError -> JsonValue:
    """Parse raw UTF-8 JSON bytes using a pre-provisioned `effect.schema.PreparedJsonParserPool`.
    """
    try:
        return pool.parse_bytes(raw, policy)
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.metadata(String("invalid JSON payload"))


def parse_json_with_schema[
    Codec: ValidatingCodec,
](
    codec: Codec,
    raw: Span[mut=False, UInt8, _],
    policy: ParsePolicy,
    control_memory: PreparedMemory,
    schema_policy: SchemaPolicy,
) raises WebError -> Codec.A:
    """Parse, decode, and validate a typed `EffectJsonSchema` record from raw JSON request bytes.
    """
    comptime assert (
        Codec.Encoded == JsonValue
    ), "parse_json_with_schema requires a JsonValue codec"
    var doc = parse_json_document(raw, policy, control_memory)
    var ctx: ParseContext
    try:
        ctx = ParseContext(schema_policy, control_memory)
    except mem_err:
        raise WebError.memory(mem_err)
    var doc_ptr = rebind_var[Pointer[Codec.Encoded, origin_of(doc)]](
        Pointer(to=doc)
    )
    try:
        var decoded = codec.decode(doc_ptr[], ctx)
        codec.validate(decoded, ctx)
        return decoded^
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.metadata(String("JSON schema validation failed"))


def encode_json_with_schema_output[
    Codec: JsonWritingCodec,
](
    codec: Codec,
    value: Codec.A,
    control_memory: PreparedMemory,
    writer_policy: JsonWriterPolicy,
) raises WebError -> EncodingBytes:
    """Serialize any `JsonWritingCodec` / `EffectJsonSchema` into regional `EncodingBytes`.
    """
    try:
        var writer = JsonWriter.new(writer_policy, control_memory)
        codec.write_into(value, writer)
        return writer^.finish()
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.metadata(String("JSON schema encode failed"))


def encode_json_with_schema_pooled[
    Codec: JsonWritingCodec,
](
    pool: PreparedJsonWriterPool,
    codec: Codec,
    value: Codec.A,
    writer_policy: JsonWriterPolicy,
) raises WebError -> EncodingBytes:
    """Serialize any `JsonWritingCodec` / `EffectJsonSchema` through `PreparedJsonWriterPool`.
    """
    var writer: JsonWriter
    try:
        writer = pool.admit_buffered(writer_policy)
    except mem_err:
        raise WebError.memory(mem_err)
    try:
        codec.write_into(value, writer)
        return writer^.finish()
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.metadata(String("JSON schema encode failed"))


def json_output_to_asgi_bytes(
    output: EncodingBytes,
    payload_allocator: RegionAllocator,
) raises WebError -> AsgiBytes:
    """Transfer `effect.encoding.owned.EncodingBytes` into consumer's `AsgiPayloadSegment`.
    """
    try:
        return AsgiBytes.copy_from_bytes(payload_allocator, output.as_slice())
    except mem_err:
        raise WebError.memory(mem_err)


def json_output_to_string(output: EncodingBytes) -> String:
    """Materialize validated UTF-8 `EncodingBytes` into an owned `String` (e.g. for `h.script_json`).
    """
    return String(StringSpan(unsafe_from_utf8=output.as_slice()))


def encode_json_with_schema_bytes[
    Codec: JsonWritingCodec,
](
    codec: Codec,
    value: Codec.A,
    control_memory: PreparedMemory,
    payload_allocator: RegionAllocator,
    writer_policy: JsonWriterPolicy,
) raises WebError -> AsgiBytes:
    """Encode a typed `EffectJsonSchema` value straight into `AsgiPayloadSegment` `AsgiBytes`.
    """
    var output = encode_json_with_schema_output(
        codec, value, control_memory, writer_policy
    )
    return json_output_to_asgi_bytes(output, payload_allocator)


def encode_json_with_schema_string[
    Codec: JsonWritingCodec,
](
    codec: Codec,
    value: Codec.A,
    control_memory: PreparedMemory,
    writer_policy: JsonWriterPolicy,
) raises WebError -> String:
    """Encode a typed `EffectJsonSchema` value into a validated RFC 8259 JSON `String`.
    """
    var output = encode_json_with_schema_output(
        codec, value, control_memory, writer_policy
    )
    return json_output_to_string(output)


def send_json_output_effect[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    map_err: def(AsgiError) thin -> E,
    on_mem: def(MemoryError) thin -> E,
](
    c: EffectConstruction[E, R],
    status: UInt16,
    output: EncodingBytes,
    payload_allocator: RegionAllocator,
) -> Effect[NoneType, E, R]:
    """Send `EncodingBytes` as `application/json; charset=utf-8` with `cache-control: no-store`.
    """
    var body: AsgiBytes
    try:
        body = AsgiBytes.copy_from_bytes(payload_allocator, output.as_slice())
    except mem_err:
        return Effect[NoneType, E, R].refused(mem_err^, on_mem)
    var hdrs = HeaderBuf[2]()
    _ = hdrs.push_static["content-type", "application/json; charset=utf-8"]()
    _ = hdrs.push_static["cache-control", "no-store"]()
    return asgi_send_http_complete[E, R, 2](c, map_err, status, hdrs, body^)


def send_schema_json_effect[
    Codec: JsonWritingCodec,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    map_err: def(AsgiError) thin -> E,
    on_mem: def(MemoryError) thin -> E,
](
    c: EffectConstruction[E, R],
    status: UInt16,
    codec: Codec,
    value: Codec.A,
    control_memory: PreparedMemory,
    payload_allocator: RegionAllocator,
    writer_policy: JsonWriterPolicy,
) -> Effect[NoneType, E, R]:
    """Encode and send any `EffectJsonSchema` record as an effectful HTTP JSON response.
    """
    try:
        var output = encode_json_with_schema_output(
            codec, value, control_memory, writer_policy
        )
        return send_json_output_effect[E, R, map_err, on_mem](
            c, status, output, payload_allocator
        )
    except err:
        if err.kind == WEB_ERR_MEMORY:
            return Effect[NoneType, E, R].refused(
                MemoryError(err.memory_code), on_mem
            )
        var hdrs = HeaderBuf[2]()
        _ = hdrs.push_static[
            "content-type", "application/json; charset=utf-8"
        ]()
        _ = hdrs.push_static["cache-control", "no-store"]()
        return asgi_send_http_complete[E, R, 2](
            c,
            map_err,
            UInt16(500),
            hdrs,
            AsgiBytes.from_static('{"error":"json_encode_failed"}'),
        )


def send_api_error_effect[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    map_err: def(AsgiError) thin -> E,
    on_mem: def(MemoryError) thin -> E,
](
    c: EffectConstruction[E, R],
    status: UInt16,
    error_code: StringSpan,
    control_memory: PreparedMemory,
    payload_allocator: RegionAllocator,
    max_bytes: Int,
) -> Effect[NoneType, E, R]:
    """Encode `{"error": error_code}` via `effect.schema.JsonWriter` and send as `application/json`.
    """
    try:
        var writer = JsonWriter.new(
            JsonWriterPolicy(max_bytes, _API_ERROR_JSON_DEPTH), control_memory
        )
        writer.begin_object()
        writer.property(StringSpan("error"))
        writer.string(error_code)
        writer.end_object()
        var output = writer^.finish()
        return send_json_output_effect[E, R, map_err, on_mem](
            c, status, output, payload_allocator
        )
    except issue:
        if case .some(mem_err) = issue.memory:
            return Effect[NoneType, E, R].refused(mem_err.copy(), on_mem)
        var hdrs = HeaderBuf[2]()
        _ = hdrs.push_static[
            "content-type", "application/json; charset=utf-8"
        ]()
        _ = hdrs.push_static["cache-control", "no-store"]()
        return asgi_send_http_complete[E, R, 2](
            c,
            map_err,
            status,
            hdrs,
            AsgiBytes.from_static('{"error":"internal_error"}'),
        )
