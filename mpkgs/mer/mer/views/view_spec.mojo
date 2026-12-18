"""Runtime `MerViewOptions` descriptor and `HTTP_CACHE_DISABLED` sentinel for
`@mpkgs/mer` (`mer.views.view_spec`).

Compile-time `@view_defaults` (`ViewDefaults`) and `RouteGroup` live in `mer.view_spec`
(re-exported at top-level `mer`) so `mer.views` remains strictly acyclic below
`mer.configurator`.
"""

from asgi import ASGI_METHOD_ALL_STANDARD_MASK
from effect.core.capture import UnsafeAuditedCapture
from ..config import NO_PERMISSION_REQUIRED
from ..routing import effective_route_method_mask


# Sentinel indicating HTTP cache headers are disabled (mirrors Pyramid `http_cache=None`).
comptime HTTP_CACHE_DISABLED: Int = -1


struct MerViewOptions(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Owned view configuration options mirroring Pyramid's `add_view` option bag.
    """

    var route_name: String
    var view_name: String
    var renderer: String
    var permission: String
    var wrapper: String
    var method_mask: UInt32
    var accept: String
    var http_cache_secs: Int
    var require_csrf: Bool
    var exempt_csrf: Bool
    var predicate_weight: Int
    var phash: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        route_name: String = String(""),
        view_name: String = String(""),
        renderer: String = String(""),
        permission: String = String(""),
        wrapper: String = String(""),
        method_mask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
        accept: String = String(""),
        http_cache_secs: Int = HTTP_CACHE_DISABLED,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        predicate_weight: Int = 0,
        phash: String = String(""),
    ):
        self.route_name = route_name.copy()
        self.view_name = view_name.copy()
        self.renderer = renderer.copy()
        self.permission = permission.copy()
        self.wrapper = wrapper.copy()
        self.method_mask = method_mask
        self.accept = accept.copy()
        self.http_cache_secs = http_cache_secs
        self.require_csrf = require_csrf
        self.exempt_csrf = exempt_csrf
        self.predicate_weight = predicate_weight
        self.phash = phash.copy()

    def __init__(out self, *, copy: Self):
        self.route_name = copy.route_name.copy()
        self.view_name = copy.view_name.copy()
        self.renderer = copy.renderer.copy()
        self.permission = copy.permission.copy()
        self.wrapper = copy.wrapper.copy()
        self.method_mask = copy.method_mask
        self.accept = copy.accept.copy()
        self.http_cache_secs = copy.http_cache_secs
        self.require_csrf = copy.require_csrf
        self.exempt_csrf = copy.exempt_csrf
        self.predicate_weight = copy.predicate_weight
        self.phash = copy.phash.copy()

    def has_http_cache(self) -> Bool:
        """Return True when HTTP caching is enabled (`http_cache_secs >= 0`)."""
        return self.http_cache_secs >= 0

    def requires_permission(self) -> Bool:
        """Return True when an active permission other than `NO_PERMISSION_REQUIRED` is set.
        """
        return self.permission.byte_length() > 0 and self.permission != String(
            NO_PERMISSION_REQUIRED
        )

    def is_csrf_enforced(self) -> Bool:
        """Return True when CSRF verification is enabled and not explicitly exempted.
        """
        return self.require_csrf and not self.exempt_csrf

    def effective_method_mask(self) -> UInt32:
        """Return HTTP method mask with RFC 9110 `HEAD`-to-`GET` fallback applied.
        """
        return effective_route_method_mask(self.method_mask)

    def with_route(var self, route_name: String) -> Self:
        self.route_name = route_name.copy()
        return self^

    def with_view_name(var self, view_name: String) -> Self:
        self.view_name = view_name.copy()
        return self^

    def with_renderer(var self, renderer: String) -> Self:
        self.renderer = renderer.copy()
        return self^

    def with_permission(var self, permission: String) -> Self:
        self.permission = permission.copy()
        return self^

    def with_wrapper(var self, wrapper: String) -> Self:
        self.wrapper = wrapper.copy()
        return self^

    def with_method_mask(var self, method_mask: UInt32) -> Self:
        self.method_mask = method_mask
        return self^

    def with_accept(var self, accept: String) -> Self:
        self.accept = accept.copy()
        return self^

    def with_http_cache(var self, seconds: Int) -> Self:
        self.http_cache_secs = seconds
        return self^

    def with_csrf(
        var self, require_csrf: Bool, exempt_csrf: Bool = False
    ) -> Self:
        self.require_csrf = require_csrf
        self.exempt_csrf = exempt_csrf
        return self^

    def with_predicate_weight(var self, weight: Int) -> Self:
        self.predicate_weight = weight
        return self^

    def with_phash(var self, phash: String) -> Self:
        self.phash = phash.copy()
        return self^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.route_name == other.route_name
            and self.view_name == other.view_name
            and self.renderer == other.renderer
            and self.permission == other.permission
            and self.wrapper == other.wrapper
            and self.method_mask == other.method_mask
            and self.accept == other.accept
            and self.http_cache_secs == other.http_cache_secs
            and self.require_csrf == other.require_csrf
            and self.exempt_csrf == other.exempt_csrf
            and self.predicate_weight == other.predicate_weight
            and self.phash == other.phash
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerViewOptions(route=",
            self.route_name,
            ", view=",
            self.view_name,
            ", renderer=",
            self.renderer,
            ", permission=",
            self.permission,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)
