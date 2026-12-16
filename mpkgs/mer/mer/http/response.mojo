"""Typed HTTP response model (`MerHeader`, `MerResponseDraft`, `MerResponse`), zero-leak
regional header/cookie pinning (`MerPinnedResponseHeaders`), and linear `HttpResponseHandle`
auto-commitment (`commit_response_to_handle`) for `@mpkgs/mer`.

Zero hand-concatenated JSON or `Set-Cookie` headers, zero magic header limits, zero silent
clamps/truncation, and zero allocations outside consumer-owned `R` regional budgets:
- RFC 9457 error bodies delegate 100% to `HttpError.render_problem_into` (`asgi.problem`).
- Cookie formatting delegates 100% to `MerCookie.format_allocation` (`asgi.cookies`).
- Dynamic header/cookie bytes pack into ONE regional `RegionAllocation` held by
  `MerPinnedResponseHeaders` across the entire ASGI send effect and reclaimed on drop.
- `commit_response_to_handle` enforces the caller's explicit `MaxHeaders` without clamping,
  consumes the linear `HttpResponseHandle[HTTP_UNSTARTED]`, and auto-retires `HTTP_DONE`.
"""

from std.collections import Array
from std.ffi import c_size_t
from std.memory import unsafe_memcpy
from effect import (
    Effect,
    EffectConstruction,
    Exit,
    HasMemory,
    MemoryError,
    Outcome,
    PreparedMemory,
    RegionAllocation,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.schema.codec import JsonWritingCodec
from effect.schema.writer_state import JsonWriterPolicy
from asgi import (
    AsgiBytes,
    AsgiError,
    CAsgiSlice,
    FileRangeRequest,
    HTTP_DONE,
    HTTP_UNSTARTED,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HeaderBuf,
    HttpResponseHandle,
    PROBLEM_JSON_CONTENT_TYPE,
    asgi_send_http_complete,
)
from effect_server_web import (
    WebError,
    ascii_lower_byte,
    ascii_lower_eq,
    ascii_lower_eq_spans,
    encode_json_with_schema_bytes,
)
from .cookies import MerCookie
from .errors import HttpError, MerError


# ---------------------------------------------------------------------------
# Authoritative Body Discriminants & IANA Media Types
# ---------------------------------------------------------------------------

comptime MER_BODY_EMPTY: Int = 0
comptime MER_BODY_BYTES: Int = 1
comptime MER_BODY_TEXT: Int = 2
comptime MER_BODY_FILE_RANGE: Int = 3
comptime MER_BODY_ALREADY_COMMITTED: Int = 4

comptime MER_CT_TEXT_PLAIN: StaticString = StaticString(
    "text/plain; charset=utf-8"
)
comptime MER_CT_TEXT_HTML: StaticString = StaticString(
    "text/html; charset=utf-8"
)
comptime MER_CT_APPLICATION_JSON: StaticString = StaticString(
    "application/json; charset=utf-8"
)
comptime MER_CT_OCTET_STREAM: StaticString = StaticString(
    "application/octet-stream"
)


# ---------------------------------------------------------------------------
# Internal RFC 9110 Validation & Error Mapping Helpers
# ---------------------------------------------------------------------------


def _is_valid_header_name(raw: Span[mut=False, UInt8, _]) -> Bool:
    """Validate an RFC 9110 HTTP field-name token (`1*tchar`)."""
    var n = len(raw)
    if n == 0:
        return False
    for i in range(n):
        var c = raw[i]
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


def _is_valid_header_value(raw: Span[mut=False, UInt8, _]) -> Bool:
    """Reject CR, LF, NUL, and illegal control bytes in RFC 9110 field values.
    """
    for i in range(len(raw)):
        var c = raw[i]
        if c == UInt8(9):
            continue
        if c < UInt8(32) or c == UInt8(127):
            return False
    return True


def _is_bodyless_http_status(status: UInt16) -> Bool:
    return (
        (status >= UInt16(100) and status < UInt16(200))
        or status == UInt16(204)
        or status == UInt16(205)
        or status == UInt16(304)
    )


def _checked_add_bytes[
    E: Movable & Deinitable
](total: Int, delta: Int) raises MerError[E] -> Int:
    if delta < 0 or delta > Int.max - total:
        raise MerError[E].from_memory(
            MemoryError(MemoryError.ArithmeticOverflow)
        )
    return total + delta


def _c_slice_to_span(
    sl: CAsgiSlice,
) -> Span[mut=False, UInt8, ImmUntrackedOrigin]:
    if sl.data == c_size_t(0) or sl.len == c_size_t(0):
        return Span[mut=False, UInt8, ImmUntrackedOrigin]()
    return Span[mut=False, UInt8, ImmUntrackedOrigin](
        unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](
            unsafe_from_address=Int(sl.data)
        ),
        length=Int(sl.len),
    )


def _mer_on_memory[E: Movable & Deinitable](err: MemoryError) -> MerError[E]:
    return MerError[E].from_memory(err)


def _mer_on_asgi[E: Movable & Deinitable](err: AsgiError) -> MerError[E]:
    return MerError[E].from_asgi(err)


def _cookies_same_identity(a: MerCookie, b: MerCookie) -> Bool:
    return (
        a.name() == b.name()
        and a.path() == b.path()
        and a.domain() == b.domain()
    )


def _upsert_cookie(mut cookies: List[MerCookie], cookie: MerCookie):
    for i in range(len(cookies)):
        if _cookies_same_identity(cookies[i], cookie):
            cookies[i] = cookie.copy()
            return
    cookies.append(cookie.copy())


# ---------------------------------------------------------------------------
# 1. HTTP Header Pair (`MerHeader`)
# ---------------------------------------------------------------------------


struct MerHeader(Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable):
    """Owned HTTP header `(name, value)` pair with case-insensitive ASCII matching.
    """

    var name: String
    var value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, name: String, value: String):
        self.name = name.copy()
        self.value = value.copy()

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.value = copy.value.copy()

    @staticmethod
    def from_static(name: StaticString, value: StaticString) -> Self:
        return Self(String(name), String(value))

    def name_equals(self, expected: StaticString) -> Bool:
        """Case-insensitive ASCII header name comparison against a `StaticString`.
        """
        return ascii_lower_eq(self.name.as_bytes(), expected)

    def name_equals_str(self, expected: String) -> Bool:
        """Case-insensitive ASCII header name comparison against a `String`."""
        return ascii_lower_eq_spans(self.name.as_bytes(), expected.as_bytes())

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name, ": ", self.value)

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write("MerHeader(name=", self.name, ", value=", self.value, ")")


