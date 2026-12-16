"""Shared RFC 8259 `JsonWriter` & `ParsePolicy` helpers backed by consumer `R` budgets."""

from std.collections.string import StringSpan
from effect import PreparedMemory, RegionAllocator
from effect.encoding.owned import EncodingBytes
from effect.schema.context import ParsePolicy, SchemaPolicy
from effect.schema.owned_writer import JsonWriter
from asgi import AsgiBytes
from effect_server_web import (
    WebError,
    default_web_schema_policy,
    default_web_writer_policy,
    permissive_web_parse_policy,
)
from mer.http import MerJsonWritable, rfc8259_max_depth_for_bytes
from ..budget import CAFE_MAX_REQUEST_BODY_BYTES

# Consumer-declared JSON payload limits for Cafe API endpoints (bounded by request body cap).
comptime CAFE_JSON_MAX_BYTES = CAFE_MAX_REQUEST_BODY_BYTES
comptime CAFE_JSON_MAX_DEPTH = 16
comptime CAFE_JSON_MAX_NODES = 512
comptime CAFE_JSON_MAX_COLLECTION = 64
comptime CAFE_JSON_MAX_ISSUES = 16
comptime CAFE_JSON_SCHEMA_KEY_BYTES = 2048
comptime CAFE_JSON_SCHEMA_SCRATCH_BYTES = 1024


def cafe_json_parse_policy() raises WebError -> ParsePolicy:
    """Return the consumer-bounded RFC 8259 parse policy for Cafe JSON payloads."""
    return permissive_web_parse_policy(
        CAFE_JSON_MAX_BYTES,
        CAFE_JSON_MAX_DEPTH,
        CAFE_JSON_MAX_NODES,
        CAFE_JSON_MAX_COLLECTION,
        CAFE_JSON_MAX_ISSUES,
    )


def cafe_json_schema_policy(policy: ParsePolicy) raises WebError -> SchemaPolicy:
    """Return the consumer-bounded schema validation policy derived from `policy`."""
    return default_web_schema_policy(
        policy,
        CAFE_JSON_MAX_DEPTH,
        CAFE_JSON_SCHEMA_KEY_BYTES,
        CAFE_JSON_MAX_COLLECTION,
        CAFE_JSON_SCHEMA_SCRATCH_BYTES,
    )


def encode_writable_asgi_bytes[
    T: MerJsonWritable
](
    value: T,
    control_memory: PreparedMemory,
    payload_allocator: RegionAllocator,
    max_bytes: Int = CAFE_JSON_MAX_BYTES,
) raises WebError -> AsgiBytes:
    """Serialize any `MerJsonWritable` via `effect.schema.JsonWriter` into zero-copy `AsgiBytes`."""
    var policy = default_web_writer_policy(
        max_bytes, rfc8259_max_depth_for_bytes(max_bytes)
    )
    var out: EncodingBytes
    try:
        var writer = JsonWriter.new(policy, control_memory)
        value.write_json(writer)
        out = writer^.finish()
    except issue:
        if case .some(ref mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.metadata(String("failed to encode JSON: ") + String(issue))
    try:
        var body = AsgiBytes.copy_from_bytes(payload_allocator, out.as_slice())
        _ = out^
        return body^
    except mem_err:
        _ = out^
        raise WebError.memory(mem_err)


def encode_writable_string[
    T: MerJsonWritable
](
    value: T,
    control_memory: PreparedMemory,
    max_bytes: Int = CAFE_JSON_MAX_BYTES,
) raises WebError -> String:
    """Serialize any `MerJsonWritable` via `effect.schema.JsonWriter` into a UTF-8 `String`."""
    var policy = default_web_writer_policy(
        max_bytes, rfc8259_max_depth_for_bytes(max_bytes)
    )
    try:
        var writer = JsonWriter.new(policy, control_memory)
        value.write_json(writer)
        var out = writer^.finish()
        return String(StringSpan(unsafe_from_utf8=out.as_slice()))
    except issue:
        if case .some(ref mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.metadata(String("failed to encode JSON: ") + String(issue))
