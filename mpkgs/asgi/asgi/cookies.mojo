"""Validated `Set-Cookie` formatting delegating directly to `effect_server::ReplyCookie::{new, deletion}`."""

from std.ffi import c_size_t
from effect import MemoryError, RegionAllocation, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from .errors import AsgiError
from .ffi import (
    ASGI_ERR_MEMORY_TOO_LARGE,
    ASGI_OK,
    ASGI_SAMESITE_LAX,
    ASGI_SAMESITE_NONE,
    ASGI_SAMESITE_STRICT,
    ASGI_SAMESITE_UNSET,
    CAsgiCookieSpec,
    CAsgiSlice,
    ffi_bridge_format_cookie,
)


enum SameSite(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """RFC 6265bis cookie `SameSite` attribute policy."""

    case strict
    case lax
    case none

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(code: UInt8) raises AsgiError -> Optional[Self]:
        match code:
            case == ASGI_SAMESITE_UNSET:
                return None
            case == ASGI_SAMESITE_STRICT:
                return Self.strict
            case == ASGI_SAMESITE_LAX:
                return Self.lax
            case == ASGI_SAMESITE_NONE:
                return Self.none
            case _:
                raise AsgiError.protocol()

    def to_c(self) -> UInt8:
        match self:
            case .strict:
                return ASGI_SAMESITE_STRICT
            case .lax:
                return ASGI_SAMESITE_LAX
            case .none:
                return ASGI_SAMESITE_NONE

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self.to_c() == other.to_c()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .strict:
                writer.write("SameSite.strict")
            case .lax:
                writer.write("SameSite.lax")
            case .none:
                writer.write("SameSite.none")


@fieldwise_init
struct CookieSpec(Copyable, Movable, UnsafeAuditedCapture):
    """Validated `Set-Cookie` descriptor formatted via `effect_server::ReplyCookie`.
    """

    var name: String
    var value: String
    var path: String
    var domain: String
    var has_max_age: Bool
    var max_age_secs: Int64
    var has_expires: Bool
    var expires_unix_secs: Int64
    var secure: Bool
    var http_only: Bool
    var partitioned: Bool
    var same_site: Optional[SameSite]
    var is_deletion: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def create(
        name: StaticString,
        value: StaticString,
        path: StaticString = "/",
        domain: StaticString = "",
        secure: Bool = True,
        http_only: Bool = True,
        same_site: Optional[SameSite] = SameSite.lax,
    ) -> Self:
        return Self(
            String(name),
            String(value),
            String(path),
            String(domain),
            False,
            Int64(0),
            False,
            Int64(0),
            secure,
            http_only,
            False,
            same_site,
            False,
        )

    @staticmethod
    def deletion(
        name: StaticString,
        path: StaticString = "/",
        domain: StaticString = "",
    ) -> Self:
        return Self(
            String(name),
            String(""),
            String(path),
            String(domain),
            False,
            Int64(0),
            False,
            Int64(0),
            False,
            False,
            False,
            None,
            True,
        )

    def with_max_age(self, seconds: Int64) -> Self:
        var next = self.copy()
        next.has_max_age = True
        next.max_age_secs = seconds
        return next^

    def with_expires(self, unix_secs: Int64) -> Self:
        var next = self.copy()
        next.has_expires = True
        next.expires_unix_secs = unix_secs
        return next^

    def with_partitioned(self, partitioned: Bool) -> Self:
        var next = self.copy()
        next.partitioned = partitioned
        return next^

    def to_c(self) -> CAsgiCookieSpec:
        var same_site_code = ASGI_SAMESITE_UNSET
        if case .some(policy) = self.same_site:
            same_site_code = policy.to_c()
        return CAsgiCookieSpec(
            CAsgiSlice.from_span(self.name.as_bytes()),
            CAsgiSlice.from_span(self.value.as_bytes()),
            CAsgiSlice.from_span(self.path.as_bytes()),
            CAsgiSlice.from_span(self.domain.as_bytes()),
            self.max_age_secs,
            self.expires_unix_secs,
            UInt8(1) if self.has_max_age else UInt8(0),
            UInt8(1) if self.has_expires else UInt8(0),
            UInt8(1) if self.secure else UInt8(0),
            UInt8(1) if self.http_only else UInt8(0),
            UInt8(1) if self.partitioned else UInt8(0),
            same_site_code,
            UInt8(1) if self.is_deletion else UInt8(0),
            UInt8(0),
        )


def format_cookie(
    spec: CookieSpec, allocator: RegionAllocator
) raises AsgiError -> RegionAllocation:
    """Format a validated `Set-Cookie` header value into `allocator` (exact 2-phase sizing).
    """
    var raw = spec.to_c()
    var needed = c_size_t(0)
    var probe = ffi_bridge_format_cookie(raw, c_size_t(0), c_size_t(0), needed)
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
        var st = ffi_bridge_format_cookie(
            raw,
            c_size_t(Int(alloc.mutable_span().unsafe_ptr())),
            c_size_t(out_len),
            written,
        )
        if st != ASGI_OK:
            raise AsgiError.from_status(st)
    return alloc^


def format_cookie_string(
    spec: CookieSpec, allocator: RegionAllocator
) raises AsgiError -> String:
    var alloc = format_cookie(spec, allocator)
    return String(StringSpan(unsafe_from_utf8=alloc.as_span()))