# ---------------------------------------------------------------------------
# 2. Staged Per-Request Response Draft (`MerResponseDraft` / Pyramid `request.response`)
# ---------------------------------------------------------------------------


struct MerResponseDraft(Copyable, Movable, UnsafeAuditedCapture):
    """Mutable response draft carried on `MerRequest.response` and merged into returned responses.

    Mirrors Pyramid's `request.response` staging model: handlers and callbacks may stage
    headers, cookies, status overrides, or cache metadata before returning a value or `MerResponse`.
    """

    var headers: List[MerHeader]
    var cookies: List[MerCookie]
    var status_code: Optional[UInt16]
    var content_type: String
    var cache_control: String
    var etag: String
    var last_modified: String
    var vary: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerHeader.audit_capture()
        MerCookie.audit_capture()

    def __init__(out self):
        self.headers = List[MerHeader]()
        self.cookies = List[MerCookie]()
        self.status_code = None
        self.content_type = String("")
        self.cache_control = String("")
        self.etag = String("")
        self.last_modified = String("")
        self.vary = String("")

    def __init__(out self, *, copy: Self):
        self.headers = copy.headers.copy()
        self.cookies = copy.cookies.copy()
        var sc: Optional[UInt16] = None
        if case .some(code) = copy.status_code:
            sc = code
        self.status_code = sc^
        self.content_type = copy.content_type.copy()
        self.cache_control = copy.cache_control.copy()
        self.etag = copy.etag.copy()
        self.last_modified = copy.last_modified.copy()
        self.vary = copy.vary.copy()

    def is_empty(self) -> Bool:
        return (
            len(self.headers) == 0
            and len(self.cookies) == 0
            and not Bool(self.status_code)
            and self.content_type.byte_length() == 0
            and self.cache_control.byte_length() == 0
            and self.etag.byte_length() == 0
            and self.last_modified.byte_length() == 0
            and self.vary.byte_length() == 0
        )

    def header(self, name: StaticString) -> Optional[String]:
        for i in range(len(self.headers)):
            if self.headers[i].name_equals(name):
                return self.headers[i].value.copy()
        return None

    def has_header(self, name: StaticString) -> Bool:
        for i in range(len(self.headers)):
            if self.headers[i].name_equals(name):
                return True
        return False

    # -----------------------------------------------------------------------
    # In-Place Mutators (for `req.response.*`)
    # -----------------------------------------------------------------------

    def set_header(mut self, name: String, value: String):
        """Replace any existing header(s) matching `name` (case-insensitive) with `(name, value)`.
        """
        var kept = List[MerHeader]()
        for i in range(len(self.headers)):
            if not self.headers[i].name_equals_str(name):
                kept.append(self.headers[i].copy())
        kept.append(MerHeader(name, value))
        self.headers = kept^

    def add_header(mut self, name: String, value: String):
        """Append `(name, value)` without replacing earlier occurrences."""
        self.headers.append(MerHeader(name, value))

    def delete_header(mut self, name: String):
        """Remove all staged headers matching `name` (case-insensitive)."""
        var kept = List[MerHeader]()
        for i in range(len(self.headers)):
            if not self.headers[i].name_equals_str(name):
                kept.append(self.headers[i].copy())
        self.headers = kept^

    def set_cookie(mut self, cookie: MerCookie):
        """Stage a `Set-Cookie` directive, replacing any staged cookie with the same `(name, path, domain)`.
        """
        _upsert_cookie(self.cookies, cookie)

    def delete_cookie(
        mut self,
        name: String,
        path: String = String("/"),
        domain: String = String(""),
    ):
        """Stage an RFC-compliant deletion cookie via `MerCookie.deletion`."""
        _upsert_cookie(
            self.cookies, MerCookie.deletion(name, path=path, domain=domain)
        )

    def set_status(mut self, status_code: UInt16):
        self.status_code = status_code

    def set_content_type(mut self, content_type: String):
        self.content_type = content_type.copy()

    def set_cache_control(mut self, cache_control: String):
        self.cache_control = cache_control.copy()

    def set_etag(mut self, etag: String):
        self.etag = etag.copy()

    def set_last_modified(mut self, last_modified: String):
        self.last_modified = last_modified.copy()

    def set_vary(mut self, vary: String):
        self.vary = vary.copy()

    def clear(mut self):
        """Reset all staged response headers, cookies, status, and cache metadata.
        """
        self.headers = List[MerHeader]()
        self.cookies = List[MerCookie]()
        self.status_code = None
        self.content_type = String("")
        self.cache_control = String("")
        self.etag = String("")
        self.last_modified = String("")
        self.vary = String("")

    # -----------------------------------------------------------------------
    # Consuming Fluent Chaining Builders (`var self -> Self`)
    # -----------------------------------------------------------------------

    def with_header(var self, name: String, value: String) -> Self:
        self.set_header(name, value)
        return self^

    def with_added_header(var self, name: String, value: String) -> Self:
        self.add_header(name, value)
        return self^

    def with_cookie(var self, cookie: MerCookie) -> Self:
        self.set_cookie(cookie)
        return self^

    def with_deleted_cookie(
        var self,
        name: String,
        path: String = String("/"),
        domain: String = String(""),
    ) -> Self:
        self.delete_cookie(name, path=path, domain=domain)
        return self^

    def with_status(var self, status_code: UInt16) -> Self:
        self.set_status(status_code)
        return self^

    def with_content_type(var self, content_type: String) -> Self:
        self.set_content_type(content_type)
        return self^

    def with_cache_control(var self, cache_control: String) -> Self:
        self.set_cache_control(cache_control)
        return self^

    def with_etag(var self, etag: String) -> Self:
        self.set_etag(etag)
        return self^

    def with_last_modified(var self, last_modified: String) -> Self:
        self.set_last_modified(last_modified)
        return self^

    def with_vary(var self, vary: String) -> Self:
        self.set_vary(vary)
        return self^


# ---------------------------------------------------------------------------
# 3. Typed HTTP Response Value (`MerResponse`)
# ---------------------------------------------------------------------------


