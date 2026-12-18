"""Typed Pyramid-style HTTP exception hierarchy (`HttpError`), RFC 9457 Problem serialization
over `asgi.problem` (`effect_server::{HttpProblem, ValidationProblem}`), and closed-sum
`MerError[E]` for `Effect[A, MerError[E], R]`.

Zero hand-concatenated JSON, zero magic numbers, zero silent clamps, and zero global-heap
serialization buffers outside consumer-supplied `RegionAllocator` budgets.
"""

from std.sys import align_of, size_of
from std.utils import Variant
from effect import MemoryError, RegionAllocation, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    AsgiBytes,
    AsgiError,
    CAsgiValidationErrorEntry,
    HttpProblem,
    PROBLEM_JSON_CONTENT_TYPE,
    ValidationErrorEntry as _AsgiValidationErrorEntry,
    render_problem_bytes,
    render_problem_string,
    render_validation_problem_bytes,
    render_validation_problem_string,
)
from effect_sql import SqlError
from effect_server_identity import IdentityError
from effect_server_web import (
    WEB_ERR_AVAILABILITY,
    WEB_ERR_MEMORY,
    WEB_ERR_METADATA,
    WEB_ERR_REJECTED,
    WebError,
)
from ..config.actions import static_str_eq
from ..config.budget import MerBudgetError

# ---------------------------------------------------------------------------
# Authoritative RFC 9457 / MerError Constants
# ---------------------------------------------------------------------------

# RFC 9457 Section 4.2.1 default problem type URI when no custom URI is set.
comptime RFC9457_DEFAULT_TYPE_URI: StaticString = StaticString("about:blank")

# Closed-sum discriminants for `MerError[E]`.
comptime MER_ERR_HTTP: Int = 1
comptime MER_ERR_DOMAIN: Int = 2
comptime MER_ERR_ASGI: Int = 3
comptime MER_ERR_MEMORY: Int = 4
comptime MER_ERR_CONFIG: Int = 5
comptime MER_ERR_CSRF: Int = 6
comptime MER_ERR_FORBIDDEN: Int = 7
comptime MER_ERR_NOT_FOUND: Int = 8
comptime MER_ERR_RENDERER: Int = 9
comptime MER_ERR_TRAVERSAL: Int = 10
comptime MER_ERR_BUDGET: Int = 11
comptime MER_ERR_WEB: Int = 12
comptime MER_ERR_SQL: Int = 13
comptime MER_ERR_IDENTITY: Int = 14


# ---------------------------------------------------------------------------
# 1. Owned Validation Error Entry (for RFC 9457 `ValidationProblem`)
# ---------------------------------------------------------------------------


