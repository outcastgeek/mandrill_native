"""Optional ASGI integration: installs `effect_otel::server::RequestHooks` onto `AsgiExtensions`.

Standalone consumers (`default` Rust features) NEVER need to call `install_otel_hook*`.
When building an ASGI server executable, bundle `asgi-server-core` (`features = ["otel"]`)
and `effect-otel-mojo-bridge` (`features = ["server"]`) together via `rust.addBundle(...)`.
"""

from std.collections import Array
from std.collections.string import StringSpan
from std.ffi import c_size_t
from std.memory import unsafe_memcpy
from std.sys import size_of
from asgi import EXT_OTEL_CONTEXT, AsgiExtensions, AsgiScope
from effect import BufferLease, PreparedMemory, SharedSlot
from effect.core.capture import UnsafeAuditedCapture
from .backend import OtelBackend
from .config import OTEL_SPAN_ID_BYTES, OTEL_TRACE_ID_BYTES
from .context import OtelContext, OtelSpanId, TraceId, _OtelBridgeOwner
from .errors import OtelError
from .ffi import (
    COtelAsgiStats,
    COtelSlice,
    OTEL_ERR_BUFFER_TOO_SMALL,
    OTEL_OK,
    ffi_otel_asgi_stats,
    ffi_otel_asgi_stats_destroy,
    ffi_otel_context_baggage_get,
    ffi_otel_install_asgi_hook,
)
from .providers import PreparedOwnedProviders

comptime PROJECTED_OTEL_HEADER_VERSION = UInt8(1)
comptime PROJECTED_OTEL_HEADER_BYTES = 48