struct MerResponse(Movable, UnsafeAuditedCapture):
    """Affine HTTP response carrier supporting zero-copy `AsgiBytes`, UTF-8 text,
    RFC 9110 `FileRangeRequest`, redirects, RFC 9457 `HttpProblem` replies, and
    already-committed streaming/SSE responses.
    """

    var status_code: UInt16
    var content_type: String
    var headers: List[MerHeader]
    var cookies: List[MerCookie]
    var body_kind: Int
    var body_bytes: Optional[AsgiBytes]
    var body_text: String
    var file_range_req: Optional[FileRangeRequest[8]]
    var cache_control: String
    var etag: String
    var last_modified: String
    var vary: String
    var location: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerHeader.audit_capture()
        MerCookie.audit_capture()
        AsgiBytes.audit_capture()
        FileRangeRequest[8].audit_capture()

    def __init__(
        out self,
        status_code: UInt16,
        content_type: String = String(""),
        body_kind: Int = MER_BODY_EMPTY,
        var body_bytes: Optional[AsgiBytes] = None,
        body_text: String = String(""),
        var file_range_req: Optional[FileRangeRequest[8]] = None,
        cache_control: String = String(""),
        etag: String = String(""),
        last_modified: String = String(""),
        vary: String = String(""),
        location: String = String(""),
    ):
        self.status_code = status_code
        self.content_type = content_type.copy()
        self.headers = List[MerHeader]()
        self.cookies = List[MerCookie]()
        self.body_kind = body_kind
        self.body_bytes = body_bytes^
        self.body_text = body_text.copy()
        self.file_range_req = file_range_req^
        self.cache_control = cache_control.copy()
        self.etag = etag.copy()
        self.last_modified = last_modified.copy()
        self.vary = vary.copy()
        self.location = location.copy()

    def __init__(
        out self,
        body: StringLiteral,
        *,
        status_code: UInt16 = UInt16(200),
        content_type: StaticString = MER_CT_TEXT_PLAIN,
    ):
        """Zero-copy direct-body constructor for compile-time string literals (`Response("Hello World!")`).

        Dedicated `StringLiteral` overload prevents implicit-conversion ambiguity between
        `StaticString` and `String` while pinning `.rodata` bytes zero-copy via `AsgiBytes.from_static`.
        """
        self.status_code = status_code
        self.content_type = String(content_type)
        self.headers = List[MerHeader]()
        self.cookies = List[MerCookie]()
        self.body_kind = MER_BODY_BYTES
        self.body_bytes = Optional[AsgiBytes](
            AsgiBytes.from_static(StaticString(body))
        )
        self.body_text = String("")
        self.file_range_req = None
        self.cache_control = String("")
        self.etag = String("")
        self.last_modified = String("")
        self.vary = String("")
        self.location = String("")

    def __init__(
        out self,
        body: StaticString,
        *,
        status_code: UInt16 = UInt16(200),
        content_type: StaticString = MER_CT_TEXT_PLAIN,
    ):
        """Zero-copy direct-body constructor for `StaticString` values via `AsgiBytes.from_static`.
        """
        self.status_code = status_code
        self.content_type = String(content_type)
        self.headers = List[MerHeader]()
        self.cookies = List[MerCookie]()
        self.body_kind = MER_BODY_BYTES
        self.body_bytes = Optional[AsgiBytes](AsgiBytes.from_static(body))
        self.body_text = String("")
        self.file_range_req = None
        self.cache_control = String("")
        self.etag = String("")
        self.last_modified = String("")
        self.vary = String("")
        self.location = String("")

    def __init__(
        out self,
        body: String,
        *,
        status_code: UInt16 = UInt16(200),
        content_type: String = String(MER_CT_TEXT_PLAIN),
    ):
        """Direct-body constructor for runtime UTF-8 `String` values (`Response("Hello, " + name)`).
        """
        self.status_code = status_code
        self.content_type = content_type.copy()
        self.headers = List[MerHeader]()
        self.cookies = List[MerCookie]()
        self.body_kind = MER_BODY_TEXT
        self.body_bytes = None
        self.body_text = body.copy()
        self.file_range_req = None
        self.cache_control = String("")
        self.etag = String("")
        self.last_modified = String("")
        self.vary = String("")
        self.location = String("")

    # -----------------------------------------------------------------------
    # Constructors
    # -----------------------------------------------------------------------

    @staticmethod
    def empty(status_code: UInt16 = UInt16(204)) -> Self:
        return Self(status_code=status_code, body_kind=MER_BODY_EMPTY)

    @staticmethod
    def static_text(
        body: StaticString,
        status_code: UInt16 = UInt16(200),
        content_type: StaticString = MER_CT_TEXT_PLAIN,
    ) -> Self:
        """Zero-copy UTF-8 text response backed directly by `.rodata` `StaticString`.
        """
        return Self(body, status_code=status_code, content_type=content_type)

    @staticmethod
    def text(
        body: String,
        status_code: UInt16 = UInt16(200),
        content_type: String = String(MER_CT_TEXT_PLAIN),
    ) -> Self:
        return Self(
            status_code=status_code,
            content_type=content_type,
            body_kind=MER_BODY_TEXT,
            body_text=body,
        )

    @staticmethod
    def html(var body: AsgiBytes, status_code: UInt16 = UInt16(200)) -> Self:
        """Zero-copy HTML response backed by consumer `AsgiBytes` (e.g. `effect_html`).
        """
        return Self(
            status_code=status_code,
            content_type=String(MER_CT_TEXT_HTML),
            body_kind=MER_BODY_BYTES,
            body_bytes=body^,
        )

    @staticmethod
    def html_text(body: String, status_code: UInt16 = UInt16(200)) -> Self:
        """UTF-8 HTML response carrying an owned `String` body."""
        return Self(
            status_code=status_code,
            content_type=String(MER_CT_TEXT_HTML),
            body_kind=MER_BODY_TEXT,
            body_text=body,
        )

    @staticmethod
    def json_bytes(
        var body: AsgiBytes, status_code: UInt16 = UInt16(200)
    ) -> Self:
        """Zero-copy JSON response backed by consumer `AsgiBytes`."""
        return Self(
            status_code=status_code,
            content_type=String(MER_CT_APPLICATION_JSON),
            body_kind=MER_BODY_BYTES,
            body_bytes=body^,
        )

    @staticmethod
    def json_text(body: String, status_code: UInt16 = UInt16(200)) -> Self:
        """UTF-8 JSON response carrying a pre-serialized `String`."""
        return Self(
            status_code=status_code,
            content_type=String(MER_CT_APPLICATION_JSON),
            body_kind=MER_BODY_TEXT,
            body_text=body,
        )

    @staticmethod
    def json_schema[
        Codec: JsonWritingCodec,
    ](
        codec: Codec,
        value: Codec.A,
        control_memory: PreparedMemory,
        payload_alloc: RegionAllocator,
        writer_policy: JsonWriterPolicy,
        status_code: UInt16 = UInt16(200),
    ) raises WebError -> Self:
        """Encode a typed `effect.schema` value directly into zero-copy `AsgiBytes` JSON.
        """
        var encoded = encode_json_with_schema_bytes(
            codec, value, control_memory, payload_alloc, writer_policy
        )
        return Self.json_bytes(encoded^, status_code=status_code)

    @staticmethod
    def bytes(
        var body: AsgiBytes,
        content_type: String = String(MER_CT_OCTET_STREAM),
        status_code: UInt16 = UInt16(200),
    ) -> Self:
        """Zero-copy arbitrary binary response backed by consumer `AsgiBytes`.
        """
        return Self(
            status_code=status_code,
            content_type=content_type,
            body_kind=MER_BODY_BYTES,
            body_bytes=body^,
        )

    @staticmethod
    def file_range(req: FileRangeRequest[8]) -> Self:
        """RFC 9110 file-range response delegating directly to `asgi.FileRangeRequest`.
        """
        return Self(
            status_code=UInt16(200),
            content_type=req.content_type.copy(),
            body_kind=MER_BODY_FILE_RANGE,
            file_range_req=req.copy(),
        )

    @staticmethod
    def redirect(location: String, status_code: UInt16 = UInt16(302)) -> Self:
        """HTTP redirect response carrying an explicit `Location` header."""
        return Self(
            status_code=status_code,
            body_kind=MER_BODY_EMPTY,
            location=location,
        )

    @staticmethod
    def already_committed() -> Self:
        """Sentinel indicating a streaming/SSE handler already committed the response handle.
        """
        return Self(
            status_code=UInt16(200),
            body_kind=MER_BODY_ALREADY_COMMITTED,
        )

    @staticmethod
    def from_http_error(
        err: HttpError,
        alloc: RegionAllocator,
        max_problem_bytes: Int,
        as_problem_json: Bool = False,
    ) raises AsgiError -> Self:
        """Build a `MerResponse` from `HttpError`, preserving RFC 9110 headers and delegating
        RFC 9457 JSON serialization to `HttpError.render_problem_into` (`asgi.problem`).
        """
        var resp: Self
        if err.is_bodyless():
            resp = Self.empty(err.status_code)
        elif as_problem_json:
            var rendered = err.render_problem_into(alloc, max_problem_bytes)
            resp = Self(
                status_code=err.status_code,
                content_type=String(PROBLEM_JSON_CONTENT_TYPE),
                body_kind=MER_BODY_BYTES,
                body_bytes=rendered^,
            )
        else:
            var msg = (
                err.detail.copy() if err.detail.byte_length()
                > 0 else String(err.title)
            )
            resp = Self.text(
                msg,
                status_code=err.status_code,
                content_type=String(MER_CT_TEXT_PLAIN),
            )

        if err.location.byte_length() > 0:
            resp.location = err.location.copy()
        if err.allow_header.byte_length() > 0:
            resp = resp^.set_header(String("allow"), err.allow_header.copy())
        if case .some(secs) = err.retry_after_secs:
            if secs < 0:
                raise AsgiError.config()
            resp = resp^.set_header(String("retry-after"), String(secs))
        if err.www_authenticate.byte_length() > 0:
            resp = resp^.set_header(
                String("www-authenticate"), err.www_authenticate.copy()
            )
        return resp^

    # -----------------------------------------------------------------------
    # Read-Only Inspection Helpers
    # -----------------------------------------------------------------------

    def is_already_committed(self) -> Bool:
        return self.body_kind == MER_BODY_ALREADY_COMMITTED

    def is_bodyless(self) -> Bool:
        return _is_bodyless_http_status(self.status_code)

    def header(self, name: StaticString) -> Optional[String]:
        for i in range(len(self.headers)):
            if self.headers[i].name_equals(name):
                return self.headers[i].value.copy()
        var nb = name.as_bytes()
        if self.location.byte_length() > 0 and ascii_lower_eq(nb, "location"):
            return self.location.copy()
        if self.content_type.byte_length() > 0 and ascii_lower_eq(
            nb, "content-type"
        ):
            return self.content_type.copy()
        if self.cache_control.byte_length() > 0 and ascii_lower_eq(
            nb, "cache-control"
        ):
            return self.cache_control.copy()
        if self.etag.byte_length() > 0 and ascii_lower_eq(nb, "etag"):
            return self.etag.copy()
        if self.last_modified.byte_length() > 0 and ascii_lower_eq(
            nb, "last-modified"
        ):
            return self.last_modified.copy()
        if self.vary.byte_length() > 0 and ascii_lower_eq(nb, "vary"):
            return self.vary.copy()
        return None

    def has_header(self, name: StaticString) -> Bool:
        for i in range(len(self.headers)):
            if self.headers[i].name_equals(name):
                return True
        return False

    # -----------------------------------------------------------------------
    # Fluent Builders (`var self -> Self`)
    # -----------------------------------------------------------------------

    def with_status(var self, status_code: UInt16) -> Self:
        self.status_code = status_code
        return self^

    def with_content_type(var self, content_type: String) -> Self:
        self.content_type = content_type.copy()
        return self^

    def set_header(var self, name: String, value: String) -> Self:
        """Replace any existing header(s) matching `name` (case-insensitive) with `(name, value)`.
        """
        var kept = List[MerHeader]()
        for i in range(len(self.headers)):
            if not self.headers[i].name_equals_str(name):
                kept.append(self.headers[i].copy())
        kept.append(MerHeader(name, value))
        self.headers = kept^
        return self^

    def add_header(var self, name: String, value: String) -> Self:
        """Append `(name, value)` without replacing earlier occurrences."""
        self.headers.append(MerHeader(name, value))
        return self^

    def delete_header(var self, name: String) -> Self:
        """Remove all headers matching `name` (case-insensitive)."""
        var kept = List[MerHeader]()
        for i in range(len(self.headers)):
            if not self.headers[i].name_equals_str(name):
                kept.append(self.headers[i].copy())
        self.headers = kept^
        return self^

    def set_cookie(var self, cookie: MerCookie) -> Self:
        """Add or replace a `Set-Cookie` entry matching `(name, path, domain)`.
        """
        _upsert_cookie(self.cookies, cookie)
        return self^

    def delete_cookie(
        var self,
        name: String,
        path: String = String("/"),
        domain: String = String(""),
    ) -> Self:
        """Add or replace an RFC-compliant deletion cookie via `MerCookie.deletion`.
        """
        _upsert_cookie(
            self.cookies, MerCookie.deletion(name, path=path, domain=domain)
        )
        return self^

    def with_cache_control(var self, cache_control: String) -> Self:
        self.cache_control = cache_control.copy()
        return self^

    def with_etag(var self, etag: String) -> Self:
        self.etag = etag.copy()
        return self^

    def with_last_modified(var self, last_modified: String) -> Self:
        self.last_modified = last_modified.copy()
        return self^

    def with_vary(var self, vary: String) -> Self:
        self.vary = vary.copy()
        return self^

    def with_location(var self, location: String) -> Self:
        self.location = location.copy()
        return self^

    def merge_draft(var self, draft: MerResponseDraft) -> Self:
        """Merge staged `MerResponseDraft` mutations (`req.response`) into this response.

        - Staged `status_code` and `content_type` apply when explicitly set on `draft`.
        - Staged cache/validator fields (`cache_control`, `etag`, `last_modified`, `vary`)
          apply whenever this response did not already set them explicitly.
        - Staged headers and cookies merge cleanly without overriding headers or matching
          `(name, path, domain)` cookies already explicitly set on this response.
        """
        if case .some(code) = draft.status_code:
            self.status_code = code
        if draft.content_type.byte_length() > 0:
            self.content_type = draft.content_type.copy()
        if (
            self.cache_control.byte_length() == 0
            and draft.cache_control.byte_length() > 0
        ):
            self.cache_control = draft.cache_control.copy()
        if self.etag.byte_length() == 0 and draft.etag.byte_length() > 0:
            self.etag = draft.etag.copy()
        if (
            self.last_modified.byte_length() == 0
            and draft.last_modified.byte_length() > 0
        ):
            self.last_modified = draft.last_modified.copy()
        if self.vary.byte_length() == 0 and draft.vary.byte_length() > 0:
            self.vary = draft.vary.copy()

        var orig_header_count = len(self.headers)
        for i in range(len(draft.headers)):
            ref dh = draft.headers[i]
            var already_present = False
            for j in range(orig_header_count):
                if self.headers[j].name_equals_str(dh.name):
                    already_present = True
                    break
            if not already_present:
                self.headers.append(dh.copy())

        var orig_cookie_count = len(self.cookies)
        for i in range(len(draft.cookies)):
            ref dc = draft.cookies[i]
            var already_present = False
            for j in range(orig_cookie_count):
                if _cookies_same_identity(self.cookies[j], dc):
                    already_present = True
                    break
            if not already_present:
                self.cookies.append(dc.copy())

        return self^


