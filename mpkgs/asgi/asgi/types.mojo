"""Capture-safe ASGI 3.0 scope, header, extension, event, connection, and host handles."""

from std.collections import Array
from std.ffi import c_size_t
from effect import MemoryError, PreparedMemory, SharedSlot
from effect.core.capture import UnsafeAuditedCapture
from .bytes import AsgiBytes, _bytes_equal_ptr
from .errors import AsgiError
from .ffi import (
    ASGI_BOUND_ADDR_IP_BYTES,
    ASGI_EVENT_HTTP_DISCONNECT,
    ASGI_EVENT_HTTP_REQUEST,
    ASGI_EVENT_LIFESPAN_SHUTDOWN,
    ASGI_EVENT_LIFESPAN_STARTUP,
    ASGI_EVENT_WS_CONNECT,
    ASGI_EVENT_WS_DISCONNECT,
    ASGI_EVENT_WS_RECEIVE_BYTES,
    ASGI_EVENT_WS_RECEIVE_TEXT,
    ASGI_OK,
    ASGI_SCOPE_HTTP,
    ASGI_SCOPE_LIFESPAN,
    ASGI_SCOPE_WEBSOCKET,
    CAsgiBoundAddr,
    CAsgiExtensionEntry,
    CAsgiHeaderPair,
    CAsgiReceiveEvent,
    CAsgiScopeHeaderView,
    CAsgiSlice,
    ffi_extensions_add_demo_tag,
    ffi_extensions_destroy,
    ffi_extensions_enable_endpoint_byte_pools,
    ffi_extensions_new,
    ffi_extensions_set_route_table,
    ffi_host_request_shutdown,
    ffi_invocation_extension_find,
    ffi_invocation_header_at,
    ffi_invocation_is_committed,
    ffi_invocation_scope_info,
)


@inline(.always)
def _slice_to_span(
    slice: CAsgiSlice,
) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
    if slice.data == c_size_t(0) or slice.len == c_size_t(0):
        return Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]()
    return Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin](
        unsafe_ptr=Pointer[UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(slice.data)
        ),
        length=Int(slice.len),
    )


@inline(.always)
def _slice_equals_static(slice: CAsgiSlice, expected: StaticString) -> Bool:
    var raw = expected.as_bytes()
    var n = len(raw)
    if Int(slice.len) != n:
        return False
    if n == 0:
        return True
    if slice.data == c_size_t(0):
        return False
    var ptr = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=Int(slice.data)
    )
    return _bytes_equal_ptr(ptr, raw.unsafe_ptr(), n)


@inline(.always)
def _slice_starts_with_static(slice: CAsgiSlice, prefix: StaticString) -> Bool:
    var raw = prefix.as_bytes()
    var n = len(raw)
    if Int(slice.len) < n:
        return False
    if n == 0:
        return True
    if slice.data == c_size_t(0):
        return False
    var ptr = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=Int(slice.data)
    )
    return _bytes_equal_ptr(ptr, raw.unsafe_ptr(), n)


def _slice_to_string(slice: CAsgiSlice) -> String:
    """Copy raw UTF-8 bytes from `CAsgiSlice` into an owned Mojo `String` losslessly.
    """
    var n = Int(slice.len)
    if n <= 0 or slice.data == c_size_t(0):
        return String("")
    var span = Span[UInt8, ImmUnsafeUntrackedOrigin](
        unsafe_ptr=Pointer[UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(slice.data)
        ),
        length=n,
    )
    return String(StringSpan(unsafe_from_utf8=span))


def _is_ws_token_space(b: UInt8) -> Bool:
    return b == UInt8(32) or b == UInt8(9)


def _subprotocol_token_bounds(
    slice: CAsgiSlice, target_idx: Int, mut out_start: Int, mut out_end: Int
) -> Int:
    """Scan comma-separated RFC 6455 `Sec-WebSocket-Protocol` tokens inside `slice`.

    Returns total non-empty token count; if `target_idx` is matched, writes `[out_start, out_end)`.
    """
    var n = Int(slice.len)
    if n <= 0 or slice.data == c_size_t(0):
        return 0
    var ptr = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=Int(slice.data)
    )
    var count = 0
    var pos = 0
    while pos < n:
        var seg_start = pos
        while pos < n and ptr[unsafe_offset=pos] != UInt8(ord(",")):
            pos += 1
        var seg_end = pos
        if pos < n and ptr[unsafe_offset=pos] == UInt8(ord(",")):
            pos += 1
        while seg_start < seg_end and _is_ws_token_space(
            ptr[unsafe_offset=seg_start]
        ):
            seg_start += 1
        while seg_end > seg_start and _is_ws_token_space(
            ptr[unsafe_offset=seg_end - 1]
        ):
            seg_end -= 1
        if seg_end > seg_start:
            if count == target_idx:
                out_start = seg_start
                out_end = seg_end
                if target_idx >= 0:
                    return count + 1
            count += 1
    return count


