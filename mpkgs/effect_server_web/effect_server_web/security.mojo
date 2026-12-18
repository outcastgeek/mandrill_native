"""Compile-time Web security policy proofs, `WebRuntimeHandle`, `WebAsgiHook`, and scope readers.

Provides:
- `StaticHstsPolicy[MaxAgeSeconds, IncludeSubdomains, Preload]`
- `StaticCorsPolicy[AllowAnyOrigin, AllowCredentials, MaxAgeSeconds]`
- `StaticCspDirective[Name, Value]` & `StaticCsp[...]`
- `StaticMethodOverride[HeaderName]`
- `WebRuntimeHandle` (owns consumer's dedicated `Region[WebSegment]`)
- `WebSecurityConfig`, `WebAsgiHook`, `install_web_hook`
- `ForwardedInfo`, `read_scope_web_forwarded(scope)`, `read_scope_web_nonce(scope)`
"""

from std.collections import Array
from std.collections.string import StringSpan
from std.ffi import c_size_t
from effect import MemoryError, PreparedMemory, RegionAllocator, SharedSlot
from effect.core.capture import UnsafeAuditedCapture
from asgi import EXT_WEB_FORWARDED, EXT_WEB_NONCE, AsgiExtensions, AsgiScope
from .demand import (
    WebAuthAdmissionConfig,
    WebCapacities,
    WebMemoryReport,
    WebSegmentBudget,
    export_web_region_allocator,
)
from .errors import WebError
from .ffi import (
    COMPRESS_BR,
    COMPRESS_DEFLATE,
    COMPRESS_GZIP,
    COMPRESS_NONE,
    COMPRESS_ZSTD,
    CSP_DIR_BASE_URI,
    CSP_DIR_BLOCK_ALL_MIXED_CONTENT,
    CSP_DIR_CONNECT_SRC,
    CSP_DIR_DEFAULT_SRC,
    CSP_DIR_FONT_SRC,
    CSP_DIR_FORM_ACTION,
    CSP_DIR_FRAME_ANCESTORS,
    CSP_DIR_FRAME_SRC,
    CSP_DIR_IMG_SRC,
    CSP_DIR_MEDIA_SRC,
    CSP_DIR_OBJECT_SRC,
    CSP_DIR_REPORT_TO,
    CSP_DIR_REPORT_URI,
    CSP_DIR_SANDBOX,
    CSP_DIR_SCRIPT_SRC,
    CSP_DIR_STYLE_SRC,
    CSP_DIR_UPGRADE_INSECURE_REQUESTS,
    CSP_DIR_WORKER_SRC,
    CSP_SRC_NATIVE,
    CSP_SRC_NONCE,
    CSP_SRC_NONE,
    CSP_SRC_SELF,
    CSP_SRC_STRICT_DYNAMIC,
    CSP_SRC_UNSAFE_EVAL,
    CSP_SRC_UNSAFE_INLINE,
    CWebCspDirective,
    CWebCspSource,
    CWebHeaderPair,
    CWebMemoryReport,
    CWebSecurityConfig,
    CWebSlice,
    WEB_ERR_STATUS_MEMORY_TOO_LARGE,
    WEB_HEX_NONCE_BYTES,
    WEB_OK,
    assert_web_c_abi_layouts,
    ffi_web_csp_prepared_header_bytes,
    ffi_web_ensure_otel_backend,
    ffi_web_install_asgi_hook,
    ffi_web_install_asgi_hook_with_runtime,
    ffi_web_memory_report,
    ffi_web_runtime_create,
    ffi_web_runtime_destroy,
)


# ---------------------------------------------------------------------------
# 1. Native Mojo 1.3 CSP Directive Enum & Compile-Time Policy Proofs
# ---------------------------------------------------------------------------


