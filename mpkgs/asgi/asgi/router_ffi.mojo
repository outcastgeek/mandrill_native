"""Typed reversible HTTP routing over `effect_server::Route` / `Router`.

Provides `AsgiRouteTable` (stored in consumer's `PreparedMemory`), C-ABI route segment
builders (`Literal`, `Segment`, `Capture`, `OptionalCapture`, `DefaultCapture`, `CatchAll`),
zero-copy `EXT_ASGI_ROUTE_MATCH` decoding on `AsgiScope`, `path_capture` extraction, and
exact 2-phase regional reverse URL generation via `effect_server::Route::path`.
"""

from std.ffi import c_size_t
from std.memory import ImmPointer
from effect import (
    MemoryError,
    PreparedMemory,
    RegionAllocation,
    RegionAllocator,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture
from .bytes import AsgiBytes, _bytes_equal_ptr
from .errors import AsgiError
from .ffi import (
    ASGI_ERR_MEMORY_TOO_LARGE,
    ASGI_METHOD_ALL_STANDARD_MASK,
    ASGI_METHOD_CONNECT,
    ASGI_METHOD_DELETE,
    ASGI_METHOD_GET,
    ASGI_METHOD_HEAD,
    ASGI_METHOD_OPTIONS,
    ASGI_METHOD_PATCH,
    ASGI_METHOD_POST,
    ASGI_METHOD_PUT,
    ASGI_METHOD_TRACE,
    ASGI_OK,
    ASGI_ROUTE_SCALAR_ASCII_ALNUM,
    ASGI_ROUTE_SCALAR_I64,
    ASGI_ROUTE_SCALAR_NON_EMPTY,
    ASGI_ROUTE_SCALAR_STRING,
    ASGI_ROUTE_SCALAR_U64,
    ASGI_ROUTE_SCALAR_UUID,
    ASGI_ROUTE_SEG_CAPTURE,
    ASGI_ROUTE_SEG_CATCH_ALL,
    ASGI_ROUTE_SEG_DEFAULT_CAPTURE,
    ASGI_ROUTE_SEG_LITERAL,
    ASGI_ROUTE_SEG_OPTIONAL_CAPTURE,
    ASGI_ROUTE_SEG_SEGMENT,
    CAsgiParamPair,
    CAsgiRouteSegment,
    CAsgiRouteSpec,
    CAsgiSlice,
    ffi_invocation_path_capture,
    ffi_route_build_path,
    ffi_route_table_add,
    ffi_route_table_count,
    ffi_route_table_destroy,
    ffi_route_table_new,
)
from .types import (
    EXT_ASGI_ROUTE_MATCH,
    AsgiExtensions,
    AsgiScope,
    _slice_to_span,
    _slice_to_string,
)


@inline(.always)
def _read_u32_le(ptr: ImmPointer[UInt8, _], offset: Int) -> UInt32:
    var b0 = UInt32(ptr[unsafe_offset=offset])
    var b1 = UInt32(ptr[unsafe_offset=offset + 1]) << UInt32(8)
    var b2 = UInt32(ptr[unsafe_offset=offset + 2]) << UInt32(16)
    var b3 = UInt32(ptr[unsafe_offset=offset + 3]) << UInt32(24)
    return b0 | b1 | b2 | b3


enum AsgiMethod(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Standard RFC 9110 HTTP methods mapping 1-for-1 onto `ASGI_METHOD_*` C-ABI bitmasks.
    """

    case get
    case head
    case post
    case put
    case delete
    case patch
    case options
    case trace
    case connect

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def bit_mask(self) -> UInt32:
        match self:
            case .get:
                return ASGI_METHOD_GET
            case .head:
                return ASGI_METHOD_HEAD
            case .post:
                return ASGI_METHOD_POST
            case .put:
                return ASGI_METHOD_PUT
            case .delete:
                return ASGI_METHOD_DELETE
            case .patch:
                return ASGI_METHOD_PATCH
            case .options:
                return ASGI_METHOD_OPTIONS
            case .trace:
                return ASGI_METHOD_TRACE
            case .connect:
                return ASGI_METHOD_CONNECT

    def as_static_string(self) -> StaticString:
        match self:
            case .get:
                return "GET"
            case .head:
                return "HEAD"
            case .post:
                return "POST"
            case .put:
                return "PUT"
            case .delete:
                return "DELETE"
            case .patch:
                return "PATCH"
            case .options:
                return "OPTIONS"
            case .trace:
                return "TRACE"
            case .connect:
                return "CONNECT"

    @staticmethod
    def from_bytes(bytes: Span[UInt8, _]) -> Optional[Self]:
        var n = len(bytes)
        if n == 3:
            if _bytes_equal_ptr(
                bytes.unsafe_ptr(), StaticString("GET").as_bytes().unsafe_ptr(), 3
            ):
                return Self.get
            if _bytes_equal_ptr(
                bytes.unsafe_ptr(), StaticString("PUT").as_bytes().unsafe_ptr(), 3
            ):
                return Self.put
            return None
        if n == 4:
            if _bytes_equal_ptr(
                bytes.unsafe_ptr(), StaticString("POST").as_bytes().unsafe_ptr(), 4
            ):
                return Self.post
            if _bytes_equal_ptr(
                bytes.unsafe_ptr(), StaticString("HEAD").as_bytes().unsafe_ptr(), 4
            ):
                return Self.head
            return None
        if n == 5:
            if _bytes_equal_ptr(
                bytes.unsafe_ptr(), StaticString("PATCH").as_bytes().unsafe_ptr(), 5
            ):
                return Self.patch
            if _bytes_equal_ptr(
                bytes.unsafe_ptr(), StaticString("TRACE").as_bytes().unsafe_ptr(), 5
            ):
                return Self.trace
            return None
        if n == 6:
            if _bytes_equal_ptr(
                bytes.unsafe_ptr(), StaticString("DELETE").as_bytes().unsafe_ptr(), 6
            ):
                return Self.delete
            return None
        if n == 7:
            if _bytes_equal_ptr(
                bytes.unsafe_ptr(), StaticString("OPTIONS").as_bytes().unsafe_ptr(), 7
            ):
                return Self.options
            if _bytes_equal_ptr(
                bytes.unsafe_ptr(), StaticString("CONNECT").as_bytes().unsafe_ptr(), 7
            ):
                return Self.connect
            return None
        return None

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self.bit_mask() == other.bit_mask()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_static_string())


struct AsgiRouteSegment:
    """Ergonomic constructors producing C-ABI `CAsgiRouteSegment` descriptors.
    """

    @staticmethod
    def literal(path: StaticString) -> CAsgiRouteSegment:
        return CAsgiRouteSegment(
            ASGI_ROUTE_SEG_LITERAL,
            ASGI_ROUTE_SCALAR_STRING,
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            CAsgiSlice.from_static(path),
            CAsgiSlice.empty(),
            CAsgiSlice.empty(),
        )

    @staticmethod
    def segment(path: StaticString) -> CAsgiRouteSegment:
        return CAsgiRouteSegment(
            ASGI_ROUTE_SEG_SEGMENT,
            ASGI_ROUTE_SCALAR_STRING,
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            CAsgiSlice.from_static(path),
            CAsgiSlice.empty(),
            CAsgiSlice.empty(),
        )

    @staticmethod
    def capture(
        name: StaticString,
        scalar_kind: UInt8 = ASGI_ROUTE_SCALAR_STRING,
        pattern: StaticString = "",
    ) -> CAsgiRouteSegment:
        return CAsgiRouteSegment(
            ASGI_ROUTE_SEG_CAPTURE,
            scalar_kind,
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            CAsgiSlice.from_static(name),
            CAsgiSlice.from_static(pattern),
            CAsgiSlice.empty(),
        )

    @staticmethod
    def optional_capture(
        name: StaticString,
        scalar_kind: UInt8 = ASGI_ROUTE_SCALAR_STRING,
        pattern: StaticString = "",
    ) -> CAsgiRouteSegment:
        return CAsgiRouteSegment(
            ASGI_ROUTE_SEG_OPTIONAL_CAPTURE,
            scalar_kind,
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            CAsgiSlice.from_static(name),
            CAsgiSlice.from_static(pattern),
            CAsgiSlice.empty(),
        )

    @staticmethod
    def default_capture(
        name: StaticString,
        default_val: StaticString,
        scalar_kind: UInt8 = ASGI_ROUTE_SCALAR_STRING,
        pattern: StaticString = "",
    ) -> CAsgiRouteSegment:
        return CAsgiRouteSegment(
            ASGI_ROUTE_SEG_DEFAULT_CAPTURE,
            scalar_kind,
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            CAsgiSlice.from_static(name),
            CAsgiSlice.from_static(pattern),
            CAsgiSlice.from_static(default_val),
        )

    @staticmethod
    def catch_all(name: StaticString) -> CAsgiRouteSegment:
        return CAsgiRouteSegment(
            ASGI_ROUTE_SEG_CATCH_ALL,
            ASGI_ROUTE_SCALAR_STRING,
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            CAsgiSlice.from_static(name),
            CAsgiSlice.empty(),
            CAsgiSlice.empty(),
        )


struct AsgiRouteParam:
    """Ergonomic constructors producing C-ABI `CAsgiParamPair` entries for `build_path`.
    """

    @staticmethod
    def from_static(name: StaticString, value: StaticString) -> CAsgiParamPair:
        return CAsgiParamPair(
            CAsgiSlice.from_static(name), CAsgiSlice.from_static(value)
        )

    @staticmethod
    def from_spans(
        name: Span[UInt8, _], value: Span[UInt8, _]
    ) -> CAsgiParamPair:
        return CAsgiParamPair(
            CAsgiSlice.from_span(name), CAsgiSlice.from_span(value)
        )


struct _RouteTableOwner(Movable, UnsafeAuditedCapture):
    var handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, handle: c_size_t):
        self.handle = handle

    def __deinit__(deinit self):
        if self.handle != c_size_t(0):
            ffi_route_table_destroy(self.handle)


struct AsgiRouteTable(Movable, UnsafeAuditedCapture):
    """Typed reversible route table backed by `effect_server::Route` / `Router`.

    Owned inside consumer's `PreparedMemory` via `SharedSlot`. Attach to `AsgiExtensions`
    prior to `AsgiServer.with_host` / `run`, and retain a clone at runtime for synchronous
    reverse URL generation (`build_path`).
    """

    var _owner: SharedSlot[_RouteTableOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_RouteTableOwner]):
        self._owner = owner^

    @staticmethod
    def create(
        memory: PreparedMemory, enable_asgi_fallback: Bool = False
    ) raises MemoryError -> Self:
        var reservation = memory.reserve[_RouteTableOwner]()
        var raw = ffi_route_table_new(enable_asgi_fallback)
        if raw == c_size_t(0):
            raise MemoryError(MemoryError.BackingAllocationFailed)
        var slot = reservation^.initialize(_RouteTableOwner(raw)).share()
        return Self(slot^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def raw_handle(self) -> c_size_t:
        return self._owner.value().handle

    def count(self) -> Int:
        return Int(ffi_route_table_count(self._owner.value().handle))

    def add_spec(self, spec: CAsgiRouteSpec) raises AsgiError:
        var st = ffi_route_table_add(self._owner.value().handle, spec)
        if st != ASGI_OK:
            raise AsgiError.from_status(st)

    def add_route(
        self,
        route_id: UInt32,
        method_mask: UInt32,
        segments: Span[CAsgiRouteSegment, _],
        name: StaticString = "",
        authorization: StaticString = "",
        allow_anonymous: Bool = False,
    ) raises AsgiError:
        """Compile and register a typed route using standard HTTP method bits (`ASGI_METHOD_*`).
        """
        var seg_ptr = c_size_t(0)
        if len(segments) > 0:
            seg_ptr = c_size_t(Int(segments.unsafe_ptr()))
        var spec = CAsgiRouteSpec(
            route_id,
            method_mask,
            seg_ptr,
            c_size_t(len(segments)),
            c_size_t(0),
            c_size_t(0),
            CAsgiSlice.from_static(name),
            CAsgiSlice.from_static(authorization),
            UInt8(1) if allow_anonymous else UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
        )
        self.add_spec(spec)

    def add_method_route(
        self,
        route_id: UInt32,
        method: AsgiMethod,
        segments: Span[CAsgiRouteSegment, _],
        name: StaticString = "",
        authorization: StaticString = "",
        allow_anonymous: Bool = False,
    ) raises AsgiError:
        """Compile and register a typed route for a single `AsgiMethod`."""
        self.add_route(
            route_id,
            method.bit_mask(),
            segments,
            name=name,
            authorization=authorization,
            allow_anonymous=allow_anonymous,
        )

    def add_route_with_custom_methods(
        self,
        route_id: UInt32,
        method_mask: UInt32,
        segments: Span[CAsgiRouteSegment, _],
        custom_methods: Span[CAsgiSlice, _],
        name: StaticString = "",
        authorization: StaticString = "",
        allow_anonymous: Bool = False,
    ) raises AsgiError:
        """Compile and register a typed route accepting custom HTTP methods alongside standard bits.
        """
        var seg_ptr = c_size_t(0)
        if len(segments) > 0:
            seg_ptr = c_size_t(Int(segments.unsafe_ptr()))
        var cm_ptr = c_size_t(0)
        if len(custom_methods) > 0:
            cm_ptr = c_size_t(Int(custom_methods.unsafe_ptr()))
        var spec = CAsgiRouteSpec(
            route_id,
            method_mask,
            seg_ptr,
            c_size_t(len(segments)),
            cm_ptr,
            c_size_t(len(custom_methods)),
            CAsgiSlice.from_static(name),
            CAsgiSlice.from_static(authorization),
            UInt8(1) if allow_anonymous else UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
        )
        self.add_spec(spec)

    def attach_to(self, extensions: AsgiExtensions) raises AsgiError:
        """Mount a snapshot of this route table onto `extensions` prior to host startup.
        """
        extensions.set_route_table_raw(self._owner.value().handle)

    def build_path(
        self,
        route_id: UInt32,
        params: Span[CAsgiParamPair, _],
        allocator: RegionAllocator,
    ) raises AsgiError -> RegionAllocation:
        """Generate a reverse URL path via `effect_server::Route::path` into `allocator` (exact 2-phase sizing).
        """
        var p_ptr = c_size_t(0)
        if len(params) > 0:
            p_ptr = c_size_t(Int(params.unsafe_ptr()))
        var needed = c_size_t(0)
        var probe = ffi_route_build_path(
            self._owner.value().handle,
            route_id,
            p_ptr,
            c_size_t(len(params)),
            c_size_t(0),
            c_size_t(0),
            needed,
        )
        if probe != ASGI_OK and probe != ASGI_ERR_MEMORY_TOO_LARGE:
            raise AsgiError.from_status(probe)
        var out_len = Int(needed)
        var alloc: RegionAllocation
        try:
            alloc = allocator.allocate_bytes(out_len, 1)
        except err:
            raise AsgiError.from_memory(err)
        if out_len > 0:
            var written = c_size_t(0)
            var st = ffi_route_build_path(
                self._owner.value().handle,
                route_id,
                p_ptr,
                c_size_t(len(params)),
                c_size_t(Int(alloc.mutable_span().unsafe_ptr())),
                c_size_t(out_len),
                written,
            )
            if st != ASGI_OK:
                raise AsgiError.from_status(st)
        return alloc^

    def build_path_bytes(
        self,
        route_id: UInt32,
        params: Span[CAsgiParamPair, _],
        allocator: RegionAllocator,
    ) raises AsgiError -> AsgiBytes:
        var alloc = self.build_path(route_id, params, allocator)
        try:
            return AsgiBytes.from_allocation(allocator, alloc^)
        except err:
            raise AsgiError.from_memory(err)

    def build_path_string(
        self,
        route_id: UInt32,
        params: Span[CAsgiParamPair, _],
        allocator: RegionAllocator,
    ) raises AsgiError -> String:
        var alloc = self.build_path(route_id, params, allocator)
        return String(StringSpan(unsafe_from_utf8=alloc.as_span()))


@fieldwise_init
struct AsgiRouteCaptureView(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Zero-copy borrowed `(name, value)` capture view inside `EXT_ASGI_ROUTE_MATCH`.
    """

    var name: CAsgiSlice
    var value: CAsgiSlice

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def name_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self.name)

    def value_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self.value)

    def name_string(self) -> String:
        return _slice_to_string(self.name)

    def value_string(self) -> String:
        return _slice_to_string(self.value)