def _subprotocol_slice_contains(
    slice: CAsgiSlice, expected: StaticString
) -> Bool:
    """Single-pass O(K) scan for `expected` among comma-separated RFC 6455 tokens.
    """
    var raw = expected.as_bytes()
    var exp_len = len(raw)
    if exp_len == 0:
        return False
    var n = Int(slice.len)
    if n < exp_len or slice.data == c_size_t(0):
        return False
    var ptr = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=Int(slice.data)
    )
    var raw_ptr = raw.unsafe_ptr()
    var pos = 0
    while pos < n:
        var seg_start = pos
        while pos < n and ptr[unsafe_offset=pos] != UInt8(ord(",")):
            pos += 1
        var seg_end = pos
        if pos < n and ptr[unsafe_offset=pos] == UInt8(ord(",")):
            pos += 1
        while seg_start < seg_end and _is_ws_token_space(
            ptr[unsafe_offset=seg_start]
        ):
            seg_start += 1
        while seg_end > seg_start and _is_ws_token_space(
            ptr[unsafe_offset=seg_end - 1]
        ):
            seg_end -= 1
        if seg_end - seg_start == exp_len:
            if _bytes_equal_ptr(ptr.unsafe_offset(seg_start), raw_ptr, exp_len):
                return True
    return False


# ---------------------------------------------------------------------------
# 1. Extension Hook Registry (Mojo -> Rust `AsgiExtensionHook` seam)
# ---------------------------------------------------------------------------


struct _ExtensionListOwner(Movable, UnsafeAuditedCapture):
    var handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, handle: c_size_t):
        self.handle = handle

    def __deinit__(deinit self):
        if self.handle != c_size_t(0):
            ffi_extensions_destroy(self.handle)


struct AsgiExtensions(Movable, UnsafeAuditedCapture):
    """Composable Rust-side `AsgiExtensionHook` registry attached prior to `with_host`/`run`.
    """

    var _owner: SharedSlot[_ExtensionListOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_ExtensionListOwner]):
        self._owner = owner^

    @staticmethod
    def create(memory: PreparedMemory) raises MemoryError -> Self:
        var reservation = memory.reserve[_ExtensionListOwner]()
        var raw = ffi_extensions_new()
        if raw == c_size_t(0):
            raise MemoryError(MemoryError.BackingAllocationFailed)
        var slot = reservation^.initialize(_ExtensionListOwner(raw)).share()
        return Self(slot^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def add_demo_header_tag(
        self,
        extension_id: UInt64,
        header_name: StaticString,
        static_tag: StaticString,
    ):
        """Attach the built-in demo extension hook (tags response header + projects scope entry).
        """
        ffi_extensions_add_demo_tag(
            self._owner.value().handle,
            extension_id,
            CAsgiSlice.from_static(header_name),
            CAsgiSlice.from_static(static_tag),
        )

    def raw_handle(self) -> c_size_t:
        return self._owner.value().handle

    def set_route_table_raw(self, raw_table: c_size_t) raises AsgiError:
        """Attach a raw `AsgiRouteTable` handle snapshot to this extension registry.
        """
        var st = ffi_extensions_set_route_table(
            self._owner.value().handle, raw_table
        )
        if st != ASGI_OK:
            raise AsgiError.from_status(st)

    def enable_endpoint_byte_pools(
        self,
        encoded_buffers: Int,
        encoded_bytes: Int,
        decoded_buffers: Int,
        decoded_bytes: Int,
        output_buffers: Int,
        output_bytes: Int,
        response_header_buffers: Int,
        response_header_bytes: Int,
    ) raises AsgiError:
        """Enable opt-in `PreparedEndpointBytePools` inside `REGION_BODIES` for sibling extensions
        (`Csp::header_prepared`, `PreparedWorkflowGroup`, etc.).
        """
        if (
            encoded_buffers < 0
            or encoded_bytes < 0
            or decoded_buffers < 0
            or decoded_bytes < 0
            or output_buffers < 0
            or output_bytes < 0
            or response_header_buffers < 0
            or response_header_bytes < 0
        ):
            raise AsgiError.config()
        ffi_extensions_enable_endpoint_byte_pools(
            self._owner.value().handle,
            c_size_t(encoded_buffers),
            c_size_t(encoded_bytes),
            c_size_t(decoded_buffers),
            c_size_t(decoded_bytes),
            c_size_t(output_buffers),
            c_size_t(output_bytes),
            c_size_t(response_header_buffers),
            c_size_t(response_header_bytes),
        )


def extension_id(name: StaticString) -> UInt64:
    """Deterministic FNV-1a 64-bit extension ID for collision-free `AsgiScope.find_extension` keys.
    Evaluates cleanly at `comptime`.
    """
    var raw = name.as_bytes()
    var hash = UInt64(0xCBF29CE484222325)
    for i in range(len(raw)):
        hash = hash ^ UInt64(raw[i])
        hash = hash * UInt64(0x100000001B3)
    return hash


comptime EXT_OTEL_CONTEXT = extension_id("effect.otel.context")
comptime EXT_WEB_FORWARDED = extension_id("effect.web.forwarded")
comptime EXT_WEB_NONCE = extension_id("effect.web.nonce")
comptime EXT_WEB_LOCALE = extension_id("effect.web.locale")
comptime EXT_IDENTITY_GRANT = extension_id("effect.identity.grant")
comptime EXT_ASGI_ROUTE_MATCH = extension_id("asgi.route_match")


# ---------------------------------------------------------------------------
# 2. Capture-safe Request-Lifetime Scope Inspection (0 copies)
# ---------------------------------------------------------------------------


@fieldwise_init
struct AsgiHeaderView(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var name: CAsgiSlice
    var value: CAsgiSlice

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def name_equals(self, expected: StaticString) -> Bool:
        return _slice_equals_static(self.name, expected)

    def value_equals(self, expected: StaticString) -> Bool:
        return _slice_equals_static(self.value, expected)

    def name_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self.name)

    def value_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self.value)

    def name_string(self) -> String:
        return _slice_to_string(self.name)

    def value_string(self) -> String:
        return _slice_to_string(self.value)