# ---------------------------------------------------------------------------
# 4. Zero-Leak Regional Header & Cookie Pinning (`MerPinnedResponseHeaders`)
# ---------------------------------------------------------------------------


struct MerPinnedResponseHeaders(Movable, UnsafeAuditedCapture):
    """Owns the single regional `RegionAllocation` backing all dynamic response headers
    and formatted `Set-Cookie` slices in a paired `HeaderBuf[MaxHeaders]`.

    Pinned inside the `Effect` node chain across `HttpResponseHandle.complete` /
    `complete_file_range` and reclaimed deterministically on `__deinit__` (zero leaks,
    zero manual cleanup structs).
    """

    var _backing: RegionAllocation

    @staticmethod
    @inline(.always)
    def audit_capture():
        RegionAllocation.audit_capture()

    def __init__(out self, var backing: RegionAllocation):
        self._backing = backing^

    def backing_bytes(self) -> Int:
        return len(self._backing)

    @staticmethod
    def materialize[
        MaxHeaders: Int,
        E: Movable & Deinitable = NoneType,
    ](
        response: MerResponse,
        alloc: RegionAllocator,
        *,
        include_content_type: Bool = True,
    ) raises MerError[E] -> Tuple[HeaderBuf[MaxHeaders], Self]:
        """Materialize all response headers and `Set-Cookie` directives into `HeaderBuf[MaxHeaders]`
        backed by ONE regional `RegionAllocation` in `alloc`.

        Strictly rejects header counts > `MaxHeaders` or malformed RFC 9110 names/values
        with `MerError[E].config(...)` (zero silent truncation or clamps).
        """
        comptime assert MaxHeaders >= 1, "MaxHeaders must be >= 1"
        var empty_extra = HeaderBuf[1]()
        return Self.materialize_with_extra[MaxHeaders, 1, E](
            response,
            empty_extra,
            alloc,
            include_content_type=include_content_type,
        )

    @staticmethod
    def materialize_with_extra[
        MaxHeaders: Int,
        ExtraMax: Int,
        E: Movable & Deinitable = NoneType,
    ](
        response: MerResponse,
        extra_headers: HeaderBuf[ExtraMax],
        alloc: RegionAllocator,
        *,
        include_content_type: Bool = True,
    ) raises MerError[E] -> Tuple[HeaderBuf[MaxHeaders], Self]:
        """Materialize response headers, cookies, and `extra_headers` into ONE regional backing.
        """
        comptime assert MaxHeaders >= 1, "MaxHeaders must be >= 1"
        comptime assert ExtraMax >= 1, "ExtraMax must be >= 1"

        var emit_ct = (
            include_content_type
            and response.content_type.byte_length() > 0
            and not response.has_header("content-type")
        )
        var emit_cc = (
            response.cache_control.byte_length() > 0
            and not response.has_header("cache-control")
        )
        var emit_etag = (
            response.etag.byte_length() > 0 and not response.has_header("etag")
        )
        var emit_lm = (
            response.last_modified.byte_length() > 0
            and not response.has_header("last-modified")
        )
        var emit_vary = (
            response.vary.byte_length() > 0 and not response.has_header("vary")
        )
        var emit_loc = (
            response.location.byte_length() > 0
            and not response.has_header("location")
        )

        var well_known_count = (
            Int(emit_ct)
            + Int(emit_cc)
            + Int(emit_etag)
            + Int(emit_lm)
            + Int(emit_vary)
            + Int(emit_loc)
        )
        var explicit_count = len(response.headers)
        var cookie_count = len(response.cookies)
        var extra_count = extra_headers.count
        var total_headers = (
            well_known_count + explicit_count + cookie_count + extra_count
        )
        if total_headers > MaxHeaders:
            raise MerError[E].config(
                String("response header count exceeds explicit MaxHeaders")
            )

        # Validate well-known field values and explicit headers before allocating.
        var total_bytes = 0
        if emit_ct:
            var b = response.content_type.as_bytes()
            if not _is_valid_header_value(b):
                raise MerError[E].config(String("invalid content-type header"))
            total_bytes = _checked_add_bytes[E](total_bytes, len(b))
        if emit_cc:
            var b = response.cache_control.as_bytes()
            if not _is_valid_header_value(b):
                raise MerError[E].config(String("invalid cache-control header"))
            total_bytes = _checked_add_bytes[E](total_bytes, len(b))
        if emit_etag:
            var b = response.etag.as_bytes()
            if not _is_valid_header_value(b):
                raise MerError[E].config(String("invalid etag header"))
            total_bytes = _checked_add_bytes[E](total_bytes, len(b))
        if emit_lm:
            var b = response.last_modified.as_bytes()
            if not _is_valid_header_value(b):
                raise MerError[E].config(String("invalid last-modified header"))
            total_bytes = _checked_add_bytes[E](total_bytes, len(b))
        if emit_vary:
            var b = response.vary.as_bytes()
            if not _is_valid_header_value(b):
                raise MerError[E].config(String("invalid vary header"))
            total_bytes = _checked_add_bytes[E](total_bytes, len(b))
        if emit_loc:
            var b = response.location.as_bytes()
            if not _is_valid_header_value(b):
                raise MerError[E].config(String("invalid location header"))
            total_bytes = _checked_add_bytes[E](total_bytes, len(b))

        for i in range(explicit_count):
            ref h = response.headers[i]
            var nb = h.name.as_bytes()
            var vb = h.value.as_bytes()
            if not _is_valid_header_name(nb) or not _is_valid_header_value(vb):
                raise MerError[E].config(
                    String("invalid HTTP response header name or value")
                )
            total_bytes = _checked_add_bytes[E](total_bytes, len(nb))
            total_bytes = _checked_add_bytes[E](total_bytes, len(vb))

        for i in range(extra_count):
            var pair = extra_headers.pairs[i]
            var nb = _c_slice_to_span(pair.name)
            var vb = _c_slice_to_span(pair.value)
            if not _is_valid_header_name(nb) or not _is_valid_header_value(vb):
                raise MerError[E].config(
                    String("invalid extra HTTP response header name or value")
                )
            total_bytes = _checked_add_bytes[E](total_bytes, len(nb))
            total_bytes = _checked_add_bytes[E](total_bytes, len(vb))

        # Format cookies via `asgi.cookies` into a stack-fixed array (zero heap List).
        var staged_cookies = Array[Optional[RegionAllocation], MaxHeaders](
            fill_with=lambda (index: Int) -> Optional[RegionAllocation]: None
        )
        for i in range(cookie_count):
            var formatted: RegionAllocation
            try:
                formatted = response.cookies[i].format_allocation(alloc)
            except err:
                raise MerError[E].from_asgi(err)
            total_bytes = _checked_add_bytes[E](total_bytes, len(formatted))
            staged_cookies[i] = formatted^

        var backing: RegionAllocation
        try:
            backing = alloc.allocate_bytes(total_bytes, 1)
        except mem_err:
            raise MerError[E].from_memory(mem_err)

        var buf = HeaderBuf[MaxHeaders]()
        var cursor = 0
        var base_addr = 0
        if total_bytes > 0:
            base_addr = Int(backing.mutable_span().unsafe_ptr())

        # Helper closure-free inline copies directly into `backing`.
        if emit_ct:
            var vb = response.content_type.as_bytes()
            var vlen = len(vb)
            var val_slice = CAsgiSlice.empty()
            if vlen > 0:
                unsafe_memcpy(
                    dest=backing.mutable_span()
                    .unsafe_ptr()
                    .unsafe_offset(cursor),
                    src=vb.unsafe_ptr(),
                    count=vlen,
                )
                val_slice = CAsgiSlice(
                    c_size_t(base_addr + cursor), c_size_t(vlen)
                )
                cursor += vlen
            if not buf.push_raw(
                CAsgiSlice.from_static("content-type"), val_slice
            ):
                raise MerError[E].config(
                    String("response header count exceeds explicit MaxHeaders")
                )

        if emit_cc:
            var vb = response.cache_control.as_bytes()
            var vlen = len(vb)
            var val_slice = CAsgiSlice.empty()
            if vlen > 0:
                unsafe_memcpy(
                    dest=backing.mutable_span()
                    .unsafe_ptr()
                    .unsafe_offset(cursor),
                    src=vb.unsafe_ptr(),
                    count=vlen,
                )
                val_slice = CAsgiSlice(
                    c_size_t(base_addr + cursor), c_size_t(vlen)
                )
                cursor += vlen
            if not buf.push_raw(
                CAsgiSlice.from_static("cache-control"), val_slice
            ):
                raise MerError[E].config(
                    String("response header count exceeds explicit MaxHeaders")
                )

        if emit_etag:
            var vb = response.etag.as_bytes()
            var vlen = len(vb)
            var val_slice = CAsgiSlice.empty()
            if vlen > 0:
                unsafe_memcpy(
                    dest=backing.mutable_span()
                    .unsafe_ptr()
                    .unsafe_offset(cursor),
                    src=vb.unsafe_ptr(),
                    count=vlen,
                )
                val_slice = CAsgiSlice(
                    c_size_t(base_addr + cursor), c_size_t(vlen)
                )
                cursor += vlen
            if not buf.push_raw(CAsgiSlice.from_static("etag"), val_slice):
                raise MerError[E].config(
                    String("response header count exceeds explicit MaxHeaders")
                )

        if emit_lm:
            var vb = response.last_modified.as_bytes()
            var vlen = len(vb)
            var val_slice = CAsgiSlice.empty()
            if vlen > 0:
                unsafe_memcpy(
                    dest=backing.mutable_span()
                    .unsafe_ptr()
                    .unsafe_offset(cursor),
                    src=vb.unsafe_ptr(),
                    count=vlen,
                )
                val_slice = CAsgiSlice(
                    c_size_t(base_addr + cursor), c_size_t(vlen)
                )
                cursor += vlen
            if not buf.push_raw(
                CAsgiSlice.from_static("last-modified"), val_slice
            ):
                raise MerError[E].config(
                    String("response header count exceeds explicit MaxHeaders")
                )

        if emit_vary:
            var vb = response.vary.as_bytes()
            var vlen = len(vb)
            var val_slice = CAsgiSlice.empty()
            if vlen > 0:
                unsafe_memcpy(
                    dest=backing.mutable_span()
                    .unsafe_ptr()
                    .unsafe_offset(cursor),
                    src=vb.unsafe_ptr(),
                    count=vlen,
                )
                val_slice = CAsgiSlice(
                    c_size_t(base_addr + cursor), c_size_t(vlen)
                )
                cursor += vlen
            if not buf.push_raw(CAsgiSlice.from_static("vary"), val_slice):
                raise MerError[E].config(
                    String("response header count exceeds explicit MaxHeaders")
                )

        if emit_loc:
            var vb = response.location.as_bytes()
            var vlen = len(vb)
            var val_slice = CAsgiSlice.empty()
            if vlen > 0:
                unsafe_memcpy(
                    dest=backing.mutable_span()
                    .unsafe_ptr()
                    .unsafe_offset(cursor),
                    src=vb.unsafe_ptr(),
                    count=vlen,
                )
                val_slice = CAsgiSlice(
                    c_size_t(base_addr + cursor), c_size_t(vlen)
                )
                cursor += vlen
            if not buf.push_raw(CAsgiSlice.from_static("location"), val_slice):
                raise MerError[E].config(
                    String("response header count exceeds explicit MaxHeaders")
                )

        for i in range(explicit_count):
            ref h = response.headers[i]
            var nb = h.name.as_bytes()
            var vb = h.value.as_bytes()
            var nlen = len(nb)
            var vlen = len(vb)
            var name_slice = CAsgiSlice.empty()
            if nlen > 0:
                var dst = backing.mutable_span().unsafe_ptr()
                for k in range(nlen):
                    dst[unsafe_offset=cursor + k] = ascii_lower_byte(nb[k])
                name_slice = CAsgiSlice(
                    c_size_t(base_addr + cursor), c_size_t(nlen)
                )
                cursor += nlen
            var val_slice = CAsgiSlice.empty()
            if vlen > 0:
                unsafe_memcpy(
                    dest=backing.mutable_span()
                    .unsafe_ptr()
                    .unsafe_offset(cursor),
                    src=vb.unsafe_ptr(),
                    count=vlen,
                )
                val_slice = CAsgiSlice(
                    c_size_t(base_addr + cursor), c_size_t(vlen)
                )
                cursor += vlen
            if not buf.push_raw(name_slice, val_slice):
                raise MerError[E].config(
                    String("response header count exceeds explicit MaxHeaders")
                )

        for i in range(extra_count):
            var pair = extra_headers.pairs[i]
            var nb = _c_slice_to_span(pair.name)
            var vb = _c_slice_to_span(pair.value)
            var nlen = len(nb)
            var vlen = len(vb)
            var name_slice = CAsgiSlice.empty()
            if nlen > 0:
                var dst = backing.mutable_span().unsafe_ptr()
                for k in range(nlen):
                    dst[unsafe_offset=cursor + k] = ascii_lower_byte(nb[k])
                name_slice = CAsgiSlice(
                    c_size_t(base_addr + cursor), c_size_t(nlen)
                )
                cursor += nlen
            var val_slice = CAsgiSlice.empty()
            if vlen > 0:
                unsafe_memcpy(
                    dest=backing.mutable_span()
                    .unsafe_ptr()
                    .unsafe_offset(cursor),
                    src=vb.unsafe_ptr(),
                    count=vlen,
                )
                val_slice = CAsgiSlice(
                    c_size_t(base_addr + cursor), c_size_t(vlen)
                )
                cursor += vlen
            if not buf.push_raw(name_slice, val_slice):
                raise MerError[E].config(
                    String("response header count exceeds explicit MaxHeaders")
                )

        for i in range(cookie_count):
            if case .some(ref c_alloc) = staged_cookies[i]:
                var cb = c_alloc.as_span()
                var clen = len(cb)
                var val_slice = CAsgiSlice.empty()
                if clen > 0:
                    unsafe_memcpy(
                        dest=backing.mutable_span()
                        .unsafe_ptr()
                        .unsafe_offset(cursor),
                        src=cb.unsafe_ptr(),
                        count=clen,
                    )
                    val_slice = CAsgiSlice(
                        c_size_t(base_addr + cursor), c_size_t(clen)
                    )
                    cursor += clen
                if not buf.push_raw(
                    CAsgiSlice.from_static("set-cookie"), val_slice
                ):
                    raise MerError[E].config(
                        String(
                            "response header count exceeds explicit MaxHeaders"
                        )
                    )

        # Drop temporary cookie formatting allocations immediately; only `backing` remains live.
        _ = staged_cookies^
        return (buf^, Self(backing^))