@fieldwise_init
struct AsgiRouteMatch(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Zero-copy view of `EXT_ASGI_ROUTE_MATCH` projected into `AsgiScope`."""

    var route_id: UInt32
    var capture_count: Int
    var _payload: CAsgiSlice

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def capture_at(self, idx: Int) -> Optional[AsgiRouteCaptureView]:
        if idx < 0 or idx >= self.capture_count:
            return None
        var total = Int(self._payload.len)
        if total < 8 or self._payload.data == c_size_t(0):
            return None
        var base = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(self._payload.data)
        )
        var pos = 8
        for i in range(self.capture_count):
            if pos + 4 > total:
                return None
            var nlen = Int(_read_u32_le(base, pos))
            pos += 4
            if pos + nlen + 4 > total:
                return None
            var name_addr = c_size_t(Int(self._payload.data) + pos)
            pos += nlen
            var vlen = Int(_read_u32_le(base, pos))
            pos += 4
            if pos + vlen > total:
                return None
            var val_addr = c_size_t(Int(self._payload.data) + pos)
            pos += vlen
            if i == idx:
                return AsgiRouteCaptureView(
                    CAsgiSlice(
                        name_addr if nlen > 0 else c_size_t(0), c_size_t(nlen)
                    ),
                    CAsgiSlice(
                        val_addr if vlen > 0 else c_size_t(0), c_size_t(vlen)
                    ),
                )
        return None

    def find_capture(
        self, name: StaticString
    ) -> Optional[Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]]:
        var target = name.as_bytes()
        var target_len = len(target)
        for i in range(self.capture_count):
            var maybe = self.capture_at(i)
            if case .some(cap) = maybe:
                if Int(cap.name.len) == target_len:
                    if target_len == 0:
                        return cap.value_bytes()
                    if cap.name.data != c_size_t(0) and _bytes_equal_ptr(
                        Pointer[UInt8, ImmUnsafeUntrackedOrigin](
                            unsafe_from_address=Int(cap.name.data)
                        ),
                        target.unsafe_ptr(),
                        target_len,
                    ):
                        return cap.value_bytes()
        return None

    def find_capture_string(self, name: StaticString) -> Optional[String]:
        var maybe = self.find_capture(name)
        if case .some(val) = maybe:
            return String(StringSpan(unsafe_from_utf8=val))
        return None


def read_scope_route_match(scope: AsgiScope) -> Optional[AsgiRouteMatch]:
    """Decode `EXT_ASGI_ROUTE_MATCH` zero-copy from `scope` if a typed route matched.
    """
    var maybe_ext = scope.find_extension(EXT_ASGI_ROUTE_MATCH)
    if case .some(ext) = maybe_ext:
        var data = ext.data
        if Int(data.len) < 8 or data.data == c_size_t(0):
            return None
        var base = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(data.data)
        )
        var route_id = _read_u32_le(base, 0)
        var cap_count = Int(_read_u32_le(base, 4))
        return AsgiRouteMatch(route_id, cap_count, data)
    return None


def read_path_capture(
    scope: AsgiScope, name: StaticString, allocator: RegionAllocator
) raises AsgiError -> Optional[RegionAllocation]:
    """Read a percent-decoded native path capture via `effect_server::path_capture` into `allocator`.
    """
    var inv = scope.invocation_handle()
    if inv == c_size_t(0):
        raise AsgiError.invalid()
    var name_slice = CAsgiSlice.from_static(name)
    var needed = c_size_t(0)
    var probe = ffi_invocation_path_capture(
        inv, name_slice, c_size_t(0), c_size_t(0), needed
    )
    if probe == ASGI_OK and Int(needed) == 0:
        try:
            return allocator.allocate_bytes(0, 1)
        except err:
            raise AsgiError.from_memory(err)
    if probe != ASGI_ERR_MEMORY_TOO_LARGE:
        return None
    var out_len = Int(needed)
    var alloc: RegionAllocation
    try:
        alloc = allocator.allocate_bytes(out_len, 1)
    except err:
        raise AsgiError.from_memory(err)
    var written = c_size_t(0)
    var st = ffi_invocation_path_capture(
        inv,
        name_slice,
        c_size_t(Int(alloc.mutable_span().unsafe_ptr())),
        c_size_t(out_len),
        written,
    )
    if st != ASGI_OK:
        raise AsgiError.from_status(st)
    return alloc^