enum CspDirectiveKind(
    Equatable,
    TrivialRegisterPassable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed Mojo 1.3 CSP Level 3 directive selector matching `CSP_DIR_*` wire codes."""

    case default_src
    case script_src
    case style_src
    case img_src
    case font_src
    case connect_src
    case media_src
    case object_src
    case frame_src
    case worker_src
    case frame_ancestors
    case base_uri
    case form_action
    case upgrade_insecure_requests
    case block_all_mixed_content
    case sandbox
    case report_uri
    case report_to

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_wire(self) -> UInt8:
        """Encode to the C-ABI `CSP_DIR_*` wire byte (`0..=17`)."""
        match self:
            case .default_src:
                return CSP_DIR_DEFAULT_SRC
            case .script_src:
                return CSP_DIR_SCRIPT_SRC
            case .style_src:
                return CSP_DIR_STYLE_SRC
            case .img_src:
                return CSP_DIR_IMG_SRC
            case .font_src:
                return CSP_DIR_FONT_SRC
            case .connect_src:
                return CSP_DIR_CONNECT_SRC
            case .media_src:
                return CSP_DIR_MEDIA_SRC
            case .object_src:
                return CSP_DIR_OBJECT_SRC
            case .frame_src:
                return CSP_DIR_FRAME_SRC
            case .worker_src:
                return CSP_DIR_WORKER_SRC
            case .frame_ancestors:
                return CSP_DIR_FRAME_ANCESTORS
            case .base_uri:
                return CSP_DIR_BASE_URI
            case .form_action:
                return CSP_DIR_FORM_ACTION
            case .upgrade_insecure_requests:
                return CSP_DIR_UPGRADE_INSECURE_REQUESTS
            case .block_all_mixed_content:
                return CSP_DIR_BLOCK_ALL_MIXED_CONTENT
            case .sandbox:
                return CSP_DIR_SANDBOX
            case .report_uri:
                return CSP_DIR_REPORT_URI
            case .report_to:
                return CSP_DIR_REPORT_TO

    @staticmethod
    def from_wire(code: UInt8) -> Optional[Self]:
        """Decode a C-ABI `CSP_DIR_*` wire byte (`0..=17`)."""
        match code:
            case == CSP_DIR_DEFAULT_SRC:
                return Self.default_src
            case == CSP_DIR_SCRIPT_SRC:
                return Self.script_src
            case == CSP_DIR_STYLE_SRC:
                return Self.style_src
            case == CSP_DIR_IMG_SRC:
                return Self.img_src
            case == CSP_DIR_FONT_SRC:
                return Self.font_src
            case == CSP_DIR_CONNECT_SRC:
                return Self.connect_src
            case == CSP_DIR_MEDIA_SRC:
                return Self.media_src
            case == CSP_DIR_OBJECT_SRC:
                return Self.object_src
            case == CSP_DIR_FRAME_SRC:
                return Self.frame_src
            case == CSP_DIR_WORKER_SRC:
                return Self.worker_src
            case == CSP_DIR_FRAME_ANCESTORS:
                return Self.frame_ancestors
            case == CSP_DIR_BASE_URI:
                return Self.base_uri
            case == CSP_DIR_FORM_ACTION:
                return Self.form_action
            case == CSP_DIR_UPGRADE_INSECURE_REQUESTS:
                return Self.upgrade_insecure_requests
            case == CSP_DIR_BLOCK_ALL_MIXED_CONTENT:
                return Self.block_all_mixed_content
            case == CSP_DIR_SANDBOX:
                return Self.sandbox
            case == CSP_DIR_REPORT_URI:
                return Self.report_uri
            case == CSP_DIR_REPORT_TO:
                return Self.report_to
            case _:
                return None

    def directive_name(self) -> StaticString:
        """Return the standard lowercase CSP Level 3 directive name."""
        match self:
            case .default_src:
                return "default-src"
            case .script_src:
                return "script-src"
            case .style_src:
                return "style-src"
            case .img_src:
                return "img-src"
            case .font_src:
                return "font-src"
            case .connect_src:
                return "connect-src"
            case .media_src:
                return "media-src"
            case .object_src:
                return "object-src"
            case .frame_src:
                return "frame-src"
            case .worker_src:
                return "worker-src"
            case .frame_ancestors:
                return "frame-ancestors"
            case .base_uri:
                return "base-uri"
            case .form_action:
                return "form-action"
            case .upgrade_insecure_requests:
                return "upgrade-insecure-requests"
            case .block_all_mixed_content:
                return "block-all-mixed-content"
            case .sandbox:
                return "sandbox"
            case .report_uri:
                return "report-uri"
            case .report_to:
                return "report-to"

    @staticmethod
    def from_name(name: StaticString) -> Optional[Self]:
        if name == "default-src":
            return Self.default_src
        if name == "script-src":
            return Self.script_src
        if name == "style-src":
            return Self.style_src
        if name == "img-src":
            return Self.img_src
        if name == "font-src":
            return Self.font_src
        if name == "connect-src":
            return Self.connect_src
        if name == "media-src":
            return Self.media_src
        if name == "object-src":
            return Self.object_src
        if name == "frame-src":
            return Self.frame_src
        if name == "worker-src":
            return Self.worker_src
        if name == "frame-ancestors":
            return Self.frame_ancestors
        if name == "base-uri":
            return Self.base_uri
        if name == "form-action":
            return Self.form_action
        if name == "upgrade-insecure-requests":
            return Self.upgrade_insecure_requests
        if name == "block-all-mixed-content":
            return Self.block_all_mixed_content
        if name == "sandbox":
            return Self.sandbox
        if name == "report-uri":
            return Self.report_uri
        if name == "report-to":
            return Self.report_to
        return None

    def __eq__(self, other: Self) -> Bool:
        return self.to_wire() == other.to_wire()

    def write_to(self, mut writer: Some[Writer]):
        writer.write("CspDirectiveKind.", self.directive_name())


def _is_valid_http_token_name(name: StaticString) -> Bool:
    var b = name.as_bytes()
    var n = len(b)
    if n == 0:
        return False
    for i in range(n):
        var c = b[i]
        var is_alpha = (c >= UInt8(65) and c <= UInt8(90)) or (
            c >= UInt8(97) and c <= UInt8(122)
        )
        var is_digit = c >= UInt8(48) and c <= UInt8(57)
        var is_tchar = (
            is_alpha
            or is_digit
            or c == UInt8(ord("!"))
            or c == UInt8(ord("#"))
            or c == UInt8(ord("$"))
            or c == UInt8(ord("%"))
            or c == UInt8(ord("&"))
            or c == UInt8(ord("'"))
            or c == UInt8(ord("*"))
            or c == UInt8(ord("+"))
            or c == UInt8(ord("-"))
            or c == UInt8(ord("."))
            or c == UInt8(ord("^"))
            or c == UInt8(ord("_"))
            or c == UInt8(ord("`"))
            or c == UInt8(ord("|"))
            or c == UInt8(ord("~"))
        )
        if not is_tchar:
            return False
    return True


def _is_valid_csp_directive_name(name: StaticString) -> Bool:
    return (
        name == "default-src"
        or name == "script-src"
        or name == "style-src"
        or name == "img-src"
        or name == "font-src"
        or name == "connect-src"
        or name == "media-src"
        or name == "object-src"
        or name == "frame-src"
        or name == "worker-src"
        or name == "frame-ancestors"
        or name == "base-uri"
        or name == "form-action"
        or name == "upgrade-insecure-requests"
        or name == "block-all-mixed-content"
        or name == "sandbox"
        or name == "report-uri"
        or name == "report-to"
    )


def _is_csp_flag_directive(name: StaticString) -> Bool:
    return (
        name == "upgrade-insecure-requests" or name == "block-all-mixed-content"
    )


def _token_equals_none(b: Span[UInt8, _], start: Int, end: Int) -> Bool:
    if end - start != 6:
        return False
    return (
        b[start] == UInt8(ord("'"))
        and b[start + 1] == UInt8(ord("n"))
        and b[start + 2] == UInt8(ord("o"))
        and b[start + 3] == UInt8(ord("n"))
        and b[start + 4] == UInt8(ord("e"))
        and b[start + 5] == UInt8(ord("'"))
    )


def _is_valid_csp_source_list(name: StaticString, value: StaticString) -> Bool:
    var b = value.as_bytes()
    var n = len(b)
    if _is_csp_flag_directive(name):
        return n == 0
    if n == 0:
        return name == "sandbox"
    var token_count = 0
    var saw_none = False
    var i = 0
    while i < n:
        var c = b[i]
        if (
            c == UInt8(ord(";"))
            or c == UInt8(ord(","))
            or c == UInt8(13)
            or c == UInt8(10)
        ):
            return False
        if c == UInt8(32) or c == UInt8(9):
            i += 1
            continue
        var start = i
        while i < n:
            var ch = b[i]
            if (
                ch == UInt8(ord(";"))
                or ch == UInt8(ord(","))
                or ch == UInt8(13)
                or ch == UInt8(10)
            ):
                return False
            if ch == UInt8(32) or ch == UInt8(9):
                break
            i += 1
        var end = i
        token_count += 1
        if _token_equals_none(b, start, end):
            saw_none = True
    if token_count == 0:
        return name == "sandbox"
    if saw_none and token_count > 1:
        return False
    return True


struct StaticHstsPolicy[
    MaxAgeSeconds: Int,
    IncludeSubdomains: Bool,
    Preload: Bool,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Compile-time validated HSTS policy (rejects non-positive max-age or preload without subdomains).
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert (
            Self.MaxAgeSeconds > 0
        ), "HSTS max-age must be strictly positive"
        comptime assert (
            not Self.Preload or Self.IncludeSubdomains
        ), "HSTS preload requires IncludeSubdomains == True"

    @staticmethod
    def max_age_seconds() -> UInt64:
        return UInt64(Self.MaxAgeSeconds)


struct StaticCorsPolicy[
    AllowAnyOrigin: Bool,
    AllowCredentials: Bool,
    MaxAgeSeconds: Int,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Compile-time validated CORS policy (forbids wildcard origin with credentials and negative max-age).
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert not (Self.AllowCredentials and Self.AllowAnyOrigin), (
            "CORS forbids AllowCredentials == True with AllowAnyOrigin == True"
            " ('*')"
        )
        comptime assert (
            Self.MaxAgeSeconds >= 0
        ), "CORS MaxAgeSeconds must be non-negative (0 = disabled)"

    @staticmethod
    def max_age_seconds() -> UInt64:
        return UInt64(Self.MaxAgeSeconds)


struct StaticCspDirective[
    Name: StaticString,
    Value: StaticString,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Compile-time validated CSP Level 3 directive (forbids bad names, delimiters, and `'none'` combined with other sources).
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert _is_valid_csp_directive_name(
            Self.Name
        ), "Invalid CSP Level 3 directive name"
        comptime assert _is_valid_csp_source_list(Self.Name, Self.Value), (
            "Invalid CSP source list (exclusive 'none' cannot be combined with"
            " other sources)"
        )


struct StaticCsp[
    DefaultSrc: StaticString,
    ScriptSrc: StaticString,
    StyleSrc: StaticString,
    ObjectSrc: StaticString,
    FrameAncestors: StaticString,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Compile-time validated core CSP policy checking exclusivity of `'none'` across all directives.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert _is_valid_csp_source_list(
            "default-src", Self.DefaultSrc
        ), (
            "Invalid CSP default-src (exclusive 'none' cannot be combined with"
            " other sources)"
        )
        comptime assert _is_valid_csp_source_list(
            "script-src", Self.ScriptSrc
        ), (
            "Invalid CSP script-src (exclusive 'none' cannot be combined with"
            " other sources)"
        )
        comptime assert _is_valid_csp_source_list("style-src", Self.StyleSrc), (
            "Invalid CSP style-src (exclusive 'none' cannot be combined with"
            " other sources)"
        )
        comptime assert _is_valid_csp_source_list(
            "object-src", Self.ObjectSrc
        ), (
            "Invalid CSP object-src (exclusive 'none' cannot be combined with"
            " other sources)"
        )
        comptime assert _is_valid_csp_source_list(
            "frame-ancestors", Self.FrameAncestors
        ), (
            "Invalid CSP frame-ancestors (exclusive 'none' cannot be combined"
            " with other sources)"
        )


struct StaticMethodOverride[HeaderName: StaticString](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Compile-time validated HTTP token header name for safe POST method override.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert _is_valid_http_token_name(Self.HeaderName), (
            "MethodOverride header name must be a non-empty valid RFC 9110 HTTP"
            " token"
        )

    @staticmethod
    def header_name() -> StaticString:
        return Self.HeaderName


# ---------------------------------------------------------------------------
# 2. Regional `WebRuntimeHandle` (Owns Dedicated `Region[WebSegment]`)
# ---------------------------------------------------------------------------


struct _WebRuntimeOwner(Movable, UnsafeAuditedCapture):
    var handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, handle: c_size_t):
        self.handle = handle

    def __deinit__(deinit self):
        if self.handle != c_size_t(0):
            ffi_web_runtime_destroy(self.handle)


struct WebRuntimeHandle(Movable, UnsafeAuditedCapture):
    """Consumer-owned regional Web runtime backing `web.host_ext` and `web.prometheus_out`.
    """

    var _owner: SharedSlot[_WebRuntimeOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_WebRuntimeOwner]):
        self._owner = owner^

    @staticmethod
    def create(
        web_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        capacities: WebCapacities,
        budget: WebSegmentBudget,
    ) raises WebError -> Self:
        """Prepare the 2-partition `Region[WebSegment]` validated against `query_web_demand`.
        """
        assert_web_c_abi_layouts()
        var vtable = export_web_region_allocator(
            web_segment_allocator, control_memory
        )
        var status = Int32(0)
        var raw = ffi_web_runtime_create(
            vtable, capacities.to_c(), budget.to_c(), status
        )
        if status != WEB_OK or raw == c_size_t(0):
            raise WebError.from_status(status)
        try:
            var slot = (
                control_memory.reserve[_WebRuntimeOwner]()
                .initialize(_WebRuntimeOwner(raw))
                .share()
            )
            return Self(slot^)
        except mem_err:
            ffi_web_runtime_destroy(raw)
            raise WebError.memory(mem_err)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def raw_handle(self) -> c_size_t:
        return self._owner.value().handle

    def memory_report(self) raises WebError -> WebMemoryReport:
        var out = CWebMemoryReport.zeroed()
        var st = ffi_web_memory_report(self.raw_handle(), out)
        if st != WEB_OK:
            raise WebError.from_status(st)
        return WebMemoryReport.from_c(out)


# ---------------------------------------------------------------------------
# 3. Runtime `WebSecurityConfig` & `WebAsgiHook` Installation
# ---------------------------------------------------------------------------


struct WebHeaderEntry(Copyable, Movable, UnsafeAuditedCapture):
    var name: String
    var value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var name: String, var value: String):
        self.name = name^
        self.value = value^

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.value = copy.value.copy()


struct WebCspSourceConfig(Copyable, Movable, UnsafeAuditedCapture):
    var kind: UInt8
    var value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, kind: UInt8, var value: String = String("")):
        self.kind = kind
        self.value = value^

    def __init__(out self, *, copy: Self):
        self.kind = copy.kind
        self.value = copy.value.copy()

    @staticmethod
    def none_src() -> Self:
        return Self(CSP_SRC_NONE)

    @staticmethod
    def self_origin() -> Self:
        return Self(CSP_SRC_SELF)

    @staticmethod
    def nonce() -> Self:
        return Self(CSP_SRC_NONCE)

    @staticmethod
    def unsafe_inline() -> Self:
        return Self(CSP_SRC_UNSAFE_INLINE)

    @staticmethod
    def unsafe_eval() -> Self:
        return Self(CSP_SRC_UNSAFE_EVAL)

    @staticmethod
    def strict_dynamic() -> Self:
        return Self(CSP_SRC_STRICT_DYNAMIC)

    @staticmethod
    def native(var token: String) -> Self:
        return Self(CSP_SRC_NATIVE, token^)


struct WebCspDirectiveConfig(Copyable, Movable, UnsafeAuditedCapture):
    var directive_id: UInt8
    var sources: List[WebCspSourceConfig]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        directive_id: UInt8,
        var sources: List[WebCspSourceConfig] = List[WebCspSourceConfig](),
    ):
        self.directive_id = directive_id
        self.sources = sources^

    def __init__(out self, *, copy: Self):
        self.directive_id = copy.directive_id
        self.sources = copy.sources.copy()


struct WebSecurityConfig(Copyable, Movable, UnsafeAuditedCapture):
    """Complete native transport security configuration installed via `WebAsgiHook`.
    """

    var static_enabled: Bool
    var static_prefix: String
    var static_directory: String
    var static_append_index: Bool

    var compression_flags: UInt8

    var cors_enabled: Bool
    var cors_allow_any_origin: Bool
    var cors_allow_credentials: Bool
    var cors_max_age_seconds: UInt64
    var cors_origins: List[String]
    var cors_methods: List[String]
    var cors_headers: List[String]
    var cors_expose_headers: List[String]

    var body_limit_bytes: Int

    var forwarding_enabled: Bool
    var forwarding_standard_header: Bool
    var trusted_peers: List[String]
    var trusted_max_hops: Int

    var nonce_enabled: Bool

    var method_override_enabled: Bool
    var method_override_header: String
    var method_override_form_field: String
    var method_override_allowed: List[String]
    var method_override_form_body_bytes: Int
    var method_override_form_max_fields: Int

    var browser_defaults_enabled: Bool
    var referrer_policy: String
    var frame_options: String

    var csp_enabled: Bool
    var csp_report_only: Bool
    var csp_directives: List[WebCspDirectiveConfig]

    var hsts_enabled: Bool
    var hsts_max_age_seconds: UInt64
    var hsts_include_subdomains: Bool
    var hsts_preload: Bool

    var custom_headers: List[WebHeaderEntry]
    var auth_admission: WebAuthAdmissionConfig

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        self.static_enabled = False
        self.static_prefix = String("")
        self.static_directory = String("")
        self.static_append_index = False
        self.compression_flags = COMPRESS_NONE
        self.cors_enabled = False
        self.cors_allow_any_origin = False
        self.cors_allow_credentials = False
        self.cors_max_age_seconds = UInt64(0)
        self.cors_origins = List[String]()
        self.cors_methods = List[String]()
        self.cors_headers = List[String]()
        self.cors_expose_headers = List[String]()
        self.body_limit_bytes = 0
        self.forwarding_enabled = False
        self.forwarding_standard_header = False
        self.trusted_peers = List[String]()
        self.trusted_max_hops = 0
        self.nonce_enabled = False
        self.method_override_enabled = False
        self.method_override_header = String("")
        self.method_override_form_field = String("")
        self.method_override_allowed = List[String]()
        self.method_override_form_body_bytes = 0
        self.method_override_form_max_fields = 0
        self.browser_defaults_enabled = False
        self.referrer_policy = String("")
        self.frame_options = String("")
        self.csp_enabled = False
        self.csp_report_only = False
        self.csp_directives = List[WebCspDirectiveConfig]()
        self.hsts_enabled = False
        self.hsts_max_age_seconds = UInt64(0)
        self.hsts_include_subdomains = False
        self.hsts_preload = False
        self.custom_headers = List[WebHeaderEntry]()
        self.auth_admission = WebAuthAdmissionConfig.disabled()

    def __init__(out self, *, copy: Self):
        self.static_enabled = copy.static_enabled
        self.static_prefix = copy.static_prefix.copy()
        self.static_directory = copy.static_directory.copy()
        self.static_append_index = copy.static_append_index
        self.compression_flags = copy.compression_flags
        self.cors_enabled = copy.cors_enabled
        self.cors_allow_any_origin = copy.cors_allow_any_origin
        self.cors_allow_credentials = copy.cors_allow_credentials
        self.cors_max_age_seconds = copy.cors_max_age_seconds
        self.cors_origins = copy.cors_origins.copy()
        self.cors_methods = copy.cors_methods.copy()
        self.cors_headers = copy.cors_headers.copy()
        self.cors_expose_headers = copy.cors_expose_headers.copy()
        self.body_limit_bytes = copy.body_limit_bytes
        self.forwarding_enabled = copy.forwarding_enabled
        self.forwarding_standard_header = copy.forwarding_standard_header
        self.trusted_peers = copy.trusted_peers.copy()
        self.trusted_max_hops = copy.trusted_max_hops
        self.nonce_enabled = copy.nonce_enabled
        self.method_override_enabled = copy.method_override_enabled
        self.method_override_header = copy.method_override_header.copy()
        self.method_override_form_field = copy.method_override_form_field.copy()
        self.method_override_allowed = copy.method_override_allowed.copy()
        self.method_override_form_body_bytes = (
            copy.method_override_form_body_bytes
        )
        self.method_override_form_max_fields = (
            copy.method_override_form_max_fields
        )
        self.browser_defaults_enabled = copy.browser_defaults_enabled
        self.referrer_policy = copy.referrer_policy.copy()
        self.frame_options = copy.frame_options.copy()
        self.csp_enabled = copy.csp_enabled
        self.csp_report_only = copy.csp_report_only
        self.csp_directives = copy.csp_directives.copy()
        self.hsts_enabled = copy.hsts_enabled
        self.hsts_max_age_seconds = copy.hsts_max_age_seconds
        self.hsts_include_subdomains = copy.hsts_include_subdomains
        self.hsts_preload = copy.hsts_preload
        self.custom_headers = copy.custom_headers.copy()
        self.auth_admission = copy.auth_admission

    def with_static_assets(
        mut self,
        var prefix: String,
        var directory: String,
        append_index: Bool = False,
    ):
        self.static_enabled = True
        self.static_prefix = prefix^
        self.static_directory = directory^
        self.static_append_index = append_index

    def with_compression(mut self, flags: UInt8):
        self.compression_flags = flags

    def with_hsts[
        MaxAgeSeconds: Int,
        IncludeSubdomains: Bool,
        Preload: Bool,
    ](
        mut self,
        policy: StaticHstsPolicy[MaxAgeSeconds, IncludeSubdomains, Preload],
    ):
        _ = policy
        self.hsts_enabled = True
        self.hsts_max_age_seconds = UInt64(MaxAgeSeconds)
        self.hsts_include_subdomains = IncludeSubdomains
        self.hsts_preload = Preload

    def with_cors[
        AllowAnyOrigin: Bool, AllowCredentials: Bool, MaxAgeSeconds: Int
    ](
        mut self,
        policy: StaticCorsPolicy[
            AllowAnyOrigin, AllowCredentials, MaxAgeSeconds
        ],
        var origins: List[String],
        var methods: List[String],
        var headers: List[String] = List[String](),
        var expose_headers: List[String] = List[String](),
    ):
        _ = policy
        self.cors_enabled = True
        self.cors_allow_any_origin = AllowAnyOrigin
        self.cors_allow_credentials = AllowCredentials
        self.cors_max_age_seconds = UInt64(MaxAgeSeconds)
        self.cors_origins = origins^
        self.cors_methods = methods^
        self.cors_headers = headers^
        self.cors_expose_headers = expose_headers^

    def with_body_limit(mut self, limit_bytes: Int):
        self.body_limit_bytes = limit_bytes

    def with_trusted_forwarding(
        mut self,
        var peers: List[String],
        max_hops: Int,
        standard_header: Bool = False,
    ):
        self.forwarding_enabled = True
        self.forwarding_standard_header = standard_header
        self.trusted_peers = peers^
        self.trusted_max_hops = max_hops

    def with_nonce(mut self, enabled: Bool = True):
        self.nonce_enabled = enabled

    def with_method_override[
        HeaderName: StaticString
    ](
        mut self,
        policy: StaticMethodOverride[HeaderName],
        var allowed_methods: List[String],
        var form_field: String,
        form_body_bytes: Int = 0,
        form_max_fields: Int = 0,
    ):
        _ = policy
        self.method_override_enabled = True
        self.method_override_header = String(HeaderName)
        self.method_override_form_field = form_field^
        self.method_override_allowed = allowed_methods^
        self.method_override_form_body_bytes = form_body_bytes
        self.method_override_form_max_fields = form_max_fields

    def with_browser_defaults(
        mut self, var referrer_policy: String, var frame_options: String
    ):
        self.browser_defaults_enabled = True
        self.referrer_policy = referrer_policy^
        self.frame_options = frame_options^

    def add_csp_directive(
        mut self,
        directive_id: UInt8,
        var sources: List[WebCspSourceConfig],
        report_only: Bool = False,
    ):
        self.csp_enabled = True
        self.csp_report_only = report_only
        self.csp_directives.append(
            WebCspDirectiveConfig(directive_id, sources^)
        )

    def add_csp_directive_kind(
        mut self,
        directive: CspDirectiveKind,
        var sources: List[WebCspSourceConfig],
        report_only: Bool = False,
    ):
        """Register a CSP directive using the typed `CspDirectiveKind` enum."""
        self.add_csp_directive(directive.to_wire(), sources^, report_only)

    def add_custom_header(mut self, var name: String, var value: String):
        self.custom_headers.append(WebHeaderEntry(name^, value^))

    def with_auth_admission(
        mut self,
        auth_max_in_flight: UInt32,
        auth_queue_limit: UInt32 = UInt32(0),
    ):
        """Configure regional `PreparedProviderAdmission` (and optional bounded waiter queue)
        bounding `authentication`, `authorization`, and `antiforgery` security stages.
        """
        self.auth_admission = WebAuthAdmissionConfig(
            auth_max_in_flight, auth_queue_limit
        )

    def with_auth_admission_config(mut self, config: WebAuthAdmissionConfig):
        """Assign an explicit `WebAuthAdmissionConfig`."""
        self.auth_admission = config

    def prepared_csp_header_bytes(
        self, nonce_bytes: Int = WEB_HEX_NONCE_BYTES
    ) raises WebError -> Int:
        """Query exact rendered CSP header byte length via untouched Rust
        `Csp::prepared_header_bytes(nonce_bytes)` (returns `0` when CSP is disabled).
        """
        if not self.csp_enabled:
            return 0
        return query_csp_header_bytes(self.csp_directives, nonce_bytes)


struct WebAsgiHook(Copyable, Movable, UnsafeAuditedCapture):
    """Composable `AsgiExtensionHook` wrapper for `WebSecurityConfig`."""

    var config: WebSecurityConfig

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var config: WebSecurityConfig):
        self.config = config^

    def __init__(out self, *, copy: Self):
        self.config = copy.config.copy()

    def install(self, extensions: AsgiExtensions) raises WebError:
        install_web_hook(extensions, self.config)

    def install_with_runtime(
        self, runtime: WebRuntimeHandle, extensions: AsgiExtensions
    ) raises WebError:
        ensure_web_otel_backend(runtime, extensions)
        install_web_hook_with_runtime(runtime, extensions, self.config)


def ensure_web_otel_backend(
    runtime: WebRuntimeHandle, extensions: AsgiExtensions
) raises WebError:
    """Attach a properly sized noop OTel backend in `Region[WebSegment]` if `otel` is compiled in and no live OTel hook is attached.
    """
    var st = ffi_web_ensure_otel_backend(
        runtime.raw_handle(), extensions.raw_handle()
    )
    if st != WEB_OK:
        raise WebError.from_status(st)


def _slices_from_strings(items: List[String]) -> List[CWebSlice]:
    var n = len(items)
    var out = List[CWebSlice](capacity=n)
    for i in range(n):
        out.append(CWebSlice.from_span(items[i].as_bytes()))
    return out^


def query_csp_header_bytes(
    directives: List[WebCspDirectiveConfig],
    nonce_bytes: Int = WEB_HEX_NONCE_BYTES,
) raises WebError -> Int:
    """Query exact rendered CSP header byte length via untouched Rust
    `Csp::prepared_header_bytes(nonce_bytes)` (zero magic numbers, zero silent clamps).
    """
    assert_web_c_abi_layouts()
    if nonce_bytes < 0:
        raise WebError.configuration(
            String("CSP nonce_bytes cannot be negative")
        )
    var total_sources = 0
    for i in range(len(directives)):
        total_sources += len(directives[i].sources)
    var flat_sources = List[CWebCspSource](capacity=total_sources)
    var dir_offsets = List[Int](capacity=len(directives))
    for i in range(len(directives)):
        dir_offsets.append(len(flat_sources))
        var m = len(directives[i].sources)
        for j in range(m):
            flat_sources.append(
                CWebCspSource(
                    CWebSlice.from_span(
                        directives[i].sources[j].value.as_bytes()
                    ),
                    directives[i].sources[j].kind,
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                )
            )
    var c_dirs = List[CWebCspDirective](capacity=len(directives))
    for i in range(len(directives)):
        var cnt = len(directives[i].sources)
        var src_ptr = c_size_t(0)
        if cnt > 0:
            src_ptr = c_size_t(
                Int(flat_sources.unsafe_ptr().unsafe_offset(dir_offsets[i]))
            )
        c_dirs.append(
            CWebCspDirective(
                src_ptr,
                c_size_t(cnt),
                directives[i].directive_id,
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
            )
        )
    var dirs_ptr = c_size_t(0)
    if len(c_dirs) > 0:
        dirs_ptr = c_size_t(Int(c_dirs.unsafe_ptr()))
    var out_bytes = c_size_t(0)
    var st = ffi_web_csp_prepared_header_bytes(
        dirs_ptr, c_size_t(len(c_dirs)), c_size_t(nonce_bytes), out_bytes
    )
    _ = c_dirs^
    _ = flat_sources^
    _ = dir_offsets^
    if st != WEB_OK:
        raise WebError.from_status(st)
    return Int(out_bytes)


def validate_csp_response_header_sizing(
    config: WebSecurityConfig,
    response_header_buffers: Int,
    response_header_bytes: Int,
    nonce_bytes: Int = WEB_HEX_NONCE_BYTES,
) raises WebError -> Int:
    """Validate consumer `AsgiExtensions.enable_endpoint_byte_pools` response-header pool sizing
    against exact `Csp::prepared_header_bytes` (zero magic numbers, zero silent clamps).

    Returns exact required CSP header bytes (or `0` when CSP is disabled).
    """
    if response_header_buffers < 0 or response_header_bytes < 0:
        raise WebError.configuration(
            String(
                "response_header_buffers and response_header_bytes cannot be"
                " negative"
            )
        )
    if (response_header_buffers == 0) != (response_header_bytes == 0):
        raise WebError.configuration(
            String(
                "response_header_buffers and response_header_bytes must both be"
                " zero or both positive"
            )
        )
    var required = config.prepared_csp_header_bytes(nonce_bytes)
    if (
        response_header_buffers > 0
        and required > 0
        and response_header_bytes < required
    ):
        raise WebError.from_status(WEB_ERR_STATUS_MEMORY_TOO_LARGE)
    return required


def _install_web_hook_impl(
    runtime_handle: c_size_t,
    use_runtime: Bool,
    extensions: AsgiExtensions,
    config: WebSecurityConfig,
) raises WebError:
    assert_web_c_abi_layouts()
    if (
        config.body_limit_bytes < 0
        or config.trusted_max_hops < 0
        or config.method_override_form_body_bytes < 0
        or config.method_override_form_max_fields < 0
    ):
        raise WebError.configuration(
            String(
                "WebSecurityConfig byte limits, hops, and field counts cannot"
                " be negative"
            )
        )
    var cors_origins_c = _slices_from_strings(config.cors_origins)
    var cors_methods_c = _slices_from_strings(config.cors_methods)
    var cors_headers_c = _slices_from_strings(config.cors_headers)
    var cors_expose_c = _slices_from_strings(config.cors_expose_headers)
    var trusted_peers_c = _slices_from_strings(config.trusted_peers)
    var override_allowed_c = _slices_from_strings(
        config.method_override_allowed
    )

    var custom_hdrs_c = List[CWebHeaderPair](
        capacity=len(config.custom_headers)
    )
    for i in range(len(config.custom_headers)):
        custom_hdrs_c.append(
            CWebHeaderPair(
                CWebSlice.from_span(config.custom_headers[i].name.as_bytes()),
                CWebSlice.from_span(config.custom_headers[i].value.as_bytes()),
            )
        )

    # Flatten all CSP source slices into one contiguous buffer so inner pointers never move.
    var total_sources = 0
    for i in range(len(config.csp_directives)):
        total_sources += len(config.csp_directives[i].sources)
    var flat_sources = List[CWebCspSource](capacity=total_sources)
    var dir_offsets = List[Int](capacity=len(config.csp_directives))
    for i in range(len(config.csp_directives)):
        dir_offsets.append(len(flat_sources))
        var m = len(config.csp_directives[i].sources)
        for j in range(m):
            flat_sources.append(
                CWebCspSource(
                    CWebSlice.from_span(
                        config.csp_directives[i].sources[j].value.as_bytes()
                    ),
                    config.csp_directives[i].sources[j].kind,
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                )
            )
    var c_dirs = List[CWebCspDirective](capacity=len(config.csp_directives))
    for i in range(len(config.csp_directives)):
        var cnt = len(config.csp_directives[i].sources)
        var src_ptr = c_size_t(0)
        if cnt > 0:
            src_ptr = c_size_t(
                Int(flat_sources.unsafe_ptr().unsafe_offset(dir_offsets[i]))
            )
        c_dirs.append(
            CWebCspDirective(
                src_ptr,
                c_size_t(cnt),
                config.csp_directives[i].directive_id,
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
                UInt8(0),
            )
        )

    var raw = CWebSecurityConfig.empty()
    raw.static_prefix = CWebSlice.from_span(config.static_prefix.as_bytes())
    raw.static_directory = CWebSlice.from_span(
        config.static_directory.as_bytes()
    )
    if len(cors_origins_c) > 0:
        raw.cors_origins = c_size_t(Int(cors_origins_c.unsafe_ptr()))
        raw.cors_origin_count = c_size_t(len(cors_origins_c))
    if len(cors_methods_c) > 0:
        raw.cors_methods = c_size_t(Int(cors_methods_c.unsafe_ptr()))
        raw.cors_method_count = c_size_t(len(cors_methods_c))
    if len(cors_headers_c) > 0:
        raw.cors_headers = c_size_t(Int(cors_headers_c.unsafe_ptr()))
        raw.cors_header_count = c_size_t(len(cors_headers_c))
    if len(cors_expose_c) > 0:
        raw.cors_expose_headers = c_size_t(Int(cors_expose_c.unsafe_ptr()))
        raw.cors_expose_header_count = c_size_t(len(cors_expose_c))
    raw.cors_max_age_seconds = config.cors_max_age_seconds
    raw.body_limit_bytes = c_size_t(config.body_limit_bytes)
    if len(trusted_peers_c) > 0:
        raw.trusted_peers = c_size_t(Int(trusted_peers_c.unsafe_ptr()))
        raw.trusted_peer_count = c_size_t(len(trusted_peers_c))
    raw.trusted_max_hops = c_size_t(config.trusted_max_hops)
    raw.method_override_header = CWebSlice.from_span(
        config.method_override_header.as_bytes()
    )
    raw.method_override_form_field = CWebSlice.from_span(
        config.method_override_form_field.as_bytes()
    )
    if len(override_allowed_c) > 0:
        raw.method_override_allowed = c_size_t(
            Int(override_allowed_c.unsafe_ptr())
        )
        raw.method_override_allowed_count = c_size_t(len(override_allowed_c))
    raw.method_override_form_body_bytes = c_size_t(
        config.method_override_form_body_bytes
    )
    raw.method_override_form_max_fields = c_size_t(
        config.method_override_form_max_fields
    )
    raw.referrer_policy = CWebSlice.from_span(config.referrer_policy.as_bytes())
    raw.frame_options = CWebSlice.from_span(config.frame_options.as_bytes())
    if len(c_dirs) > 0:
        raw.csp_directives = c_size_t(Int(c_dirs.unsafe_ptr()))
        raw.csp_directive_count = c_size_t(len(c_dirs))
    raw.hsts_max_age_seconds = config.hsts_max_age_seconds
    if len(custom_hdrs_c) > 0:
        raw.custom_headers = c_size_t(Int(custom_hdrs_c.unsafe_ptr()))
        raw.custom_header_count = c_size_t(len(custom_hdrs_c))

    raw.static_enabled = UInt8(1) if config.static_enabled else UInt8(0)
    raw.static_append_index = UInt8(1) if config.static_append_index else UInt8(
        0
    )
    raw.compression_flags = config.compression_flags
    raw.cors_enabled = UInt8(1) if config.cors_enabled else UInt8(0)
    raw.cors_allow_any_origin = UInt8(
        1
    ) if config.cors_allow_any_origin else UInt8(0)
    raw.cors_allow_credentials = UInt8(
        1
    ) if config.cors_allow_credentials else UInt8(0)
    raw.forwarding_enabled = UInt8(1) if config.forwarding_enabled else UInt8(0)
    raw.forwarding_standard_header = UInt8(
        1
    ) if config.forwarding_standard_header else UInt8(0)
    raw.nonce_enabled = UInt8(1) if config.nonce_enabled else UInt8(0)
    raw.method_override_enabled = UInt8(
        1
    ) if config.method_override_enabled else UInt8(0)
    raw.browser_defaults_enabled = UInt8(
        1
    ) if config.browser_defaults_enabled else UInt8(0)
    raw.csp_enabled = UInt8(1) if config.csp_enabled else UInt8(0)
    raw.csp_report_only = UInt8(1) if config.csp_report_only else UInt8(0)
    raw.hsts_enabled = UInt8(1) if config.hsts_enabled else UInt8(0)
    raw.hsts_include_subdomains = UInt8(
        1
    ) if config.hsts_include_subdomains else UInt8(0)
    raw.hsts_preload = UInt8(1) if config.hsts_preload else UInt8(0)
    raw.auth_admission = config.auth_admission.to_c()

    var st: Int32
    if use_runtime:
        st = ffi_web_install_asgi_hook_with_runtime(
            runtime_handle, extensions.raw_handle(), raw
        )
    else:
        st = ffi_web_install_asgi_hook(extensions.raw_handle(), raw)
    # Keep backing lists alive strictly across the FFI call.
    _ = cors_origins_c^
    _ = cors_methods_c^
    _ = cors_headers_c^
    _ = cors_expose_c^
    _ = trusted_peers_c^
    _ = override_allowed_c^
    _ = custom_hdrs_c^
    _ = c_dirs^
    _ = flat_sources^
    _ = dir_offsets^
    if st != WEB_OK:
        raise WebError.from_status(st)


def install_web_hook(
    extensions: AsgiExtensions, config: WebSecurityConfig
) raises WebError:
    """Install `WebAsgiHook` onto `AsgiExtensions` (Tower layers + pre-routing + universal `after_response`).

    When `config.auth_admission.is_enabled()` is True, use `install_web_hook_with_runtime`
    so `PreparedProviderAdmission` is provisioned strictly inside `Region[WebSegment]`.
    """
    _install_web_hook_impl(c_size_t(0), False, extensions, config)


def install_web_hook_with_runtime(
    runtime: WebRuntimeHandle,
    extensions: AsgiExtensions,
    config: WebSecurityConfig,
) raises WebError:
    """Install `WebAsgiHook` backed by `runtime`'s `Region[WebSegment]` onto `AsgiExtensions`,
    provisioning regional `PreparedProviderAdmission` when `config.auth_admission` is enabled.
    """
    _install_web_hook_impl(runtime.raw_handle(), True, extensions, config)


# ---------------------------------------------------------------------------
# 4. Request Scope Extension Readers (`EXT_WEB_FORWARDED`, `EXT_WEB_NONCE`)
# ---------------------------------------------------------------------------


struct ForwardedInfo(Copyable, Movable, UnsafeAuditedCapture):
    """Decoded validated transport forwarding metadata projected by `WebAsgiHook`.
    """

    var client_ip: String
    var scheme: String
    var authority: String
    var is_https: Bool
    var has_scheme: Bool
    var has_authority: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var client_ip: String,
        var scheme: String,
        var authority: String,
        is_https: Bool,
        has_scheme: Bool,
        has_authority: Bool,
    ):
        self.client_ip = client_ip^
        self.scheme = scheme^
        self.authority = authority^
        self.is_https = is_https
        self.has_scheme = has_scheme
        self.has_authority = has_authority

    def __init__(out self, *, copy: Self):
        self.client_ip = copy.client_ip.copy()
        self.scheme = copy.scheme.copy()
        self.authority = copy.authority.copy()
        self.is_https = copy.is_https
        self.has_scheme = copy.has_scheme
        self.has_authority = copy.has_authority


def _read_u16_le(ptr: Pointer[UInt8, ImmUnsafeUntrackedOrigin], offset: Int) -> Int:
    return Int(ptr[unsafe_offset=offset]) | (
        Int(ptr[unsafe_offset=offset + 1]) << 8
    )


def _read_utf8(
    ptr: Pointer[UInt8, ImmUnsafeUntrackedOrigin], offset: Int, length: Int
) -> String:
    if length <= 0:
        return String("")
    var sp = Span[UInt8, ImmUnsafeUntrackedOrigin](
        unsafe_ptr=ptr.unsafe_offset(offset), length=length
    )
    return String(StringSpan(unsafe_from_utf8=sp))


# Binary wire format constants matching `mpkgs/effect_server_web/rust/src/hook.rs`.
comptime _FORWARDED_WIRE_VERSION = UInt8(1)
comptime _FORWARDED_WIRE_HEADER_BYTES = 8
comptime _FORWARDED_FLAG_IS_HTTPS = UInt8(1) << 0
comptime _FORWARDED_FLAG_HAS_SCHEME = UInt8(1) << 1
comptime _FORWARDED_FLAG_HAS_AUTHORITY = UInt8(1) << 2


def read_scope_web_forwarded(scope: AsgiScope) -> Optional[ForwardedInfo]:
    """Read validated `ForwardedTransport` metadata projected into `EXT_WEB_FORWARDED`.
    """
    var ext_opt = scope.find_extension(EXT_WEB_FORWARDED)
    guard case .some(ext) = ext_opt else:
        return None
    var raw_len = Int(ext.data.len)
    if ext.data.data == c_size_t(0) or raw_len < _FORWARDED_WIRE_HEADER_BYTES:
        return None
    var ptr = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=Int(ext.data.data)
    )
    var version = ptr[unsafe_offset=0]
    if version != _FORWARDED_WIRE_VERSION:
        return None
    var flags = ptr[unsafe_offset=1]
    var c_len = _read_u16_le(ptr, 2)
    var s_len = _read_u16_le(ptr, 4)
    var a_len = _read_u16_le(ptr, 6)
    if _FORWARDED_WIRE_HEADER_BYTES + c_len + s_len + a_len > raw_len:
        return None
    var client_ip = _read_utf8(ptr, _FORWARDED_WIRE_HEADER_BYTES, c_len)
    var scheme = _read_utf8(ptr, _FORWARDED_WIRE_HEADER_BYTES + c_len, s_len)
    var authority = _read_utf8(
        ptr, _FORWARDED_WIRE_HEADER_BYTES + c_len + s_len, a_len
    )
    return ForwardedInfo(
        client_ip^,
        scheme^,
        authority^,
        (flags & _FORWARDED_FLAG_IS_HTTPS) != UInt8(0),
        (flags & _FORWARDED_FLAG_HAS_SCHEME) != UInt8(0),
        (flags & _FORWARDED_FLAG_HAS_AUTHORITY) != UInt8(0),
    )


def read_scope_web_nonce(scope: AsgiScope) -> Optional[String]:
    """Read the per-request cryptographic CSP `ResponseNonce` projected into `EXT_WEB_NONCE`.
    """
    var ext_opt = scope.find_extension(EXT_WEB_NONCE)
    guard case .some(ext) = ext_opt else:
        return None
    var raw_len = Int(ext.data.len)
    if ext.data.data == c_size_t(0) or raw_len <= 0:
        return None
    var ptr = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=Int(ext.data.data)
    )
    return _read_utf8(ptr, 0, raw_len)
