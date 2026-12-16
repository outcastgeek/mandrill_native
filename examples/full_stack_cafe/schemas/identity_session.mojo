"""`MerJsonWritable` DTOs for CSRF issuance and session sign-out responses."""

from std.collections.string import StringSpan
from effect import PreparedMemory, RegionAllocator
from effect.schema.issue import SchemaIssue
from effect.schema.owned_writer import JsonWriter
from asgi import AsgiBytes
from effect_server_web import WebError
from mer.http import MerJsonWritable
from .codec import encode_writable_asgi_bytes


@fieldwise_init
struct CsrfResponse(MerJsonWritable, Movable):
    var csrf_token: String

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("csrf_token"))
        w.string(StringSpan(self.csrf_token))
        w.end_object()


@fieldwise_init
struct LogoutResponse(MerJsonWritable, Movable):
    var logged_out: Bool

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("logged_out"))
        w.boolean(self.logged_out)
        w.end_object()


def encode_csrf_response_bytes(
    control_memory: PreparedMemory,
    payload_allocator: RegionAllocator,
    csrf_token: StringSpan,
) raises WebError -> AsgiBytes:
    """Encode `CsrfResponse` via `JsonWriter` into zero-copy `AsgiPayloadSegment` bytes."""
    return encode_writable_asgi_bytes(
        CsrfResponse(String(csrf_token)), control_memory, payload_allocator
    )


def encode_logout_response_bytes(
    control_memory: PreparedMemory,
    payload_allocator: RegionAllocator,
) raises WebError -> AsgiBytes:
    """Encode `LogoutResponse` via `JsonWriter` into zero-copy `AsgiPayloadSegment` bytes."""
    return encode_writable_asgi_bytes(
        LogoutResponse(True), control_memory, payload_allocator
    )