@fieldwise_init
struct AsgiExtensionView(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var extension_id: UInt64
    var data: CAsgiSlice
    var opaque_handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def data_equals(self, expected: StaticString) -> Bool:
        return _slice_equals_static(self.data, expected)

    def data_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self.data)

    def data_string(self) -> String:
        return _slice_to_string(self.data)


struct AsgiScope(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Capture-safe invocation-scoped handle reading cached immutable Rust `ScopeMetadata` with 0 FFI calls.
    """

    var _invocation: c_size_t
    var _kind: UInt8
    var _view: CAsgiScopeHeaderView

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Handle is valid strictly while the enclosing Mojo invocation driver lives.
        pass

    def __init__(out self, invocation: c_size_t, kind: UInt8):
        self._invocation = invocation
        self._kind = kind
        var view = CAsgiScopeHeaderView.zeroed()
        view.kind = kind
        if invocation != c_size_t(0):
            _ = ffi_invocation_scope_info(invocation, view)
        self._view = view

    def __init__(
        out self,
        invocation: c_size_t,
        kind: UInt8,
        view: CAsgiScopeHeaderView,
    ):
        self._invocation = invocation
        self._kind = kind
        self._view = view

    @staticmethod
    def from_view(invocation: c_size_t, view: CAsgiScopeHeaderView) -> Self:
        """Construct directly from the pre-populated Rust `CAsgiScopeHeaderView` (0 FFI calls).
        """
        return Self(invocation, view.kind, view)

    def invocation_handle(self) -> c_size_t:
        return self._invocation

    def kind(self) -> UInt8:
        return self._kind

    def is_http(self) -> Bool:
        return self._kind == ASGI_SCOPE_HTTP

    def is_websocket(self) -> Bool:
        return self._kind == ASGI_SCOPE_WEBSOCKET

    def is_lifespan(self) -> Bool:
        return self._kind == ASGI_SCOPE_LIFESPAN

    def asgi_version(self) -> StaticString:
        return "3.0"

    def asgi_spec_version(self) -> StaticString:
        if self._kind == ASGI_SCOPE_LIFESPAN:
            return "2.0"
        return "2.4"

    def header_view(self) -> CAsgiScopeHeaderView:
        return self._view

    def http_version_code(self) -> UInt8:
        return self._view.http_version_code

    def is_tls(self) -> Bool:
        return self._view.is_tls != UInt8(0)

    def client_port(self) -> UInt16:
        return self._view.client_port

    def server_port(self) -> UInt16:
        return self._view.server_port

    def method_equals(self, expected: StaticString) -> Bool:
        return _slice_equals_static(self._view.method, expected)

    def scheme_equals(self, expected: StaticString) -> Bool:
        return _slice_equals_static(self._view.scheme, expected)

    def path_equals(self, expected: StaticString) -> Bool:
        return _slice_equals_static(self._view.path, expected)

    def path_starts_with(self, prefix: StaticString) -> Bool:
        return _slice_starts_with_static(self._view.path, prefix)

    def raw_path_equals(self, expected: StaticString) -> Bool:
        return _slice_equals_static(self._view.raw_path, expected)

    def root_path_equals(self, expected: StaticString) -> Bool:
        return _slice_equals_static(self._view.root_path, expected)

    def query_equals(self, expected: StaticString) -> Bool:
        return _slice_equals_static(self._view.query_string, expected)

    def method_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self._view.method)

    def scheme_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self._view.scheme)

    def path_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self._view.path)

    def raw_path_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self._view.raw_path)

    def root_path_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self._view.root_path)

    def query_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self._view.query_string)

    def client_host_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self._view.client_host)

    def server_host_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self._view.server_host)

    def method_string(self) -> String:
        return _slice_to_string(self._view.method)

    def scheme_string(self) -> String:
        return _slice_to_string(self._view.scheme)

    def path_string(self) -> String:
        return _slice_to_string(self._view.path)

    def raw_path_string(self) -> String:
        return _slice_to_string(self._view.raw_path)

    def root_path_string(self) -> String:
        return _slice_to_string(self._view.root_path)

    def query_string(self) -> String:
        return _slice_to_string(self._view.query_string)

    def client_host_string(self) -> String:
        return _slice_to_string(self._view.client_host)

    def server_host_string(self) -> String:
        return _slice_to_string(self._view.server_host)

    def header_count(self) -> Int:
        return Int(self._view.header_count)

    def extension_count(self) -> Int:
        return Int(self._view.extension_count)

    def header_at(self, idx: Int) -> Optional[AsgiHeaderView]:
        if idx < 0:
            return None
        var pair = CAsgiHeaderPair.empty()
        if (
            ffi_invocation_header_at(self._invocation, c_size_t(idx), pair)
            != ASGI_OK
        ):
            return None
        return AsgiHeaderView(pair.name, pair.value)

    def find_header(self, name: StaticString) -> Optional[AsgiHeaderView]:
        var n = self.header_count()
        for i in range(n):
            var maybe = self.header_at(i)
            if case .some(hdr) = maybe:
                if hdr.name_equals(name):
                    return hdr
        return None

    def subprotocol_count(self) -> Int:
        """Count RFC 6455 `sec-websocket-protocol` tokens across all matching request headers.
        """
        var total = 0
        var dummy_s = 0
        var dummy_e = 0
        var n = self.header_count()
        for i in range(n):
            var maybe = self.header_at(i)
            if case .some(hdr) = maybe:
                if hdr.name_equals("sec-websocket-protocol"):
                    total += _subprotocol_token_bounds(
                        hdr.value, -1, dummy_s, dummy_e
                    )
        return total

    def subprotocol_at(self, idx: Int) -> Optional[String]:
        """Return the `idx`-th RFC 6455 WebSocket subprotocol token, if present.
        """
        if idx < 0:
            return None
        var remaining = idx
        var n = self.header_count()
        for i in range(n):
            var maybe = self.header_at(i)
            if case .some(hdr) = maybe:
                if hdr.name_equals("sec-websocket-protocol"):
                    var start = -1
                    var end = -1
                    var c = _subprotocol_token_bounds(
                        hdr.value, remaining, start, end
                    )
                    if start >= 0 and end > start:
                        var tok = CAsgiSlice(
                            c_size_t(Int(hdr.value.data) + start),
                            c_size_t(end - start),
                        )
                        return _slice_to_string(tok)
                    remaining -= c
        return None

    def has_subprotocol(self, expected: StaticString) -> Bool:
        """Return `True` if `expected` appears among requested `sec-websocket-protocol` tokens.
        """
        if len(expected.as_bytes()) == 0:
            return False
        var n = self.header_count()
        for i in range(n):
            var maybe = self.header_at(i)
            if case .some(hdr) = maybe:
                if hdr.name_equals("sec-websocket-protocol"):
                    if _subprotocol_slice_contains(hdr.value, expected):
                        return True
        return False

    def find_extension(
        self, extension_id: UInt64
    ) -> Optional[AsgiExtensionView]:
        var entry = CAsgiExtensionEntry.empty()
        if (
            ffi_invocation_extension_find(self._invocation, extension_id, entry)
            != ASGI_OK
        ):
            return None
        return AsgiExtensionView(
            entry.extension_id, entry.data, entry.opaque_handle
        )

    def is_committed(self) -> Bool:
        return ffi_invocation_is_committed(self._invocation)


# ---------------------------------------------------------------------------
# 3. Inbound ASGI Event & Connection
# ---------------------------------------------------------------------------


struct AsgiEvent(Movable, UnsafeAuditedCapture):
    """Typed inbound ASGI 3.0 event owning any zero-copy payload lease."""

    var kind: UInt8
    var more_body: Bool
    var close_code: UInt16
    var payload: AsgiBytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        kind: UInt8,
        more_body: Bool,
        close_code: UInt16,
        var payload: AsgiBytes,
    ):
        self.kind = kind
        self.more_body = more_body
        self.close_code = close_code
        self.payload = payload^

    @staticmethod
    def from_c(raw: CAsgiReceiveEvent) -> Self:
        return Self(
            raw.kind,
            raw.more_body != UInt8(0),
            raw.close_code,
            AsgiBytes.from_foreign(raw.payload),
        )

    def is_http_request(self) -> Bool:
        return self.kind == ASGI_EVENT_HTTP_REQUEST

    def is_http_disconnect(self) -> Bool:
        return self.kind == ASGI_EVENT_HTTP_DISCONNECT

    def is_ws_connect(self) -> Bool:
        return self.kind == ASGI_EVENT_WS_CONNECT

    def is_ws_text(self) -> Bool:
        return self.kind == ASGI_EVENT_WS_RECEIVE_TEXT

    def is_ws_bytes(self) -> Bool:
        return self.kind == ASGI_EVENT_WS_RECEIVE_BYTES

    def is_ws_disconnect(self) -> Bool:
        return self.kind == ASGI_EVENT_WS_DISCONNECT

    def is_lifespan_startup(self) -> Bool:
        return self.kind == ASGI_EVENT_LIFESPAN_STARTUP

    def is_lifespan_shutdown(self) -> Bool:
        return self.kind == ASGI_EVENT_LIFESPAN_SHUTDOWN

    def disconnect_reason(self) -> String:
        """Decode peer WebSocket close reason bytes on `ASGI_EVENT_WS_DISCONNECT` (empty otherwise).
        """
        if self.kind != ASGI_EVENT_WS_DISCONNECT:
            return String("")
        return self.payload.to_utf8_string()

    def take_payload(deinit self) -> AsgiBytes:
        return self.payload^


@fieldwise_init
struct AsgiConnection(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Bound per-invocation ASGI scope and bridge handle carried in consumer's `R`.
    """

    var _scope: AsgiScope

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_raw(invocation: c_size_t, scope_kind: UInt8) -> Self:
        return Self(AsgiScope(invocation, scope_kind))

    @staticmethod
    def from_view(invocation: c_size_t, view: CAsgiScopeHeaderView) -> Self:
        return Self(AsgiScope.from_view(invocation, view))

    def scope(self) -> AsgiScope:
        return self._scope

    def invocation_handle(self) -> c_size_t:
        return self._scope.invocation_handle()


# ---------------------------------------------------------------------------
# 4. Bound Host Address & Running Host Handle
# ---------------------------------------------------------------------------


@fieldwise_init
struct AsgiBoundAddress(Copyable, Movable, UnsafeAuditedCapture):
    var _ip: Array[UInt8, ASGI_BOUND_ADDR_IP_BYTES]
    var _ip_len: Int
    var _port: UInt16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CAsgiBoundAddr) raises AsgiError -> Self:
        var ip_len = Int(raw.ip_len)
        if ip_len < 0 or ip_len > ASGI_BOUND_ADDR_IP_BYTES:
            raise AsgiError.protocol()
        return Self(raw.ip_bytes.copy(), ip_len, raw.port)

    def port(self) -> UInt16:
        return self._port

    def ip_string(self) -> String:
        if self._ip_len <= 0 or self._ip_len > ASGI_BOUND_ADDR_IP_BYTES:
            return String("")
        var span = Span(self._ip)[: self._ip_len]
        return String(StringSpan(unsafe_from_utf8=span))

    def address_string(self) -> String:
        return self.ip_string() + ":" + String(Int(self._port))


@fieldwise_init
struct AsgiHost(Copyable, Movable, UnsafeAuditedCapture):
    """Bound server handle supplied to `use_host(host)` inside `AsgiServer.with_host`.
    """

    var _raw_host: c_size_t
    var _addr: AsgiBoundAddress

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def address(self) -> AsgiBoundAddress:
        return self._addr.copy()

    def port(self) -> UInt16:
        return self._addr.port()

    def request_shutdown(self):
        if self._raw_host != c_size_t(0):
            ffi_host_request_shutdown(self._raw_host)