# ---------------------------------------------------------------------------
# 5. Linear `HttpResponseHandle[HTTP_UNSTARTED]` Auto-Commitment
# ---------------------------------------------------------------------------


def _keep_pinned_until_exit[
    E: Movable & Deinitable
](
    pinned: MerPinnedResponseHeaders,
    var exit: Exit[NoneType, MerError[E]],
) -> Exit[NoneType, MerError[E]]:
    _ = pinned
    return exit^


def _retire_done_with_pinned[
    E: Movable & Deinitable
](
    pinned: MerPinnedResponseHeaders,
    var exit: Exit[HttpResponseHandle[HTTP_DONE, False, True], MerError[E]],
) -> Exit[NoneType, MerError[E]]:
    _ = pinned
    try:
        var done = exit^.take()
        _ = done^
        return Exit[NoneType, MerError[E]].success(None)
    except reason:
        return Exit[NoneType, MerError[E]].failure(reason^)


def commit_response_to_handle[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    MaxHeaders: Int,
](
    var response: MerResponse,
    var handle: HttpResponseHandle[HTTP_UNSTARTED],
    construction: PreparedMemory,
    payload_alloc: RegionAllocator,
) -> Effect[NoneType, MerError[E], R]:
    """Commit `response` through a linear `HttpResponseHandle[HTTP_UNSTARTED]` and auto-retire `HTTP_DONE`.

    - Enforces explicit caller `MaxHeaders` without clamping (returns `MerError[E].config(...)` on overflow).
    - Pins `MerPinnedResponseHeaders` strictly across the entire send operation (including `ASGI_PENDING`
      backpressure retries, failures, and cancellation) and reclaims regional bytes automatically.
    - Supports `MER_BODY_ALREADY_COMMITTED`, `MER_BODY_FILE_RANGE`, `MER_BODY_BYTES`,
      `MER_BODY_TEXT`, and `MER_BODY_EMPTY`.
    """
    comptime assert MaxHeaders >= 1, "MaxHeaders must be >= 1"

    var c: EffectConstruction[MerError[E], R]
    try:
        c = EffectConstruction[MerError[E], R](
            construction.try_clone(), _mer_on_memory[E]
        )
    except mem_err:
        _ = handle^
        _ = response^
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )

    if response.body_kind == MER_BODY_ALREADY_COMMITTED:
        _ = handle^
        _ = response^
        return Effect[NoneType, MerError[E], R].from_result_once_with_storage(
            c, Outcome[NoneType, MerError[E]].success(None)
        )

    if response.body_kind == MER_BODY_FILE_RANGE:
        if not response.file_range_req:
            _ = handle^
            _ = response^
            return Effect[
                NoneType, MerError[E], R
            ].from_result_once_with_storage(
                c,
                Outcome[NoneType, MerError[E]].failure(
                    MerError[E].config(
                        String("file-range response missing FileRangeRequest")
                    )
                ),
            )
        var fr = response.file_range_req.take()
        var materialized: Tuple[HeaderBuf[MaxHeaders], MerPinnedResponseHeaders]
        try:
            materialized = MerPinnedResponseHeaders.materialize_with_extra[
                MaxHeaders, 8, E
            ](response, fr.headers, payload_alloc, include_content_type=False)
        except mer_err:
            _ = handle^
            _ = response^
            return Effect[
                NoneType, MerError[E], R
            ].from_result_once_with_storage(
                c, Outcome[NoneType, MerError[E]].failure(mer_err^)
            )
        var hdr_buf, pinned = materialized^
        var effective_ct = (
            response.content_type.copy() if response.content_type.byte_length()
            > 0 else fr.content_type.copy()
        )
        var target_req = FileRangeRequest[MaxHeaders](
            fr.path.copy(),
            effective_ct^,
            hdr_buf^,
            fr.has_validators,
            fr.validators.copy(),
        )
        _ = response^
        return handle^.complete_file_range[MerError[E], R, MaxHeaders](
            c, _mer_on_asgi[E], target_req
        ).fold_exit_with_storage[
            MerPinnedResponseHeaders,
            NoneType,
            MerError[E],
            _retire_done_with_pinned[E],
        ](
            c, pinned^
        )

    var status = response.status_code
    if status < UInt16(100) or status > UInt16(599):
        _ = handle^
        _ = response^
        return Effect[NoneType, MerError[E], R].from_result_once_with_storage(
            c,
            Outcome[NoneType, MerError[E]].failure(
                MerError[E].config(
                    String("HTTP response status code must be in 100..=599")
                )
            ),
        )

    var body: AsgiBytes
    if response.body_kind == MER_BODY_EMPTY:
        body = AsgiBytes.empty()
    elif response.body_kind == MER_BODY_BYTES:
        if response.body_bytes:
            body = response.body_bytes.take()
        else:
            body = AsgiBytes.empty()
    elif response.body_kind == MER_BODY_TEXT:
        if response.body_text.byte_length() == 0:
            body = AsgiBytes.empty()
        else:
            try:
                body = AsgiBytes.copy_from_bytes(
                    payload_alloc, response.body_text.as_bytes()
                )
            except mem_err:
                _ = handle^
                _ = response^
                return Effect[
                    NoneType, MerError[E], R
                ].from_result_once_with_storage(
                    c,
                    Outcome[NoneType, MerError[E]].failure(
                        MerError[E].from_memory(mem_err)
                    ),
                )
    else:
        _ = handle^
        _ = response^
        return Effect[NoneType, MerError[E], R].from_result_once_with_storage(
            c,
            Outcome[NoneType, MerError[E]].failure(
                MerError[E].config(String("unknown MerResponse body_kind"))
            ),
        )

    if _is_bodyless_http_status(status) and len(body) > 0:
        _ = body^
        _ = handle^
        _ = response^
        return Effect[NoneType, MerError[E], R].from_result_once_with_storage(
            c,
            Outcome[NoneType, MerError[E]].failure(
                MerError[E].config(
                    String(
                        "bodyless HTTP status (1xx/204/205/304) forbids a"
                        " non-empty response body"
                    )
                )
            ),
        )

    var materialized: Tuple[HeaderBuf[MaxHeaders], MerPinnedResponseHeaders]
    try:
        materialized = MerPinnedResponseHeaders.materialize[MaxHeaders, E](
            response, payload_alloc, include_content_type=True
        )
    except mer_err:
        _ = body^
        _ = handle^
        _ = response^
        return Effect[NoneType, MerError[E], R].from_result_once_with_storage(
            c, Outcome[NoneType, MerError[E]].failure(mer_err^)
        )
    var hdr_buf, pinned = materialized^

    # Consume the linear unstarted handle and commit atomically while pinning headers until exit.
    _ = handle^
    _ = response^
    return asgi_send_http_complete[MerError[E], R, MaxHeaders](
        c, _mer_on_asgi[E], status, hdr_buf, body^
    ).fold_exit_with_storage[
        MerPinnedResponseHeaders,
        NoneType,
        MerError[E],
        _keep_pinned_until_exit[E],
    ](
        c, pinned^
    )
