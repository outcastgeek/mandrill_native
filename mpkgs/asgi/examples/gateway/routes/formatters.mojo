"""Schema-checked JSON & regional extension formatters for hot ASGI Gateway routes."""

from std.atomic import Ordering
from std.collections.string import StringSpan
from std.ffi import c_size_t
from std.memory import unsafe_memcpy
from effect import MemoryError, RegionAllocator
from effect.encoding.owned import EncodingBytes
from effect.schema.owned_writer import JsonWriter
from effect.schema.writer_state import JsonWriterPolicy
from asgi import AsgiBytes, AsgiError, AsgiScope
from ..budget import MEMORY_JSON_STACK_BUF_BYTES
from ..env import GatewayServices


def format_memory_json_buf(
    ref svc: GatewayServices,
) raises AsgiError -> EncodingBytes:
    """Format `/memory` telemetry JSON via bounded `JsonWriter` inside `svc.payload_mem`.
    """
    var rep = svc.rt.memory_report()
    var drv_u = svc.driver_mem.usage()
    var pay_u = svc.payload_mem.usage()
    var cln_u = svc.cleanup_mem.usage()
    var served = svc.state.value().requests_served.load[
        ordering=Ordering.relaxed
    ]()
    try:
        var writer = JsonWriter.new(
            JsonWriterPolicy(MEMORY_JSON_STACK_BUF_BYTES, 4),
            svc.payload_mem,
        )
        writer.begin_object()
        writer.property(StringSpan("rust_committed"))
        writer.u64(UInt64(rep.committed_bytes))
        writer.property(StringSpan("rust_bridge_active"))
        writer.u64(UInt64(rep.bridge.active_bytes))
        writer.property(StringSpan("rust_bodies_active"))
        writer.u64(UInt64(rep.bodies.active_bytes))
        writer.property(StringSpan("mojo_driver_active"))
        writer.u64(UInt64(drv_u.active))
        writer.property(StringSpan("mojo_payload_active"))
        writer.u64(UInt64(pay_u.active))
        writer.property(StringSpan("mojo_cleanup_active"))
        writer.u64(UInt64(cln_u.active))
        writer.property(StringSpan("requests_served"))
        writer.i64(served)
        writer.end_object()
        return writer^.finish()
    except issue:
        if case .some(mem_err) = issue.memory:
            raise AsgiError.from_memory(mem_err)
        raise AsgiError.output_limit()


def build_ext_owned_bytes(
    scope: AsgiScope, allocator: RegionAllocator
) raises MemoryError -> AsgiBytes:
    """Write `ext=<tag>` directly into `AsgiPayloadSegment` with zero heap `String` allocations.
    """
    var prefix = StaticString("ext=").as_bytes()
    if case .some(ext) = scope.find_extension(UInt64(777)):
        var tag_len = Int(ext.data.len)
        if tag_len < 0 or ext.data.data == c_size_t(0):
            tag_len = 0
        var alloc = allocator.allocate_bytes(len(prefix) + tag_len, 1)
        var dst = alloc.mutable_span().unsafe_ptr()
        unsafe_memcpy(dest=dst, src=prefix.unsafe_ptr(), count=len(prefix))
        if tag_len > 0:
            var src = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
                unsafe_from_address=Int(ext.data.data)
            )
            unsafe_memcpy(
                dest=dst.unsafe_offset(len(prefix)), src=src, count=tag_len
            )
        return AsgiBytes.from_allocation(allocator, alloc^)
    return AsgiBytes.copy_from_bytes(
        allocator, StaticString("ext=none").as_bytes()
    )
