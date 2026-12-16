"""Ergonomic Pyramid-style cookie builder (`MerCookie`) delegating directly to `asgi.cookies`
(`effect_server::ReplyCookie::{new, deletion}`).

Zero hand-concatenated `Set-Cookie` header strings and zero unbudgeted formatting buffers:
every formatted `Set-Cookie` value is validated by `effect_server::ReplyCookie` and staged
into the consumer's `RegionAllocator`.
"""

from effect import RegionAllocation, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    AsgiBytes,
    AsgiError,
    CookieSpec,
    SameSite,
    format_cookie,
    format_cookie_string,
)

# Convenience `SameSite` policy constants wrapping `asgi.cookies.SameSite`.
comptime SAMESITE_UNSET = SameSite(SameSite.Unset)
comptime SAMESITE_LAX = SameSite(SameSite.Lax)
comptime SAMESITE_STRICT = SameSite(SameSite.Strict)
comptime SAMESITE_NONE = SameSite(SameSite.NonePolicy)


struct MerCookie(Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable):
    """Fluent Pyramid-style `Set-Cookie` builder backed directly by `asgi.cookies.CookieSpec`.
    """

    var _spec: CookieSpec

    @staticmethod
    @inline(.always)
    def audit_capture():
        CookieSpec.audit_capture()

    def __init__(
        out self,
        name: String,
        value: String,
        path: String = String("/"),
        domain: String = String(""),
        secure: Bool = True,
        http_only: Bool = True,
        same_site: SameSite = SameSite(SameSite.Lax),
    ):
        self._spec = CookieSpec(
            name.copy(),
            value.copy(),
            path.copy(),
            domain.copy(),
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

    def __init__(out self, *, copy: Self):
        self._spec = copy._spec.copy()

    def __init__(out self, *, var spec: CookieSpec):
        self._spec = spec^

    @staticmethod
    def from_spec(spec: CookieSpec) -> Self:
        return Self(spec=spec.copy())

    @staticmethod
    def create(
        name: String,
        value: String,
        path: String = String("/"),
        domain: String = String(""),
        secure: Bool = True,
        http_only: Bool = True,
        same_site: SameSite = SameSite(SameSite.Lax),
    ) -> Self:
        return Self(
            name,
            value,
            path=path,
            domain=domain,
            secure=secure,
            http_only=http_only,
            same_site=same_site,
        )

    @staticmethod
    def deletion(
        name: String,
        path: String = String("/"),
        domain: String = String(""),
    ) -> Self:
        """Build an RFC-compliant deletion cookie delegating to `effect_server::ReplyCookie::deletion`.
        """
        return Self(
            spec=CookieSpec(
                name.copy(),
                String(""),
                path.copy(),
                domain.copy(),
                False,
                Int64(0),
                False,
                Int64(0),
                False,
                False,
                False,
                SameSite(SameSite.Unset),
                True,
            )
        )

    # -----------------------------------------------------------------------
    # Fluent Attribute Builders
    # -----------------------------------------------------------------------

    def with_path(self, path: String) -> Self:
        var next = self.copy()
        next._spec.path = path.copy()
        return next^

    def with_domain(self, domain: String) -> Self:
        var next = self.copy()
        next._spec.domain = domain.copy()
        return next^

    def with_max_age(self, seconds: Int64) -> Self:
        return Self(spec=self._spec.with_max_age(seconds))

    def with_expires(self, unix_secs: Int64) -> Self:
        return Self(spec=self._spec.with_expires(unix_secs))

    def with_http_only(self, http_only: Bool = True) -> Self:
        var next = self.copy()
        next._spec.http_only = http_only
        return next^

    def with_secure(self, secure: Bool = True) -> Self:
        var next = self.copy()
        next._spec.secure = secure
        return next^

    def with_partitioned(self, partitioned: Bool = True) -> Self:
        return Self(spec=self._spec.with_partitioned(partitioned))

    def with_same_site(self, same_site: SameSite) -> Self:
        var next = self.copy()
        next._spec.same_site = same_site
        return next^

    # -----------------------------------------------------------------------
    # Read-Only Accessors
    # -----------------------------------------------------------------------

    def spec(self) -> CookieSpec:
        return self._spec.copy()

    def name(self) -> String:
        return self._spec.name.copy()

    def value(self) -> String:
        return self._spec.value.copy()

    def path(self) -> String:
        return self._spec.path.copy()

    def domain(self) -> String:
        return self._spec.domain.copy()

    def is_secure(self) -> Bool:
        return self._spec.secure

    def is_http_only(self) -> Bool:
        return self._spec.http_only

    def is_partitioned(self) -> Bool:
        return self._spec.partitioned

    def is_deletion(self) -> Bool:
        return self._spec.is_deletion

    def same_site(self) -> SameSite:
        return self._spec.same_site

    def max_age_secs(self) -> Optional[Int64]:
        if self._spec.has_max_age:
            return self._spec.max_age_secs
        return None

    def expires_unix_secs(self) -> Optional[Int64]:
        if self._spec.has_expires:
            return self._spec.expires_unix_secs
        return None

    # -----------------------------------------------------------------------
    # Validated `Set-Cookie` Formatting (Delegated to `asgi.cookies`)
    # -----------------------------------------------------------------------

    def format_allocation(
        self, alloc: RegionAllocator
    ) raises AsgiError -> RegionAllocation:
        """Format this cookie into `alloc` via `asgi.cookies.format_cookie`."""
        return format_cookie(self._spec, alloc)

    def format_bytes(
        self, alloc: RegionAllocator
    ) raises AsgiError -> AsgiBytes:
        """Format this cookie zero-copy into `AsgiBytes` backed by `alloc`."""
        var raw = format_cookie(self._spec, alloc)
        try:
            return AsgiBytes.from_allocation(alloc, raw^)
        except err:
            raise AsgiError.from_memory(err)

    def format_string(self, alloc: RegionAllocator) raises AsgiError -> String:
        """Format this cookie as a validated `Set-Cookie` header `String` via `asgi.cookies`.
        """
        return format_cookie_string(self._spec, alloc)

    # -----------------------------------------------------------------------
    # Equality & Secret-Safe Diagnostics
    # -----------------------------------------------------------------------

    def __eq__(self, other: Self) -> Bool:
        return (
            self._spec.name == other._spec.name
            and self._spec.value == other._spec.value
            and self._spec.path == other._spec.path
            and self._spec.domain == other._spec.domain
            and self._spec.has_max_age == other._spec.has_max_age
            and self._spec.max_age_secs == other._spec.max_age_secs
            and self._spec.has_expires == other._spec.has_expires
            and self._spec.expires_unix_secs == other._spec.expires_unix_secs
            and self._spec.secure == other._spec.secure
            and self._spec.http_only == other._spec.http_only
            and self._spec.partitioned == other._spec.partitioned
            and self._spec.same_site == other._spec.same_site
            and self._spec.is_deletion == other._spec.is_deletion
        )

    def write_to(self, mut writer: Some[Writer]):
        # Never emit cookie values in diagnostics so session/auth secrets cannot leak.
        writer.write(
            "MerCookie(name=",
            self._spec.name,
            ", path=",
            self._spec.path,
            ", secure=",
            self._spec.secure,
            ", http_only=",
            self._spec.http_only,
            ", same_site=",
            self._spec.same_site,
            ", is_deletion=",
            self._spec.is_deletion,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)