@fieldwise_init
struct OtelAsgiStats(
    Copyable,
    Equatable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Observation counters recorded by untouched `effect_otel::server::RequestHooks`.
    """

    var requests_traced: UInt64
    var completions_observed: UInt64
    var committed_completions: UInt64
    var failed_completions: UInt64
    var cleanup_failed_completions: UInt64
    var elapsed_observed: UInt64
    var last_trace_id: TraceId
    var last_span_id: OtelSpanId

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: COtelAsgiStats) -> Self:
        return Self(
            raw.requests_traced,
            raw.completions_observed,
            raw.committed_completions,
            raw.failed_completions,
            raw.cleanup_failed_completions,
            raw.elapsed_observed,
            TraceId(raw.last_trace_id.copy()),
            OtelSpanId(raw.last_span_id.copy()),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.requests_traced == other.requests_traced
            and self.completions_observed == other.completions_observed
            and self.committed_completions == other.committed_completions
            and self.failed_completions == other.failed_completions
            and self.cleanup_failed_completions
            == other.cleanup_failed_completions
            and self.elapsed_observed == other.elapsed_observed
            and self.last_trace_id == other.last_trace_id
            and self.last_span_id == other.last_span_id
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "OtelAsgiStats(traced=",
            self.requests_traced,
            ", completions=",
            self.completions_observed,
            ", committed=",
            self.committed_completions,
            ", trace_id=",
            self.last_trace_id,
            ")",
        )


@fieldwise_init
struct OtelRequestContext(Copyable, Movable, UnsafeAuditedCapture, Writable):
    """Zero-copy projection of `EXT_OTEL_CONTEXT` from `AsgiScope.find_extension(...)`.

    Valid across all 3 ASGI dispatch tiers (`fast_sync`, sync `Effect`, streaming/WS).
    `opaque_handle` borrows the request-scoped `OtelContext` for the invocation's lifetime;
    call `clone_context()` to retain an owned `OtelContext` beyond the handler.
    """

    var version: UInt8
    var is_valid: Bool
    var trace_flags: UInt8
    var is_remote: Bool
    var baggage_count: Int
    var trace_id: TraceId
    var span_id: OtelSpanId
    var has_parent: Bool
    var parent_span_id: OtelSpanId
    var opaque_handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_scope(scope: AsgiScope) -> Optional[Self]:
        """Extract `OtelRequestContext` from `scope.find_extension(EXT_OTEL_CONTEXT)`.
        """
        var maybe = scope.find_extension(EXT_OTEL_CONTEXT)
        if not maybe:
            return None
        var ext = maybe.value()
        if Int(
            ext.data.len
        ) < PROJECTED_OTEL_HEADER_BYTES or ext.data.data == c_size_t(0):
            return None
        var base = Pointer[UInt8, ImmUntrackedOrigin](
            unsafe_from_address=Int(ext.data.data)
        )
        var version = base[unsafe_offset=0]
        if version != PROJECTED_OTEL_HEADER_VERSION:
            return None
        var is_valid = base[unsafe_offset=1] != UInt8(0)
        var trace_flags = base[unsafe_offset=2]
        var is_remote = base[unsafe_offset=3] != UInt8(0)
        var bag_u32 = UInt32(0)
        unsafe_memcpy(
            dest=Pointer(to=bag_u32).unsafe_bitcast[UInt8](),
            src=base.unsafe_offset(4),
            count=size_of[UInt32](),
        )
        var tid = Array[UInt8, OTEL_TRACE_ID_BYTES](fill=UInt8(0))
        unsafe_memcpy(
            dest=Pointer(to=tid[0]),
            src=base.unsafe_offset(8),
            count=OTEL_TRACE_ID_BYTES,
        )
        var sid = Array[UInt8, OTEL_SPAN_ID_BYTES](fill=UInt8(0))
        unsafe_memcpy(
            dest=Pointer(to=sid[0]),
            src=base.unsafe_offset(24),
            count=OTEL_SPAN_ID_BYTES,
        )
        var has_parent = base[unsafe_offset=32] != UInt8(0)
        var psid = Array[UInt8, OTEL_SPAN_ID_BYTES](fill=UInt8(0))
        unsafe_memcpy(
            dest=Pointer(to=psid[0]),
            src=base.unsafe_offset(40),
            count=OTEL_SPAN_ID_BYTES,
        )
        return Self(
            version,
            is_valid,
            trace_flags,
            is_remote,
            Int(bag_u32),
            TraceId(tid^),
            OtelSpanId(sid^),
            has_parent,
            OtelSpanId(psid^),
            ext.opaque_handle,
        )

    def is_sampled(self) -> Bool:
        return (self.trace_flags & UInt8(1)) != UInt8(0)

    def clone_context(
        self, backend: OtelBackend
    ) raises OtelError -> OtelContext:
        """Clone an owned detached `OtelContext` from the request's borrowed `opaque_handle`
        into `backend`'s regional `otel.carriers` context pool.
        """
        return backend.clone_borrowed_context(self.opaque_handle)

    def clone_context(
        self, providers: PreparedOwnedProviders
    ) raises OtelError -> OtelContext:
        """Clone an owned detached `OtelContext` from the request's borrowed `opaque_handle`
        into `providers`'s regional `otel.carriers` context pool.
        """
        return providers.clone_borrowed_context(self.opaque_handle)

    def baggage_get(
        self, key: StringSpan, control_memory: PreparedMemory
    ) raises OtelError -> Optional[String]:
        """Read a W3C baggage value directly from the request's projected `OtelContext`
        by probing exact length and leasing an exact-sized regional `BufferLease`
        from `control_memory`.
        """
        if self.opaque_handle == c_size_t(0):
            return None
        var probe = UInt8(0)
        var out_len = c_size_t(0)
        var out_found = UInt8(0)
        var kslice = COtelSlice.from_span(key.as_bytes())
        var status = ffi_otel_context_baggage_get(
            self.opaque_handle,
            kslice,
            Pointer(to=probe),
            c_size_t(0),
            out_len,
            out_found,
        )
        if status == OTEL_OK:
            if out_found == UInt8(0):
                return None
            return String("")
        if status != OTEL_ERR_BUFFER_TOO_SMALL:
            raise OtelError.from_status(status)
        var needed = Int(out_len)
        var scratch: BufferLease
        try:
            scratch = control_memory.allocate_bytes(needed)
        except err:
            raise OtelError.from_memory(err)
        var scratch_ptr = Pointer[UInt8, origin_of(scratch)](
            unsafe_from_address=scratch.address()
        )
        var retry_len = c_size_t(0)
        var retry_found = UInt8(0)
        var retry_status = ffi_otel_context_baggage_get(
            self.opaque_handle,
            kslice,
            scratch_ptr,
            c_size_t(len(scratch)),
            retry_len,
            retry_found,
        )
        if retry_status != OTEL_OK:
            _ = scratch^
            raise OtelError.from_status(retry_status)
        if retry_found == UInt8(0):
            _ = scratch^
            return None
        var scratch_span = Span(unsafe_ptr=scratch_ptr, length=Int(retry_len))
        var result = String(StringSpan(unsafe_from_utf8=scratch_span))
        _ = scratch^
        return result^

    def baggage_get_in(
        self, key: StringSpan, control_memory: PreparedMemory
    ) raises OtelError -> Optional[String]:
        """Alias for `baggage_get(key, control_memory)`."""
        return self.baggage_get(key, control_memory)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "OtelRequestContext(trace_id=",
            self.trace_id,
            ", span_id=",
            self.span_id,
            ", valid=",
            self.is_valid,
            ", baggage=",
            self.baggage_count,
            ")",
        )


struct OtelAsgiHook(Movable):
    """Owns the regional stats observer handle returned by `install_otel_hook(...)`.

    Retains a shared reference to `_OtelBridgeOwner` so the regional
    `OtelAsgiHookStatsHandle` in `otel.controls` outlives this handle and is
    reclaimed deterministically in `__deinit__`.
    """

    var _owner: SharedSlot[_OtelBridgeOwner]
    var _stats_ptr: c_size_t

    def __init__(
        out self,
        *,
        var owner: SharedSlot[_OtelBridgeOwner],
        raw_stats: c_size_t,
    ):
        self._owner = owner^
        self._stats_ptr = raw_stats

    def __deinit__(deinit self):
        if self._stats_ptr != c_size_t(0):
            ffi_otel_asgi_stats_destroy(
                self._owner.value().ptr, self._stats_ptr
            )
        _ = self._owner^

    def stats(self) raises OtelError -> OtelAsgiStats:
        var raw = COtelAsgiStats.zeroed()
        var status = ffi_otel_asgi_stats(self._stats_ptr, raw)
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)
        return OtelAsgiStats.from_c(raw)


def install_otel_hook(
    extensions: AsgiExtensions,
    providers: PreparedOwnedProviders,
    span_prefix: StaticString,
    emit_completion_logs: Bool,
) raises OtelError -> OtelAsgiHook:
    """Install `effect_otel::server::RequestHooks` + `OtelBackend` onto `AsgiExtensions`.

    Requires linking the Rust bundle with `asgi-server-core/otel` and `effect-otel-mojo-bridge/server`.
    """
    var owner: SharedSlot[_OtelBridgeOwner]
    try:
        owner = providers._share_owner()
    except err:
        raise OtelError.from_memory(err)
    var stats_handle = c_size_t(0)
    var status = ffi_otel_install_asgi_hook(
        extensions.raw_handle(),
        providers.raw_handle(),
        COtelSlice.from_static(span_prefix),
        emit_completion_logs,
        stats_handle,
    )
    if status != OTEL_OK or stats_handle == c_size_t(0):
        raise OtelError.from_status(
            status if status != OTEL_OK else OtelError.DefectCode
        )
    return OtelAsgiHook(owner=owner^, raw_stats=stats_handle)


def install_otel_hook_with_span(
    extensions: AsgiExtensions,
    providers: PreparedOwnedProviders,
    span_prefix: StringSpan,
    emit_completion_logs: Bool,
) raises OtelError -> OtelAsgiHook:
    """Install `effect_otel::server::RequestHooks` onto `AsgiExtensions` with runtime `StringSpan` prefix.
    """
    var owner: SharedSlot[_OtelBridgeOwner]
    try:
        owner = providers._share_owner()
    except err:
        raise OtelError.from_memory(err)
    var stats_handle = c_size_t(0)
    var status = ffi_otel_install_asgi_hook(
        extensions.raw_handle(),
        providers.raw_handle(),
        COtelSlice.from_span(span_prefix.as_bytes()),
        emit_completion_logs,
        stats_handle,
    )
    if status != OTEL_OK or stats_handle == c_size_t(0):
        raise OtelError.from_status(
            status if status != OTEL_OK else OtelError.DefectCode
        )
    return OtelAsgiHook(owner=owner^, raw_stats=stats_handle)


def install_otel_hook_backend(
    extensions: AsgiExtensions,
    backend: OtelBackend,
    span_prefix: StaticString,
    emit_completion_logs: Bool,
) raises OtelError -> OtelAsgiHook:
    """Install `effect_otel::server::RequestHooks` onto `AsgiExtensions` from an `OtelBackend`.
    """
    var owner: SharedSlot[_OtelBridgeOwner]
    try:
        owner = backend._share_owner()
    except err:
        raise OtelError.from_memory(err)
    var stats_handle = c_size_t(0)
    var status = ffi_otel_install_asgi_hook(
        extensions.raw_handle(),
        backend.raw_handle(),
        COtelSlice.from_static(span_prefix),
        emit_completion_logs,
        stats_handle,
    )
    if status != OTEL_OK or stats_handle == c_size_t(0):
        raise OtelError.from_status(
            status if status != OTEL_OK else OtelError.DefectCode
        )
    return OtelAsgiHook(owner=owner^, raw_stats=stats_handle)
