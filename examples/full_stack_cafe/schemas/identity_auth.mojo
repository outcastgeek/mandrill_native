"""Schema-validated `LoginRequest` parser and `MerJsonWritable` auth response DTOs."""

from std.collections.string import StringSpan
from effect import PreparedMemory, RegionAllocator
from effect.schema.derive.record import EffectJsonSchema, RecordSchemaBuilder
from effect.schema.issue import SchemaIssue
from effect.schema.owned_writer import JsonWriter
from effect.schema.records.resources import RecordResources
from effect.schema.strings import SchemaString, json_owned_string
from asgi import AsgiBytes
from effect_server_web import WebError, parse_json_with_schema
from mer.http import MerJsonWritable
from .codec import (
    cafe_json_parse_policy,
    cafe_json_schema_policy,
    encode_writable_asgi_bytes,
)


@fieldwise_init
struct LoginRequest(EffectJsonSchema):
    var username: SchemaString
    var password: SchemaString


def _mk_login_req(
    var fields: Tuple[SchemaString, SchemaString]
) -> LoginRequest:
    var username, password = fields^
    return LoginRequest(username^, password^)


@fieldwise_init
struct RegisterResponse(MerJsonWritable, Movable):
    var registered: Bool
    var username: String
    var role: String

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("registered"))
        w.boolean(self.registered)
        w.property(StringSpan("username"))
        w.string(StringSpan(self.username))
        w.property(StringSpan("role"))
        w.string(StringSpan(self.role))
        w.end_object()


@fieldwise_init
struct LoginResponse(MerJsonWritable, Movable):
    var authenticated: Bool
    var username: String
    var csrf_token: String

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("authenticated"))
        w.boolean(self.authenticated)
        w.property(StringSpan("username"))
        w.string(StringSpan(self.username))
        w.property(StringSpan("csrf_token"))
        w.string(StringSpan(self.csrf_token))
        w.end_object()


def parse_login_request_json(
    raw: Span[mut=False, UInt8, _], control_memory: PreparedMemory
) raises WebError -> LoginRequest:
    """Parse and validate a `LoginRequest` JSON payload through `effect.schema` in `ControlSeg`."""
    var policy = cafe_json_parse_policy()
    var schema_policy = cafe_json_schema_policy(policy)
    try:
        var res = RecordResources.ordinary(control_memory, policy)
        var s1 = json_owned_string(control_memory)
        var s2 = json_owned_string(control_memory)
        var b0 = RecordSchemaBuilder[LoginRequest].new(
            "cafe login request", control_memory
        )
        var b1 = b0^.field(s1^)
        var b2 = b1^.field(s2^)
        var codec = b2^.finish(_mk_login_req, policy, res^)
        return parse_json_with_schema(
            codec, raw, policy, control_memory, schema_policy
        )
    except err:
        _ = err
        raise WebError.metadata(String("invalid login JSON payload"))


def encode_login_response_bytes(
    control_memory: PreparedMemory,
    payload_allocator: RegionAllocator,
    username: String,
    csrf_token: StringSpan,
) raises WebError -> AsgiBytes:
    """Encode `LoginResponse` via `JsonWriter` into zero-copy `AsgiPayloadSegment` bytes."""
    return encode_writable_asgi_bytes(
        LoginResponse(True, username.copy(), String(csrf_token)),
        control_memory,
        payload_allocator,
    )