@fieldwise_init
struct ValidationErrorEntry(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Owned `(field, message)` validation error item attached to `HttpError`.
    """

    var field: String
    var message: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_static(field: StaticString, message: StaticString) -> Self:
        return Self(String(field), String(message))

    def __eq__(self, other: Self) -> Bool:
        return self.field == other.field and self.message == other.message

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.field, ": ", self.message)

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write(
            "ValidationErrorEntry(field=",
            self.field,
            ", message=",
            self.message,
            ")",
        )


# ---------------------------------------------------------------------------
# 2. Typed Pyramid HTTP Exception Value (`HttpError`, 2xx–5xx)
# ---------------------------------------------------------------------------


struct HttpError(Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable):
    """Typed HTTP status/redirect/error value mirroring Pyramid's `pyramid.httpexceptions`.

    Carries explicit RFC 9110 metadata (`location`, `allow_header`, `retry_after_secs`,
    `www_authenticate`) and RFC 9457 Problem metadata (`type_uri`, `title`, `detail`,
    `instance`, `validation_errors`), delegating JSON serialization directly to `asgi.problem`.
    """

    var status_code: UInt16
    var title: StaticString
    var detail: String
    var location: String
    var type_uri: StaticString
    var instance: String
    var allow_header: String
    var retry_after_secs: Optional[Int]
    var www_authenticate: String
    var validation_errors: List[ValidationErrorEntry]

    @staticmethod
    @inline(.always)
    def audit_capture():
        ValidationErrorEntry.audit_capture()

    def __init__(
        out self,
        status_code: UInt16,
        title: StaticString,
        detail: String = String(""),
        location: String = String(""),
        type_uri: StaticString = RFC9457_DEFAULT_TYPE_URI,
        instance: String = String(""),
        allow_header: String = String(""),
        retry_after_secs: Optional[Int] = None,
        www_authenticate: String = String(""),
        var validation_errors: List[ValidationErrorEntry] = List[
            ValidationErrorEntry
        ](),
    ):
        self.status_code = status_code
        self.title = title
        self.detail = detail.copy()
        self.location = location.copy()
        self.type_uri = type_uri
        self.instance = instance.copy()
        self.allow_header = allow_header.copy()
        var retry_copy: Optional[Int] = None
        if case .some(secs) = retry_after_secs:
            retry_copy = secs
        self.retry_after_secs = retry_copy^
        self.www_authenticate = www_authenticate.copy()
        self.validation_errors = validation_errors^

    def __init__(out self, *, copy: Self):
        self.status_code = copy.status_code
        self.title = copy.title
        self.detail = copy.detail.copy()
        self.location = copy.location.copy()
        self.type_uri = copy.type_uri
        self.instance = copy.instance.copy()
        self.allow_header = copy.allow_header.copy()
        var retry_copy: Optional[Int] = None
        if case .some(secs) = copy.retry_after_secs:
            retry_copy = secs
        self.retry_after_secs = retry_copy^
        self.www_authenticate = copy.www_authenticate.copy()
        self.validation_errors = copy.validation_errors.copy()

    # -----------------------------------------------------------------------
    # 2xx Successful
    # -----------------------------------------------------------------------

    @staticmethod
    def ok(detail: String = String("")) -> Self:
        return Self(UInt16(200), StaticString("OK"), detail=detail)

    @staticmethod
    def created(
        detail: String = String(""), location: String = String("")
    ) -> Self:
        return Self(
            UInt16(201),
            StaticString("Created"),
            detail=detail,
            location=location,
        )

    @staticmethod
    def accepted(detail: String = String("")) -> Self:
        return Self(UInt16(202), StaticString("Accepted"), detail=detail)

    @staticmethod
    def no_content() -> Self:
        return Self(UInt16(204), StaticString("No Content"))

    # -----------------------------------------------------------------------
    # 3xx Redirection
    # -----------------------------------------------------------------------

    @staticmethod
    def moved_permanently(
        location: String, detail: String = String("")
    ) -> Self:
        return Self(
            UInt16(301),
            StaticString("Moved Permanently"),
            detail=detail,
            location=location,
        )

    @staticmethod
    def found(location: String, detail: String = String("")) -> Self:
        return Self(
            UInt16(302),
            StaticString("Found"),
            detail=detail,
            location=location,
        )

    @staticmethod
    def see_other(location: String, detail: String = String("")) -> Self:
        return Self(
            UInt16(303),
            StaticString("See Other"),
            detail=detail,
            location=location,
        )

    @staticmethod
    def not_modified() -> Self:
        return Self(UInt16(304), StaticString("Not Modified"))

    @staticmethod
    def temporary_redirect(
        location: String, detail: String = String("")
    ) -> Self:
        return Self(
            UInt16(307),
            StaticString("Temporary Redirect"),
            detail=detail,
            location=location,
        )

    @staticmethod
    def permanent_redirect(
        location: String, detail: String = String("")
    ) -> Self:
        return Self(
            UInt16(308),
            StaticString("Permanent Redirect"),
            detail=detail,
            location=location,
        )

    # -----------------------------------------------------------------------
    # 4xx Client Error
    # -----------------------------------------------------------------------

    @staticmethod
    def bad_request(detail: String = String("")) -> Self:
        return Self(UInt16(400), StaticString("Bad Request"), detail=detail)

    @staticmethod
    def unauthorized(
        detail: String = String(""), www_authenticate: String = String("")
    ) -> Self:
        return Self(
            UInt16(401),
            StaticString("Unauthorized"),
            detail=detail,
            www_authenticate=www_authenticate,
        )

    @staticmethod
    def forbidden(detail: String = String("")) -> Self:
        return Self(UInt16(403), StaticString("Forbidden"), detail=detail)

    @staticmethod
    def not_found(detail: String = String("")) -> Self:
        return Self(UInt16(404), StaticString("Not Found"), detail=detail)

    @staticmethod
    def method_not_allowed(
        allow: String = String(""), detail: String = String("")
    ) -> Self:
        return Self(
            UInt16(405),
            StaticString("Method Not Allowed"),
            detail=detail,
            allow_header=allow,
        )

    @staticmethod
    def not_acceptable(detail: String = String("")) -> Self:
        return Self(UInt16(406), StaticString("Not Acceptable"), detail=detail)

    @staticmethod
    def conflict(detail: String = String("")) -> Self:
        return Self(UInt16(409), StaticString("Conflict"), detail=detail)

    @staticmethod
    def gone(detail: String = String("")) -> Self:
        return Self(UInt16(410), StaticString("Gone"), detail=detail)

    @staticmethod
    def precondition_failed(detail: String = String("")) -> Self:
        return Self(
            UInt16(412), StaticString("Precondition Failed"), detail=detail
        )

    @staticmethod
    def payload_too_large(detail: String = String("")) -> Self:
        return Self(
            UInt16(413), StaticString("Payload Too Large"), detail=detail
        )

    @staticmethod
    def unsupported_media_type(detail: String = String("")) -> Self:
        return Self(
            UInt16(415), StaticString("Unsupported Media Type"), detail=detail
        )

    @staticmethod
    def unprocessable_entity(
        detail: String = String(""),
        var validation_errors: Optional[List[ValidationErrorEntry]] = None,
    ) -> Self:
        var errs = List[ValidationErrorEntry]()
        if validation_errors:
            errs = validation_errors.take()
        return Self(
            UInt16(422),
            StaticString("Unprocessable Entity"),
            detail=detail,
            validation_errors=errs^,
        )

    @staticmethod
    def too_many_requests(
        detail: String = String(""),
        retry_after_secs: Optional[Int] = None,
    ) -> Self:
        return Self(
            UInt16(429),
            StaticString("Too Many Requests"),
            detail=detail,
            retry_after_secs=retry_after_secs,
        )

    # -----------------------------------------------------------------------
    # 5xx Server Error
    # -----------------------------------------------------------------------

    @staticmethod
    def internal_server_error(detail: String = String("")) -> Self:
        return Self(
            UInt16(500), StaticString("Internal Server Error"), detail=detail
        )

    @staticmethod
    def not_implemented(detail: String = String("")) -> Self:
        return Self(UInt16(501), StaticString("Not Implemented"), detail=detail)

    @staticmethod
    def bad_gateway(detail: String = String("")) -> Self:
        return Self(UInt16(502), StaticString("Bad Gateway"), detail=detail)

    @staticmethod
    def service_unavailable(
        detail: String = String(""),
        retry_after_secs: Optional[Int] = None,
    ) -> Self:
        return Self(
            UInt16(503),
            StaticString("Service Unavailable"),
            detail=detail,
            retry_after_secs=retry_after_secs,
        )

    @staticmethod
    def gateway_timeout(detail: String = String("")) -> Self:
        return Self(UInt16(504), StaticString("Gateway Timeout"), detail=detail)

    # -----------------------------------------------------------------------
    # Fluent Metadata Modifiers
    # -----------------------------------------------------------------------

    def with_detail(self, detail: String) -> Self:
        var next = self.copy()
        next.detail = detail.copy()
        return next^

    def with_location(self, location: String) -> Self:
        var next = self.copy()
        next.location = location.copy()
        return next^

    def with_type_uri(self, type_uri: StaticString) -> Self:
        var next = self.copy()
        next.type_uri = type_uri
        return next^

    def with_instance(self, instance: String) -> Self:
        var next = self.copy()
        next.instance = instance.copy()
        return next^

    def with_allow(self, allow: String) -> Self:
        var next = self.copy()
        next.allow_header = allow.copy()
        return next^

    def with_retry_after(self, seconds: Int) -> Self:
        var next = self.copy()
        next.retry_after_secs = seconds
        return next^

    def with_www_authenticate(self, challenge: String) -> Self:
        var next = self.copy()
        next.www_authenticate = challenge.copy()
        return next^

    def with_validation_error(self, field: String, message: String) -> Self:
        var next = self.copy()
        next.validation_errors.append(
            ValidationErrorEntry(field.copy(), message.copy())
        )
        return next^

    # -----------------------------------------------------------------------
    # Status & Content Predicates
    # -----------------------------------------------------------------------

    def is_successful(self) -> Bool:
        return self.status_code >= UInt16(200) and self.status_code < UInt16(
            300
        )

    def is_redirect(self) -> Bool:
        return self.status_code >= UInt16(300) and self.status_code < UInt16(
            400
        )

    def is_client_error(self) -> Bool:
        return self.status_code >= UInt16(400) and self.status_code < UInt16(
            500
        )

    def is_server_error(self) -> Bool:
        return self.status_code >= UInt16(500) and self.status_code < UInt16(
            600
        )

    def is_not_found(self) -> Bool:
        return self.status_code == UInt16(404)

    def is_forbidden(self) -> Bool:
        return self.status_code == UInt16(403)

    def has_validation_errors(self) -> Bool:
        return len(self.validation_errors) > 0

    def is_bodyless(self) -> Bool:
        return (
            (self.status_code >= UInt16(100) and self.status_code < UInt16(200))
            or self.status_code == UInt16(204)
            or self.status_code == UInt16(205)
            or self.status_code == UInt16(304)
        )

    # -----------------------------------------------------------------------
    # RFC 9457 Problem Conversion (100% Delegated to `asgi.problem`)
    # -----------------------------------------------------------------------

    def to_http_problem(self) -> HttpProblem:
        """Build an `asgi.problem.HttpProblem` mirroring this error's RFC 9457 metadata.
        """
        var effective_type = (
            self.type_uri if len(self.type_uri.as_bytes())
            > 0 else RFC9457_DEFAULT_TYPE_URI
        )
        var has_detail = self.detail.byte_length() > 0
        var has_instance = self.instance.byte_length() > 0
        return HttpProblem(
            self.status_code,
            String(effective_type),
            String(self.title),
            has_detail,
            self.detail.copy(),
            has_instance,
            self.instance.copy(),
        )

    def _stage_validation_entries(
        self, alloc: RegionAllocator
    ) raises AsgiError -> RegionAllocation:
        """Stage C-ABI `CAsgiValidationErrorEntry` descriptors inside `alloc` (zero heap list).
        """
        var count = len(self.validation_errors)
        comptime ENTRY_SIZE = size_of[CAsgiValidationErrorEntry]()
        comptime ENTRY_ALIGN = align_of[CAsgiValidationErrorEntry]()
        if count > Int.max // ENTRY_SIZE:
            raise AsgiError.from_memory(
                MemoryError(MemoryError.ArithmeticOverflow)
            )
        var entries_alloc: RegionAllocation
        try:
            entries_alloc = alloc.allocate_bytes(
                count * ENTRY_SIZE, ENTRY_ALIGN
            )
        except err:
            raise AsgiError.from_memory(err)
        var mut_ptr = (
            entries_alloc.mutable_span()
            .unsafe_ptr()
            .unsafe_bitcast[CAsgiValidationErrorEntry]()
        )
        for i in range(count):
            ref entry = self.validation_errors[i]
            mut_ptr.unsafe_offset(i).unsafe_write(
                _AsgiValidationErrorEntry.from_spans(
                    entry.field.as_bytes(), entry.message.as_bytes()
                )
            )
        return entries_alloc^

    def render_problem_into(
        self, alloc: RegionAllocator, max_bytes: Int
    ) raises AsgiError -> AsgiBytes:
        """Render RFC 9457 JSON into `alloc` via `asgi.problem` enforcing explicit `max_bytes`.
        """
        if max_bytes <= 0:
            raise AsgiError.config()
        var rendered: AsgiBytes
        if self.has_validation_errors():
            var count = len(self.validation_errors)
            var entries_alloc = self._stage_validation_entries(alloc)
            var ro_ptr = (
                entries_alloc.as_span()
                .unsafe_ptr()
                .unsafe_bitcast[CAsgiValidationErrorEntry]()
            )
            var entries_span = Span(unsafe_ptr=ro_ptr, length=count)
            rendered = render_validation_problem_bytes(
                self.status_code,
                self.title,
                entries_span,
                alloc,
            )
            _ = entries_alloc^
        else:
            rendered = render_problem_bytes(self.to_http_problem(), alloc)
        if len(rendered) > max_bytes:
            raise AsgiError.output_limit()
        return rendered^

    def render_problem_to_string(
        self, alloc: RegionAllocator, max_bytes: Int
    ) raises AsgiError -> String:
        """Render RFC 9457 JSON to `String` via `asgi.problem` enforcing explicit `max_bytes`.
        """
        if max_bytes <= 0:
            raise AsgiError.config()
        var rendered: String
        if self.has_validation_errors():
            var count = len(self.validation_errors)
            var entries_alloc = self._stage_validation_entries(alloc)
            var ro_ptr = (
                entries_alloc.as_span()
                .unsafe_ptr()
                .unsafe_bitcast[CAsgiValidationErrorEntry]()
            )
            var entries_span = Span(unsafe_ptr=ro_ptr, length=count)
            rendered = render_validation_problem_string(
                self.status_code,
                self.title,
                entries_span,
                alloc,
            )
            _ = entries_alloc^
        else:
            rendered = render_problem_string(self.to_http_problem(), alloc)
        if rendered.byte_length() > max_bytes:
            raise AsgiError.output_limit()
        return rendered^

    # -----------------------------------------------------------------------
    # Equality & Diagnostics
    # -----------------------------------------------------------------------

    def __eq__(self, other: Self) -> Bool:
        if (
            self.status_code != other.status_code
            or not static_str_eq(self.title, other.title)
            or self.detail != other.detail
            or self.location != other.location
            or not static_str_eq(self.type_uri, other.type_uri)
            or self.instance != other.instance
            or self.allow_header != other.allow_header
            or self.www_authenticate != other.www_authenticate
        ):
            return False
        if case .some(left_retry) = self.retry_after_secs:
            if case .some(right_retry) = other.retry_after_secs:
                if left_retry != right_retry:
                    return False
            else:
                return False
        elif Bool(other.retry_after_secs):
            return False
        if len(self.validation_errors) != len(other.validation_errors):
            return False
        for i in range(len(self.validation_errors)):
            if self.validation_errors[i] != other.validation_errors[i]:
                return False
        return True

    def write_to(self, mut writer: Some[Writer]):
        writer.write("HttpError(", self.status_code, " ", self.title)
        if self.detail.byte_length() > 0:
            writer.write(", detail=", self.detail)
        if self.location.byte_length() > 0:
            writer.write(", location=", self.location)
        if self.allow_header.byte_length() > 0:
            writer.write(", allow=", self.allow_header)
        if case .some(secs) = self.retry_after_secs:
            writer.write(", retry_after=", secs)
        if len(self.validation_errors) > 0:
            writer.write(", validation_errors=", len(self.validation_errors))
        writer.write(")")

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 3. Closed-Sum `MerError[E]` for `Effect[A, MerError[E], R]`
# ---------------------------------------------------------------------------


@fieldwise_init
struct _MerDomainArm[E: Movable & Deinitable](Movable):
    """Nominal wrapper guaranteeing `Self.E` never collides with built-in `Variant` arms.
    """

    var error: Self.E

    def take(deinit self) -> Self.E:
        return self.error^


@fieldwise_init
struct _MerMessageArm(Copyable, Movable, UnsafeAuditedCapture):
    """Owned diagnostic message arm for config/CSRF/authz/not-found/renderer/traversal failures.
    """

    var detail: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


struct MerError[E: Movable & Deinitable = NoneType](
    Movable, UnsafeAuditedCapture, Writable
):
    """Closed-sum error channel carried by `Effect[A, MerError[E], R]` across `@mpkgs/mer`.
    """

    comptime _Payload = Variant[
        HttpError,
        _MerDomainArm[Self.E],
        AsgiError,
        MemoryError,
        MerBudgetError,
        WebError,
        SqlError,
        IdentityError,
        _MerMessageArm,
    ]

    var _kind: Int
    var _payload: Self._Payload

    @staticmethod
    @inline(.always)
    def audit_capture():
        HttpError.audit_capture()
        AsgiError.audit_capture()
        MerBudgetError.audit_capture()
        WebError.audit_capture()
        SqlError.audit_capture()
        IdentityError.audit_capture()
        require_owned_capture[MemoryError]()
        require_owned_capture[Self.E]()

    def __init__(out self, kind: Int, var payload: Self._Payload):
        self._kind = kind
        self._payload = payload^

    # -----------------------------------------------------------------------
    # Variant Constructors
    # -----------------------------------------------------------------------

    @staticmethod
    def http(var error: HttpError) -> Self:
        return Self(MER_ERR_HTTP, Self._Payload(error^))

    @staticmethod
    def domain(var error: Self.E) -> Self:
        return Self(
            MER_ERR_DOMAIN, Self._Payload(_MerDomainArm[Self.E](error^))
        )

    @staticmethod
    def from_asgi(error: AsgiError) -> Self:
        return Self(MER_ERR_ASGI, Self._Payload(error))

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        return Self(MER_ERR_MEMORY, Self._Payload(error.copy()))

    @staticmethod
    def from_budget(error: MerBudgetError) -> Self:
        return Self(MER_ERR_BUDGET, Self._Payload(error.copy()))

    @staticmethod
    def from_web(error: WebError) -> Self:
        return Self(MER_ERR_WEB, Self._Payload(error.copy()))

    @staticmethod
    def from_sql(error: SqlError) -> Self:
        return Self(MER_ERR_SQL, Self._Payload(error.copy()))

    @staticmethod
    def from_identity(error: IdentityError) -> Self:
        return Self(MER_ERR_IDENTITY, Self._Payload(error.copy()))

    @staticmethod
    def config(detail: String = String("")) -> Self:
        return Self(
            MER_ERR_CONFIG, Self._Payload(_MerMessageArm(detail.copy()))
        )

    @staticmethod
    def csrf_rejected(detail: String = String("")) -> Self:
        return Self(MER_ERR_CSRF, Self._Payload(_MerMessageArm(detail.copy())))

    @staticmethod
    def forbidden(detail: String = String("")) -> Self:
        return Self(
            MER_ERR_FORBIDDEN, Self._Payload(_MerMessageArm(detail.copy()))
        )

    @staticmethod
    def not_found(detail: String = String("")) -> Self:
        return Self(
            MER_ERR_NOT_FOUND, Self._Payload(_MerMessageArm(detail.copy()))
        )

    @staticmethod
    def renderer_failed(detail: String = String("")) -> Self:
        return Self(
            MER_ERR_RENDERER, Self._Payload(_MerMessageArm(detail.copy()))
        )

    @staticmethod
    def traversal_failed(detail: String = String("")) -> Self:
        return Self(
            MER_ERR_TRAVERSAL, Self._Payload(_MerMessageArm(detail.copy()))
        )

    # -----------------------------------------------------------------------
    # Variant Inspection & Extraction
    # -----------------------------------------------------------------------

    def kind(self) -> Int:
        return self._kind

    def is_http(self) -> Bool:
        return self._kind == MER_ERR_HTTP

    def is_domain(self) -> Bool:
        return self._kind == MER_ERR_DOMAIN

    def is_asgi(self) -> Bool:
        return self._kind == MER_ERR_ASGI

    def is_memory(self) -> Bool:
        return self._kind == MER_ERR_MEMORY

    def is_budget(self) -> Bool:
        return self._kind == MER_ERR_BUDGET

    def is_web(self) -> Bool:
        return self._kind == MER_ERR_WEB

    def is_sql(self) -> Bool:
        return self._kind == MER_ERR_SQL

    def is_identity(self) -> Bool:
        return self._kind == MER_ERR_IDENTITY

    def is_sql_retryable_conflict(self) -> Bool:
        """Return True iff this is a retryable Turso MVCC conflict/busy error (NEVER `CommitOutcomeUnknown`)."""
        if self._kind == MER_ERR_SQL:
            return self._payload[SqlError].is_retryable_conflict()
        return False

    def is_commit_outcome_unknown(self) -> Bool:
        """Return True iff a SQL commit returned `CommitOutcomeUnknown` (must NEVER be blindly retried)."""
        if self._kind == MER_ERR_SQL:
            return self._payload[SqlError].is_commit_outcome_unknown()
        return False

    def is_config(self) -> Bool:
        return self._kind == MER_ERR_CONFIG

    def is_csrf(self) -> Bool:
        return self._kind == MER_ERR_CSRF

    def is_renderer(self) -> Bool:
        return self._kind == MER_ERR_RENDERER

    def is_traversal(self) -> Bool:
        return self._kind == MER_ERR_TRAVERSAL

    def is_not_found(self) -> Bool:
        if self._kind == MER_ERR_NOT_FOUND:
            return True
        if self._kind == MER_ERR_HTTP:
            return self._payload[HttpError].is_not_found()
        return False

    def is_forbidden(self) -> Bool:
        if self._kind == MER_ERR_FORBIDDEN:
            return True
        if self._kind == MER_ERR_HTTP:
            return self._payload[HttpError].is_forbidden()
        return False

    def http_error(self) -> Optional[HttpError]:
        if self._kind == MER_ERR_HTTP:
            return self._payload[HttpError].copy()
        return None

    def asgi_error(self) -> Optional[AsgiError]:
        if self._kind == MER_ERR_ASGI:
            return self._payload[AsgiError]
        return None

    def memory_error(self) -> Optional[MemoryError]:
        if self._kind == MER_ERR_MEMORY:
            return self._payload[MemoryError].copy()
        return None

    def budget_error(self) -> Optional[MerBudgetError]:
        if self._kind == MER_ERR_BUDGET:
            return self._payload[MerBudgetError].copy()
        return None

    def web_error(self) -> Optional[WebError]:
        if self._kind == MER_ERR_WEB:
            return self._payload[WebError].copy()
        return None

    def sql_error(self) -> Optional[SqlError]:
        if self._kind == MER_ERR_SQL:
            return self._payload[SqlError].copy()
        return None

    def identity_error(self) -> Optional[IdentityError]:
        if self._kind == MER_ERR_IDENTITY:
            return self._payload[IdentityError].copy()
        return None

    def detail_message(self) -> String:
        if self._kind == MER_ERR_HTTP:
            return self._payload[HttpError].detail.copy()
        if (
            self._kind == MER_ERR_CONFIG
            or self._kind == MER_ERR_CSRF
            or self._kind == MER_ERR_FORBIDDEN
            or self._kind == MER_ERR_NOT_FOUND
            or self._kind == MER_ERR_RENDERER
            or self._kind == MER_ERR_TRAVERSAL
        ):
            return self._payload[_MerMessageArm].detail.copy()
        return String("")

    def take_http_error(deinit self) -> Optional[HttpError]:
        if self._kind == MER_ERR_HTTP:
            return self._payload^.unwrap[HttpError]()
        return None

    def take_domain(deinit self) -> Optional[Self.E]:
        if self._kind == MER_ERR_DOMAIN:
            var arm = self._payload^.unwrap[_MerDomainArm[Self.E]]()
            return arm^.take()
        return None

    @staticmethod
    def _from_memory_owned(var error: MemoryError) -> Self:
        return Self(MER_ERR_MEMORY, Self._Payload(error^))

    @staticmethod
    def _from_budget_owned(var error: MerBudgetError) -> Self:
        return Self(MER_ERR_BUDGET, Self._Payload(error^))

    @staticmethod
    def _from_web_owned(var error: WebError) -> Self:
        return Self(MER_ERR_WEB, Self._Payload(error^))

    @staticmethod
    def _from_sql_owned(var error: SqlError) -> Self:
        return Self(MER_ERR_SQL, Self._Payload(error^))

    @staticmethod
    def _from_identity_owned(var error: IdentityError) -> Self:
        return Self(MER_ERR_IDENTITY, Self._Payload(error^))

    @staticmethod
    def _from_message_arm(kind: Int, var arm: _MerMessageArm) -> Self:
        return Self(kind, Self._Payload(arm^))

    def map_domain[
        E2: Movable & Deinitable, F: def(var Self.E) -> E2
    ](deinit self, transform: F) -> MerError[E2]:
        """Transform the domain error arm into `E2` while moving all framework arms losslessly.
        """
        var kind = self._kind
        if kind == MER_ERR_HTTP:
            return MerError[E2].http(self._payload^.unwrap[HttpError]())
        if kind == MER_ERR_DOMAIN:
            var arm = self._payload^.unwrap[_MerDomainArm[Self.E]]()
            return MerError[E2].domain(transform(arm^.take()))
        if kind == MER_ERR_ASGI:
            return MerError[E2].from_asgi(self._payload^.unwrap[AsgiError]())
        if kind == MER_ERR_MEMORY:
            return MerError[E2]._from_memory_owned(
                self._payload^.unwrap[MemoryError]()
            )
        if kind == MER_ERR_BUDGET:
            return MerError[E2]._from_budget_owned(
                self._payload^.unwrap[MerBudgetError]()
            )
        if kind == MER_ERR_WEB:
            return MerError[E2]._from_web_owned(
                self._payload^.unwrap[WebError]()
            )
        if kind == MER_ERR_SQL:
            return MerError[E2]._from_sql_owned(
                self._payload^.unwrap[SqlError]()
            )
        if kind == MER_ERR_IDENTITY:
            return MerError[E2]._from_identity_owned(
                self._payload^.unwrap[IdentityError]()
            )
        var msg = self._payload^.unwrap[_MerMessageArm]()
        return MerError[E2]._from_message_arm(kind, msg^)

    def lift_framework_error[
        E2: Movable & Deinitable
    ](deinit self) -> MerError[E2]:
        """Lift all framework error arms into `MerError[E2]` without requiring a `Self.E -> E2`
        mapper (converting any unexpected domain arm safely via `to_http_error()`).
        """
        var kind = self._kind
        if kind == MER_ERR_HTTP:
            return MerError[E2].http(self._payload^.unwrap[HttpError]())
        if kind == MER_ERR_DOMAIN:
            var http = self.to_http_error()
            _ = self^
            return MerError[E2].http(http^)
        if kind == MER_ERR_ASGI:
            return MerError[E2].from_asgi(self._payload^.unwrap[AsgiError]())
        if kind == MER_ERR_MEMORY:
            return MerError[E2]._from_memory_owned(
                self._payload^.unwrap[MemoryError]()
            )
        if kind == MER_ERR_BUDGET:
            return MerError[E2]._from_budget_owned(
                self._payload^.unwrap[MerBudgetError]()
            )
        if kind == MER_ERR_WEB:
            return MerError[E2]._from_web_owned(
                self._payload^.unwrap[WebError]()
            )
        if kind == MER_ERR_SQL:
            return MerError[E2]._from_sql_owned(
                self._payload^.unwrap[SqlError]()
            )
        if kind == MER_ERR_IDENTITY:
            return MerError[E2]._from_identity_owned(
                self._payload^.unwrap[IdentityError]()
            )
        var msg = self._payload^.unwrap[_MerMessageArm]()
        return MerError[E2]._from_message_arm(kind, msg^)

    # -----------------------------------------------------------------------
    # Safe HTTP Conversion for `excview_tween`
    # -----------------------------------------------------------------------

    def to_http_error(self) -> HttpError:
        """Convert any `MerError` variant into a safe client-facing `HttpError`.

        Preserves explicit `HttpError` and safe client details (`not_found`, `forbidden`, `csrf`),
        while never leaking internal memory, budget, config, or raw domain state in 5xx replies.
        """
        if self._kind == MER_ERR_HTTP:
            return self._payload[HttpError].copy()
        if self._kind == MER_ERR_NOT_FOUND:
            return HttpError.not_found(
                self._payload[_MerMessageArm].detail.copy()
            )
        if self._kind == MER_ERR_FORBIDDEN:
            return HttpError.forbidden(
                self._payload[_MerMessageArm].detail.copy()
            )
        if self._kind == MER_ERR_CSRF:
            # Mirrors Pyramid's `BadCSRFToken` / `BadCSRFOrigin` (`HTTPBadRequest` 400).
            return HttpError.bad_request(
                self._payload[_MerMessageArm].detail.copy()
            )
        if self._kind == MER_ERR_ASGI:
            var err = self._payload[AsgiError]
            if err.is_memory() or err.is_cancelled() or err.is_disconnected():
                return HttpError.service_unavailable()
            if err.is_protocol() or err.is_invalid():
                return HttpError.bad_request()
            return HttpError.internal_server_error()
        if self._kind == MER_ERR_MEMORY or self._kind == MER_ERR_BUDGET:
            return HttpError.service_unavailable()
        if self._kind == MER_ERR_WEB:
            ref werr = self._payload[WebError]
            if werr.kind == WEB_ERR_MEMORY or werr.kind == WEB_ERR_AVAILABILITY:
                return HttpError.service_unavailable()
            if werr.kind == WEB_ERR_REJECTED:
                return HttpError.forbidden()
            if werr.kind == WEB_ERR_METADATA:
                return HttpError.bad_request()
            return HttpError.internal_server_error()
        if self._kind == MER_ERR_SQL:
            ref serr = self._payload[SqlError]
            if serr.is_retryable_conflict():
                return HttpError.conflict()
            if serr.is_memory() or serr.code == SqlError.Cancelled:
                return HttpError.service_unavailable()
            return HttpError.internal_server_error()
        if self._kind == MER_ERR_IDENTITY:
            ref ierr = self._payload[IdentityError]
            if ierr.is_unauthorized():
                return HttpError.unauthorized()
            if ierr.is_forbidden():
                return HttpError.forbidden()
            if ierr.code == IdentityError.RecordConflict:
                return HttpError.conflict()
            if (
                ierr.code == IdentityError.Invalid
                or ierr.code == IdentityError.InputFailed
            ):
                return HttpError.bad_request()
            if ierr.is_memory_error() or ierr.code == IdentityError.Cancelled:
                return HttpError.service_unavailable()
            return HttpError.internal_server_error()
        return HttpError.internal_server_error()

    # -----------------------------------------------------------------------
    # Diagnostics (`Writable`)
    # -----------------------------------------------------------------------

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == MER_ERR_HTTP:
            writer.write("MerError.Http(", self._payload[HttpError], ")")
        elif self._kind == MER_ERR_DOMAIN:
            writer.write("MerError.Domain")
        elif self._kind == MER_ERR_ASGI:
            writer.write("MerError.Asgi(", self._payload[AsgiError], ")")
        elif self._kind == MER_ERR_MEMORY:
            writer.write("MerError.Memory(", self._payload[MemoryError], ")")
        elif self._kind == MER_ERR_BUDGET:
            writer.write("MerError.Budget(", self._payload[MerBudgetError], ")")
        elif self._kind == MER_ERR_WEB:
            writer.write("MerError.Web(", self._payload[WebError], ")")
        elif self._kind == MER_ERR_SQL:
            writer.write("MerError.Sql(", self._payload[SqlError], ")")
        elif self._kind == MER_ERR_IDENTITY:
            writer.write("MerError.Identity(", self._payload[IdentityError], ")")
        elif self._kind == MER_ERR_CONFIG:
            writer.write(
                "MerError.Config(", self._payload[_MerMessageArm].detail, ")"
            )
        elif self._kind == MER_ERR_CSRF:
            writer.write(
                "MerError.Csrf(", self._payload[_MerMessageArm].detail, ")"
            )
        elif self._kind == MER_ERR_FORBIDDEN:
            writer.write(
                "MerError.Forbidden(",
                self._payload[_MerMessageArm].detail,
                ")",
            )
        elif self._kind == MER_ERR_NOT_FOUND:
            writer.write(
                "MerError.NotFound(", self._payload[_MerMessageArm].detail, ")"
            )
        elif self._kind == MER_ERR_RENDERER:
            writer.write(
                "MerError.Renderer(", self._payload[_MerMessageArm].detail, ")"
            )
        else:
            writer.write(
                "MerError.Traversal(",
                self._payload[_MerMessageArm].detail,
                ")",
            )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)
