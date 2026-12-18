"""Unit & FFI runtime tests for `@mpkgs/mer` Phase 2 HTTP layer (`mer.http`).

Covers:
1. All `HttpError` 2xx–5xx constructors, predicates, `MerError[E]` variants, and RFC 9457
   `HttpProblem` & `ValidationProblem` JSON rendering via `asgi.problem` into consumer
   `RegionAllocator` with 0-leak verification (`active == 0` and `active_payload == 0`).
2. `MerCookie` formatting via `asgi.cookies` (flags, `SameSite`, deletion cookie) + 0-leak proof.
3. `MerResponse` + `MerResponseDraft` merging, `from_http_error`, regional header/cookie pinning
   (`MerPinnedResponseHeaders`), strict `MaxHeaders` overflow rejection (zero clamps), and
   invalid header rejection + 0-leak proof.
4. `MerSseEvent` encoding via `asgi.sse` (`event:`, `id:`, `retry:`, `data:`) + 0-leak proof.
5. `MerFormParams.decode_url_encoded_static` + strict duplicate/missing rejection + RFC 9110
   `evaluate_validators_raw` / `check_preconditions_raw` (200 Proceed / 304 / 412) + 0-leak proof.
6. `MerRequest.dummy(...)` inspection, case-insensitive headers, `matchdict`, `override_renderer`,
   `response` draft, structured query/header/cookie extractors, `check_validators`,
   `read_body_bounded`, and `req.succeed` / `req.fail` / `req.http_error` Effect execution
   with full `check_mer_zero_leaks` verification.
"""

from std.collections import Array
from std.collections.string import StringSpan
from std.ffi import c_size_t
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    Defect,
    FailurePolicy,
    Finalization,
    HasMemory,
    PreparedMemory,
    ProviderFailure,
    Refusal,
    RegionAllocation,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.encoding.owned import EncodingBytes
from effect.schema.issue import SchemaIssue
from effect.schema.owned_writer import JsonWriter
from asgi import (
    AsgiBytes,
    AsgiError,
    AsgiErrorKind,
    CAsgiHeaderPair,
    CAsgiSlice,
    FieldBounds,
    FileRangeRequest,
    FormPolicy,
    HeaderBuf,
    PROBLEM_JSON_CONTENT_TYPE,
    SsePolicy,
    ValidatorEvaluation,
    evaluate_validators_raw,
)
from effect_html import inert_html, render_to_allocation
from mer.config import (
    MER_EXT_NONE,
    MerSegmentPlan,
    MerSlotLayout,
    carve_mer_segments,
    check_mer_zero_leaks,
)
from mer.http import (
    HttpError,
    MER_BODY_ALREADY_COMMITTED,
    MER_BODY_BYTES,
    MER_BODY_EMPTY,
    MER_BODY_FILE_RANGE,
    MER_BODY_TEXT,
    MER_CT_APPLICATION_JSON,
    MER_CT_TEXT_HTML,
    MER_CT_TEXT_PLAIN,
    MerCookie,
    MerError,
    MerFormParams,
    MerJsonWritable,
    MerPinnedResponseHeaders,
    MerRequest,
    MerResponse,
    MerResponseDraft,
    MerSseEvent,
    SAMESITE_LAX,
    SAMESITE_NONE,
    SAMESITE_STRICT,
    allocation_to_string,
    check_preconditions_raw,
    render_writable_json,
    validators_from_etag,
)


# ---------------------------------------------------------------------------
# Test Helpers (Regional Memory Provisioning, Substring Match, FailurePolicy)
# ---------------------------------------------------------------------------


def _make_test_plan() -> MerSegmentPlan:
    var slots = MerSlotLayout(
        driver_slots=32,
        driver_slot_bytes=4096,
        payload_slots=32,
        payload_slot_bytes=4096,
        cleanup_slots=8,
        cleanup_slot_bytes=2048,
        control_slots=8,
        control_slot_bytes=2048,
        cache_slots=0,
        cache_slot_bytes=0,
    )
    return MerSegmentPlan(
        total_root_bytes=2 * 1024 * 1024,
        root_alignment=CACHE_LINE_ALIGNMENT,
        slots=slots,
        asgi_rust_bytes=256 * 1024,
        asgi_rust_alignment=CACHE_LINE_ALIGNMENT,
        driver_alignment=CACHE_LINE_ALIGNMENT,
        payload_alignment=CACHE_LINE_ALIGNMENT,
        cleanup_alignment=CACHE_LINE_ALIGNMENT,
        control_alignment=CACHE_LINE_ALIGNMENT,
    )


def _assert_alloc_zero_leaks(alloc: RegionAllocator) raises:
    var u = alloc.memory().usage()
    assert_equal(u.active, 0)
    assert_equal(u.active_payload, 0)


def _contains(haystack: String, needle: StaticString) -> Bool:
    var hb = haystack.as_bytes()
    var nb = needle.as_bytes()
    var n = len(hb)
    var m = len(nb)
    if m == 0:
        return True
    if m > n:
        return False
    for i in range(n - m + 1):
        var ok = True
        for j in range(m):
            if hb[i + j] != nb[j]:
                ok = False
                break
        if ok:
            return True
    return False


def _c_slice_str(sl: CAsgiSlice) -> String:
    if sl.data == c_size_t(0) or sl.len == c_size_t(0):
        return String("")
    var sp = Span[UInt8, ImmUnsafeUntrackedOrigin](
        unsafe_ptr=Pointer[UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(sl.data)
        ),
        length=Int(sl.len),
    )
    return String(StringSpan(unsafe_from_utf8=sp))


struct _DummyMemEnv(HasMemory, UnsafeAuditedCapture):
    var mem: PreparedMemory

    @staticmethod
    def audit_capture():
        require_owned_capture[PreparedMemory]()

    def __init__(out self, var mem: PreparedMemory):
        self.mem = mem^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


struct _MerTestFailurePolicy[DomainErr: Movable & Deinitable = NoneType](
    Copyable, FailurePolicy, Movable
):
    comptime E = MerError[Self.DomainErr]

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> MerError[Self.DomainErr]:
        return MerError[Self.DomainErr].from_memory(reason.memory_error())

    def interruption(self) -> MerError[Self.DomainErr]:
        return MerError[Self.DomainErr].config(String("interrupted"))

    def provider_failure(
        self, reason: ProviderFailure
    ) -> MerError[Self.DomainErr]:
        _ = reason
        return MerError[Self.DomainErr].config(String("provider_failure"))

    def defect(self, var reason: Defect) -> MerError[Self.DomainErr]:
        _ = reason^
        return MerError[Self.DomainErr].config(String("defect"))

    def finalization(
        self, var reason: Finalization[MerError[Self.DomainErr]]
    ) -> MerError[Self.DomainErr]:
        _ = reason^
        return MerError[Self.DomainErr].config(String("finalization"))


def _double_domain(var code: Int) -> Int:
    return code * 2


struct _OkJsonPayload(Copyable, MerJsonWritable, Movable):
    var ok: Bool

    def __init__(out self, ok: Bool = True):
        self.ok = ok

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("ok"))
        w.boolean(self.ok)
        w.end_object()


# ---------------------------------------------------------------------------
# 1. HttpError 2xx–5xx, MerError[E], and RFC 9457 Problem JSON Tests
# ---------------------------------------------------------------------------


def test_http_errors_and_rfc9457_problem_rendering() raises:
    # 2xx Successful
    var e200 = HttpError.ok(String("ready"))
    assert_equal(e200.status_code, UInt16(200))
    assert_true(e200.is_successful())
    assert_false(e200.is_bodyless())
    var e201 = HttpError.created(
        detail=String("created"), location=String("/items/1")
    )
    assert_equal(e201.status_code, UInt16(201))
    assert_equal(e201.location, "/items/1")
    var e202 = HttpError.accepted()
    assert_equal(e202.status_code, UInt16(202))
    var e204 = HttpError.no_content()
    assert_equal(e204.status_code, UInt16(204))
    assert_true(e204.is_successful())
    assert_true(e204.is_bodyless())

    # 3xx Redirection
    var e301 = HttpError.moved_permanently(String("/new"))
    assert_equal(e301.status_code, UInt16(301))
    assert_true(e301.is_redirect())
    assert_equal(e301.location, "/new")
    assert_equal(HttpError.found(String("/tmp")).status_code, UInt16(302))
    assert_equal(HttpError.see_other(String("/other")).status_code, UInt16(303))
    var e304 = HttpError.not_modified()
    assert_equal(e304.status_code, UInt16(304))
    assert_true(e304.is_redirect())
    assert_true(e304.is_bodyless())
    assert_equal(
        HttpError.temporary_redirect(String("/t")).status_code, UInt16(307)
    )
    assert_equal(
        HttpError.permanent_redirect(String("/p")).status_code, UInt16(308)
    )

    # 4xx Client Error
    assert_equal(HttpError.bad_request().status_code, UInt16(400))
    var e401 = HttpError.unauthorized(
        detail=String("auth needed"),
        www_authenticate=String('Bearer realm="api"'),
    )
    assert_equal(e401.status_code, UInt16(401))
    assert_equal(e401.www_authenticate, 'Bearer realm="api"')
    var e403 = HttpError.forbidden(String("nope"))
    assert_equal(e403.status_code, UInt16(403))
    assert_true(e403.is_client_error())
    assert_true(e403.is_forbidden())
    var e404 = (
        HttpError.not_found(String("widget missing"))
        .with_type_uri(StaticString("https://example.com/probs/not-found"))
        .with_instance(String("/widgets/99"))
    )
    assert_equal(e404.status_code, UInt16(404))
    assert_true(e404.is_not_found())
    var e405 = HttpError.method_not_allowed(allow=String("GET, HEAD"))
    assert_equal(e405.status_code, UInt16(405))
    assert_equal(e405.allow_header, "GET, HEAD")
    assert_equal(HttpError.not_acceptable().status_code, UInt16(406))
    assert_equal(HttpError.conflict().status_code, UInt16(409))
    assert_equal(HttpError.gone().status_code, UInt16(410))
    assert_equal(HttpError.precondition_failed().status_code, UInt16(412))
    assert_equal(HttpError.payload_too_large().status_code, UInt16(413))
    assert_equal(HttpError.unsupported_media_type().status_code, UInt16(415))
    var e422 = (
        HttpError.unprocessable_entity(String("invalid input"))
        .with_validation_error(String("email"), String("required"))
        .with_validation_error(String("age"), String("must be positive"))
    )
    assert_equal(e422.status_code, UInt16(422))
    assert_true(e422.has_validation_errors())
    assert_equal(len(e422.validation_errors), 2)
    var e429 = HttpError.too_many_requests(
        detail=String("slow down"), retry_after_secs=60
    )
    assert_equal(e429.status_code, UInt16(429))
    if case .some(ra) = e429.retry_after_secs:
        assert_equal(ra, 60)
    else:
        assert_true(False)

    # 5xx Server Error
    var e500 = HttpError.internal_server_error()
    assert_equal(e500.status_code, UInt16(500))
    assert_true(e500.is_server_error())
    assert_equal(HttpError.not_implemented().status_code, UInt16(501))
    assert_equal(HttpError.bad_gateway().status_code, UInt16(502))
    var e503 = HttpError.service_unavailable(retry_after_secs=15)
    assert_equal(e503.status_code, UInt16(503))
    assert_equal(HttpError.gateway_timeout().status_code, UInt16(504))

    # RFC 9457 JSON rendering via `asgi.problem` into consumer `RegionAllocator` + 0-leak proof
    var (segs, sealed) = carve_mer_segments[MER_EXT_NONE](_make_test_plan())
    var alloc = RegionAllocator(segs.asgi_payload_mem)

    var prob_bytes = e404.render_problem_into(alloc, 2048)
    var prob_json = prob_bytes.to_utf8_string()
    assert_true(_contains(prob_json, '"status":404'))
    assert_true(_contains(prob_json, '"title":"Not Found"'))
    assert_true(_contains(prob_json, '"detail":"widget missing"'))
    assert_true(
        _contains(prob_json, '"type":"https://example.com/probs/not-found"')
    )
    assert_true(_contains(prob_json, '"instance":"/widgets/99"'))
    _ = prob_bytes^
    _assert_alloc_zero_leaks(alloc)

    var val_bytes = e422.render_problem_into(alloc, 2048)
    var val_json = val_bytes.to_utf8_string()
    assert_true(_contains(val_json, '"status":422'))
    assert_true(_contains(val_json, '"title":"Unprocessable Entity"'))
    assert_true(_contains(val_json, '"email"'))
    assert_true(_contains(val_json, '"required"'))
    assert_true(_contains(val_json, '"age"'))
    assert_true(_contains(val_json, '"must be positive"'))
    _ = val_bytes^
    _assert_alloc_zero_leaks(alloc)

    # Strict `max_bytes` overflow & invalid bound rejection (zero silent clamps)
    var rejected_limit = False
    try:
        var too_small = e404.render_problem_into(alloc, 8)
        _ = too_small^
    except err:
        assert_true(err.is_output_limit())
        rejected_limit = True
    assert_true(rejected_limit)

    var rejected_zero = False
    try:
        var bad = e404.render_problem_into(alloc, 0)
        _ = bad^
    except err:
        assert_true(err.is_config())
        rejected_zero = True
    assert_true(rejected_zero)
    _assert_alloc_zero_leaks(alloc)

    # MerError[Int] closed sum & domain mapping
    var d_err = MerError[Int].domain(21)
    assert_true(d_err.is_domain())
    var mapped = d_err^.map_domain[Int](_double_domain)
    if case .some(v) = mapped^.take_domain():
        assert_equal(v, 42)
    else:
        assert_true(False)

    var nf_err = MerError[NoneType].not_found(String("no route"))
    assert_true(nf_err.is_not_found())
    assert_equal(nf_err.to_http_error().status_code, UInt16(404))

    var cfg_err = MerError[NoneType].config(String("secret internal detail"))
    assert_true(cfg_err.is_config())
    # Internal config errors must never leak raw details into client 500s.
    assert_equal(cfg_err.to_http_error().status_code, UInt16(500))
    assert_equal(cfg_err.to_http_error().detail, "")

    _ = alloc^
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 2. MerCookie Formatting (`asgi.cookies`) + 0-Leak Cleanup
# ---------------------------------------------------------------------------


def test_mer_cookie_formatting_and_zero_leak() raises:
    var (segs, sealed) = carve_mer_segments[MER_EXT_NONE](_make_test_plan())
    var alloc = RegionAllocator(segs.asgi_payload_mem)

    var session_cookie = (
        MerCookie.create(String("sid"), String("tok-xyz"))
        .with_path(String("/app"))
        .with_domain(String("example.com"))
        .with_max_age(Int64(3600))
        .with_http_only(True)
        .with_secure(True)
        .with_partitioned(True)
        .with_same_site(SAMESITE_STRICT)
    )
    var formatted_bytes = session_cookie.format_bytes(alloc)
    var formatted = formatted_bytes.to_utf8_string()
    assert_true(_contains(formatted, "sid=tok-xyz"))
    assert_true(_contains(formatted, "Path=/app"))
    assert_true(_contains(formatted, "Domain=example.com"))
    assert_true(_contains(formatted, "Max-Age=3600"))
    assert_true(_contains(formatted, "HttpOnly"))
    assert_true(_contains(formatted, "Secure"))
    assert_true(_contains(formatted, "Partitioned"))
    assert_true(_contains(formatted, "SameSite=Strict"))
    _ = formatted_bytes^
    _assert_alloc_zero_leaks(alloc)

    var cross_site = (
        MerCookie.create(String("prefs"), String("dark"))
        .with_secure(True)
        .with_same_site(SAMESITE_NONE)
    )
    var cs_str = cross_site.format_string(alloc)
    assert_true(_contains(cs_str, "prefs=dark"))
    assert_true(_contains(cs_str, "SameSite=None"))
    assert_true(_contains(cs_str, "Secure"))
    _assert_alloc_zero_leaks(alloc)

    var del_cookie = MerCookie.deletion(String("sid"), path=String("/app"))
    assert_true(del_cookie.is_deletion())
    var del_str = del_cookie.format_string(alloc)
    assert_true(_contains(del_str, "sid="))
    assert_true(_contains(del_str, "Max-Age=0"))
    assert_true(_contains(del_str, "Path=/app"))
    _assert_alloc_zero_leaks(alloc)

    _ = alloc^
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 3. MerResponse, MerResponseDraft, Regional Header Pinning & MaxHeaders Gate
# ---------------------------------------------------------------------------


def test_mer_response_draft_pinning_and_max_headers_overflow() raises:
    var (segs, sealed) = carve_mer_segments[MER_EXT_NONE](_make_test_plan())
    var alloc = RegionAllocator(segs.asgi_payload_mem)

    # Draft mutation & merge semantics
    var draft = MerResponseDraft()
    assert_true(draft.is_empty())
    draft.set_status(UInt16(201))
    draft.set_header(String("X-Trace-Id"), String("old"))
    draft.set_header(String("x-trace-id"), String("trace-99"))
    draft.add_header(String("X-Multi"), String("one"))
    draft.add_header(String("X-Multi"), String("two"))
    draft.set_cache_control(String("no-store"))
    draft.set_etag(String('"v1"'))
    draft.set_vary(String("Accept-Encoding"))
    draft.set_cookie(
        MerCookie.create(String("sid"), String("abc")).with_same_site(
            SAMESITE_LAX
        )
    )
    assert_false(draft.is_empty())
    assert_equal(len(draft.headers), 3)

    var resp = (
        MerResponse.text(String("created payload"))
        .set_header(String("X-Explicit"), String("wins"))
        .merge_draft(draft)
    )
    assert_equal(resp.status_code, UInt16(201))
    assert_equal(resp.body_kind, MER_BODY_TEXT)
    assert_equal(resp.cache_control, "no-store")
    assert_equal(resp.etag, '"v1"')
    assert_equal(resp.vary, "Accept-Encoding")
    assert_equal(len(resp.headers), 4)
    assert_equal(len(resp.cookies), 1)

    # Materialize into regional `MerPinnedResponseHeaders` (content-type + cache-control
    # + etag + vary + 4 explicit headers + 1 cookie = 9 total headers)
    var hdr_buf: HeaderBuf[12]
    var pinned_opt: Optional[MerPinnedResponseHeaders]
    try:
        var (b, p) = MerPinnedResponseHeaders.materialize[12, NoneType](
            resp, alloc
        )
        hdr_buf = b^
        pinned_opt = p^
    except mer_err:
        raise Error(String(mer_err))
    var pinned = pinned_opt.take()
    assert_equal(hdr_buf.count, 9)
    assert_true(pinned.backing_bytes() > 0)

    # Verify lowercase header names and exact values live in `pinned`
    assert_equal(_c_slice_str(hdr_buf.pairs[0].name), "content-type")
    assert_equal(
        _c_slice_str(hdr_buf.pairs[0].value), String(MER_CT_TEXT_PLAIN)
    )
    assert_equal(_c_slice_str(hdr_buf.pairs[1].name), "cache-control")
    assert_equal(_c_slice_str(hdr_buf.pairs[1].value), "no-store")
    assert_equal(_c_slice_str(hdr_buf.pairs[2].name), "etag")
    assert_equal(_c_slice_str(hdr_buf.pairs[2].value), '"v1"')
    assert_equal(_c_slice_str(hdr_buf.pairs[3].name), "vary")
    assert_equal(_c_slice_str(hdr_buf.pairs[3].value), "Accept-Encoding")
    assert_equal(_c_slice_str(hdr_buf.pairs[4].name), "x-explicit")
    assert_equal(_c_slice_str(hdr_buf.pairs[4].value), "wins")
    assert_equal(_c_slice_str(hdr_buf.pairs[5].name), "x-trace-id")
    assert_equal(_c_slice_str(hdr_buf.pairs[5].value), "trace-99")
    assert_equal(_c_slice_str(hdr_buf.pairs[8].name), "set-cookie")
    assert_true(_contains(_c_slice_str(hdr_buf.pairs[8].value), "sid=abc"))

    # Drop pinned backing and prove 0 leaks
    _ = pinned^
    _assert_alloc_zero_leaks(alloc)

    # Strict `MaxHeaders` overflow rejection (zero silent clamps/truncation!)
    var overflowed = False
    try:
        var too_many = MerPinnedResponseHeaders.materialize[4, NoneType](
            resp, alloc
        )
        _ = too_many^
    except mer_err:
        assert_true(mer_err.is_config())
        overflowed = True
    assert_true(overflowed)
    _assert_alloc_zero_leaks(alloc)

    # Reject CRLF header injection loudly
    var bad_resp = MerResponse.text(String("ok")).set_header(
        String("X-Bad"), String("ok\r\nEvil: 1")
    )
    var rejected_crlf = False
    try:
        var bad_mat = MerPinnedResponseHeaders.materialize[4, NoneType](
            bad_resp, alloc
        )
        _ = bad_mat^
    except mer_err:
        assert_true(mer_err.is_config())
        rejected_crlf = True
    assert_true(rejected_crlf)
    _assert_alloc_zero_leaks(alloc)

    # `from_http_error` with RFC 9457 JSON + RFC 9110 headers
    var rate_err = HttpError.too_many_requests(
        detail=String("burst limit"), retry_after_secs=30
    )
    var prob_resp = MerResponse.from_http_error(
        rate_err, alloc, 2048, as_problem_json=True
    )
    assert_equal(prob_resp.status_code, UInt16(429))
    assert_equal(prob_resp.content_type, String(PROBLEM_JSON_CONTENT_TYPE))
    assert_equal(prob_resp.body_kind, MER_BODY_BYTES)
    if case .some(ra_val) = prob_resp.header("retry-after"):
        assert_equal(ra_val, "30")
    else:
        assert_true(False)
    if case .some(ref b) = prob_resp.body_bytes:
        assert_true(_contains(b.to_utf8_string(), '"status":429'))
    else:
        assert_true(False)
    _ = prob_resp^
    _assert_alloc_zero_leaks(alloc)

    # Other constructors (HTML strictly via `effect_html`, JSON strictly via `MerJsonWritable`)
    var h = inert_html()
    var html_node = h.p((), (h.text(StringSpan("hi")),))
    var html_alloc_opt: Optional[RegionAllocation]
    try:
        html_alloc_opt = render_to_allocation(html_node, alloc, 128)
    except html_err:
        raise Error(String(html_err))
    var html_alloc = html_alloc_opt.take()
    var r_html = MerResponse.html(AsgiBytes.from_allocation(alloc, html_alloc^))
    assert_equal(r_html.content_type, String(MER_CT_TEXT_HTML))

    var r_json_opt: Optional[MerResponse]
    try:
        r_json_opt = render_writable_json[_OkJsonPayload, NoneType](
            _OkJsonPayload(True), segs.asgi_driver_mem, alloc, 128
        )
    except mer_err:
        raise Error(String(mer_err))
    var r_json = r_json_opt.take()
    assert_equal(r_json.content_type, String(MER_CT_APPLICATION_JSON))
    var r_redir = MerResponse.redirect(
        String("/login"), status_code=UInt16(303)
    )
    assert_equal(r_redir.status_code, UInt16(303))
    assert_equal(r_redir.location, "/login")
    assert_equal(r_redir.body_kind, MER_BODY_EMPTY)
    var r_done = MerResponse.already_committed()
    assert_equal(r_done.body_kind, MER_BODY_ALREADY_COMMITTED)
    assert_true(r_done.is_already_committed())
    var r_file = MerResponse.file_range(
        FileRangeRequest.create("/tmp/a.txt", "text/plain")
    )
    assert_equal(r_file.body_kind, MER_BODY_FILE_RANGE)

    draft.clear()
    assert_true(draft.is_empty())

    _ = resp^
    _ = bad_resp^
    _ = r_html^
    _ = r_json^
    _ = r_redir^
    _ = r_done^
    _ = r_file^
    _ = alloc^
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 4. MerSseEvent Encoding (`asgi.sse`) + 0-Leak Cleanup
# ---------------------------------------------------------------------------


def test_mer_sse_event_encoding_and_zero_leak() raises:
    var (segs, sealed) = carve_mer_segments[MER_EXT_NONE](_make_test_plan())
    var alloc = RegionAllocator(segs.asgi_payload_mem)

    var policy = SsePolicy(1024, 128)
    var ev = (
        MerSseEvent.data("line one\nline two")
        .with_event("update")
        .with_id("evt-42")
        .with_retry_ms(UInt64(5000))
    )
    var encoded_bytes = ev.encode_bytes(policy, alloc)
    var text = encoded_bytes.to_utf8_string()
    assert_true(_contains(text, "event: update\n"))
    assert_true(_contains(text, "id: evt-42\n"))
    assert_true(_contains(text, "retry: 5000\n"))
    assert_true(_contains(text, "data: line one\n"))
    assert_true(_contains(text, "data: line two\n"))
    _ = encoded_bytes^
    _assert_alloc_zero_leaks(alloc)

    # Frame overflow rejected loudly
    var tiny_policy = SsePolicy(8, 8)
    var overflowed = False
    try:
        var too_big = ev.encode_bytes(tiny_policy, alloc)
        _ = too_big^
    except err:
        assert_true(err.is_output_limit() or err.kind == AsgiErrorKind.invalid)
        overflowed = True
    assert_true(overflowed)
    _assert_alloc_zero_leaks(alloc)

    _ = alloc^
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 5. MerFormParams Decoding & RFC 9110 Conditional Validators (200 / 304 / 412)
# ---------------------------------------------------------------------------


def test_form_params_and_validators_raw() raises:
    var (segs, sealed) = carve_mer_segments[MER_EXT_NONE](_make_test_plan())
    var alloc = RegionAllocator(segs.asgi_payload_mem)

    var form = MerFormParams.decode_url_encoded_static(
        StaticString("name=Ada+Lovelace&tag=a&tag=b&debug=1"), alloc
    )
    assert_equal(len(form), 4)
    assert_equal(form.get_one_string("name"), "Ada Lovelace")
    assert_equal(form.count_for("tag"), 2)
    if case .some(t0) = form.nth_string_for("tag", 0):
        assert_equal(t0, "a")
    else:
        assert_true(False)
    if case .some(t1) = form.nth_string_for("tag", 1):
        assert_equal(t1, "b")
    else:
        assert_true(False)
    assert_true(form.flag("debug"))
    assert_false(form.flag("missing"))

    # Strict duplicate & missing rejection (zero silent last-wins)
    var dup_get_one = False
    try:
        _ = form.get_one("tag")
    except err:
        assert_equal(err.kind, AsgiErrorKind.invalid)
        dup_get_one = True
    assert_true(dup_get_one)

    var dup_opt = False
    try:
        _ = form.get_optional_unique("tag")
    except err:
        assert_equal(err.kind, AsgiErrorKind.invalid)
        dup_opt = True
    assert_true(dup_opt)

    var dup_flag = False
    try:
        _ = form.flag("tag")
    except err:
        assert_equal(err.kind, AsgiErrorKind.invalid)
        dup_flag = True
    assert_true(dup_flag)

    var missing_one = False
    try:
        _ = form.get_one("nope")
    except err:
        assert_equal(err.kind, AsgiErrorKind.invalid)
        missing_one = True
    assert_true(missing_one)

    _ = form^
    _assert_alloc_zero_leaks(alloc)

    # RFC 9110 conditional validator evaluation: Proceed (200), NotModified (304), PreconditionFailed (412)
    var validators = validators_from_etag(String('"v1"'))
    var empty_arr = Array[CAsgiHeaderPair, 1](fill=CAsgiHeaderPair.empty())
    var empty_span = Span(empty_arr)[0:0]
    var eval_ok = evaluate_validators_raw("GET", empty_span, validators, alloc)
    assert_true(eval_ok.outcome.is_proceed())
    assert_equal(eval_ok.etag_string(), '"v1"')
    _ = eval_ok^
    _assert_alloc_zero_leaks(alloc)

    var inm_arr = Array[CAsgiHeaderPair, 1](
        fill=CAsgiHeaderPair(
            CAsgiSlice.from_static("if-none-match"),
            CAsgiSlice.from_static('"v1"'),
        )
    )
    var inm_span = Span(inm_arr)
    var eval_304 = evaluate_validators_raw("GET", inm_span, validators, alloc)
    assert_true(eval_304.outcome.is_not_modified())
    _ = eval_304^
    var caught_304 = False
    try:
        var unreachable = check_preconditions_raw[NoneType](
            "GET", inm_span, validators, alloc
        )
        _ = unreachable^
    except mer_err:
        assert_true(mer_err.is_http())
        if case .some(he) = mer_err.http_error():
            assert_equal(he.status_code, UInt16(304))
        else:
            assert_true(False)
        caught_304 = True
    assert_true(caught_304)
    _assert_alloc_zero_leaks(alloc)

    var im_arr = Array[CAsgiHeaderPair, 1](
        fill=CAsgiHeaderPair(
            CAsgiSlice.from_static("if-match"),
            CAsgiSlice.from_static('"stale"'),
        )
    )
    var im_span = Span(im_arr)
    var eval_412 = evaluate_validators_raw("PUT", im_span, validators, alloc)
    assert_true(eval_412.outcome.is_precondition_failed())
    _ = eval_412^
    var caught_412 = False
    try:
        var unreachable = check_preconditions_raw[NoneType](
            "PUT", im_span, validators, alloc
        )
        _ = unreachable^
    except mer_err:
        assert_true(mer_err.is_http())
        if case .some(he) = mer_err.http_error():
            assert_equal(he.status_code, UInt16(412))
        else:
            assert_true(False)
        caught_412 = True
    assert_true(caught_412)
    _assert_alloc_zero_leaks(alloc)

    _ = alloc^
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 6. MerRequest.dummy Inspection, Validators, Body & Effect Execution
# ---------------------------------------------------------------------------


def test_mer_request_dummy_and_effects() raises:
    var (segs, sealed) = carve_mer_segments[MER_EXT_NONE](_make_test_plan())
    var alloc = RegionAllocator(segs.asgi_payload_mem)

    var req = MerRequest.dummy(
        String("GET"),
        String("/items/42"),
        segs.asgi_driver_mem,
        alloc,
        query_string=String("q=mojo&flag=1"),
        scheme=String("https"),
        host=String("api.example.com"),
    )
    assert_false(req.is_live())
    assert_equal(req.method(), "GET")
    assert_equal(req.path(), "/items/42")
    assert_equal(req.raw_path(), "/items/42")
    assert_equal(req.query_string(), "q=mojo&flag=1")
    assert_equal(req.scheme(), "https")
    assert_equal(req.host(), "api.example.com")

    # Case-insensitive header lookup & Pyramid header shortcuts
    req.set_dummy_header(
        String("Content-Type"), String("application/json; charset=utf-8")
    )
    req.set_dummy_header(String("Accept"), String("application/problem+json"))
    req.set_dummy_header(String("If-None-Match"), String('"v1"'))
    req.set_dummy_header(
        String("If-Modified-Since"), String("Wed, 21 Oct 2015 07:28:00 GMT")
    )
    req.set_dummy_header(String("Cookie"), String("theme=dark; lang=en"))
    req.set_dummy_header(String("Last-Event-ID"), String("cursor-7"))

    if case .some(ct) = req.content_type():
        assert_equal(ct, "application/json; charset=utf-8")
    else:
        assert_true(False)
    if case .some(ct_upper) = req.header("CONTENT-TYPE"):
        assert_equal(ct_upper, "application/json; charset=utf-8")
    else:
        assert_true(False)
    if case .some(acc) = req.accept():
        assert_equal(acc, "application/problem+json")
    else:
        assert_true(False)
    if case .some(inm) = req.if_none_match():
        assert_equal(inm, '"v1"')
    else:
        assert_true(False)
    if case .some(ims) = req.if_modified_since():
        assert_equal(ims, "Wed, 21 Oct 2015 07:28:00 GMT")
    else:
        assert_true(False)

    # Route metadata, matchdict, override_renderer, staged response draft
    req.set_matched_route(UInt32(7), String("item_detail"))
    if case .some(rid) = req.matched_route_id():
        assert_equal(rid, UInt32(7))
    else:
        assert_true(False)
    assert_equal(req.matched_route_name(), "item_detail")

    req.set_matchdict_entry(String("id"), String("42"))
    assert_true(req.has_matchdict("id"))
    assert_false(req.has_matchdict("missing"))
    if case .some(id_val) = req.matchdict("id"):
        assert_equal(id_val, "42")
    else:
        assert_true(False)

    req.set_override_renderer(String("json"))
    assert_equal(req.override_renderer, "json")

    req.response.set_header(String("X-Req-Draft"), String("yes"))
    req.response.set_status(UInt16(202))
    var merged = MerResponse.text(String("ok")).merge_draft(req.response)
    assert_equal(merged.status_code, UInt16(202))
    if case .some(dr_val) = merged.header("x-req-draft"):
        assert_equal(dr_val, "yes")
    else:
        assert_true(False)
    _ = merged^

    # Structured query/header/cookie extractors & SSE cursor on dummy request
    var bounds = FieldBounds.bytes(1, 64)
    var q_alloc = req.query_required("q", bounds)
    assert_equal(allocation_to_string(q_alloc), "mojo")
    _ = q_alloc^
    assert_true(req.query_flag("flag", bounds))
    var c_alloc = req.cookie_required("theme", bounds)
    assert_equal(allocation_to_string(c_alloc), "dark")
    _ = c_alloc^
    if case .some(cursor) = req.last_event_id(SsePolicy(1024, 64)):
        assert_equal(cursor, "cursor-7")
    else:
        assert_true(False)

    # `req.check_validators` against dummy headers -> 304 NotModified
    var got_304 = False
    try:
        var eval = req.check_validators[NoneType](
            validators_from_etag(String('"v1"'))
        )
        _ = eval^
    except mer_err:
        assert_true(mer_err.is_http())
        if case .some(he) = mer_err.http_error():
            assert_equal(he.status_code, UInt16(304))
        else:
            assert_true(False)
        got_304 = True
    assert_true(got_304)

    # Different ETag -> Proceed
    var eval_opt: Optional[ValidatorEvaluation]
    try:
        eval_opt = req.check_validators[NoneType](
            validators_from_etag(String('"v2"'))
        )
    except mer_err:
        raise Error(String(mer_err))
    var eval_proceed = eval_opt.take()
    assert_true(eval_proceed.outcome.is_proceed())
    assert_equal(eval_proceed.etag_string(), '"v2"')
    _ = eval_proceed^

    # Effect execution via `req.succeed`, `req.fail`, `req.http_error`, `req.read_dummy_body_bounded`
    var env = _DummyMemEnv(segs.asgi_driver_mem.try_clone())
    var policy = _MerTestFailurePolicy[NoneType]()

    var eff_ok = req.succeed[Int, NoneType, _DummyMemEnv](42)
    var out_ok = eff_ok.run(env, policy)
    assert_true(out_ok.is_success())
    var got_ok: Int
    try:
        got_ok = out_ok^.take()
    except mer_err:
        raise Error(String(mer_err))
    assert_equal(got_ok, 42)
    _ = eff_ok^

    var eff_fail = req.fail[Int, NoneType, _DummyMemEnv](
        MerError[NoneType].forbidden(String("denied"))
    )
    var out_fail = eff_fail.run(env, policy)
    assert_true(out_fail.is_failure())
    var failed_forbidden = False
    try:
        _ = out_fail^.take()
    except mer_err:
        assert_true(mer_err.is_forbidden())
        assert_equal(mer_err.detail_message(), "denied")
        failed_forbidden = True
    assert_true(failed_forbidden)
    _ = eff_fail^

    var eff_http = req.http_error[Int, NoneType, _DummyMemEnv](
        HttpError.not_found(String("no item"))
    )
    var out_http = eff_http.run(env, policy)
    assert_true(out_http.is_failure())
    var failed_404 = False
    try:
        _ = out_http^.take()
    except mer_err:
        assert_true(mer_err.is_not_found())
        if case .some(he) = mer_err.http_error():
            assert_equal(he.status_code, UInt16(404))
            assert_equal(he.detail, "no item")
        else:
            assert_true(False)
        failed_404 = True
    assert_true(failed_404)
    _ = eff_http^

    # Bounded dummy body read (within cap & strict overflow failure)
    req.set_dummy_body_text(String("hello body"))
    var eff_body = req.read_dummy_body_bounded[NoneType, _DummyMemEnv](32)
    var out_body = eff_body.run(env, policy)
    assert_true(out_body.is_success())
    var body_opt: Optional[EncodingBytes]
    try:
        body_opt = out_body^.take()
    except mer_err:
        raise Error(String(mer_err))
    var body_bytes = body_opt.take()
    assert_equal(len(body_bytes), 10)
    assert_equal(
        String(StringSpan(unsafe_from_utf8=body_bytes.as_slice())),
        "hello body",
    )
    _ = body_bytes^
    _ = eff_body^

    var eff_over = req.read_dummy_body_bounded[NoneType, _DummyMemEnv](4)
    var out_over = eff_over.run(env, policy)
    assert_true(out_over.is_failure())
    var body_limit_hit = False
    try:
        var unreachable = out_over^.take()
        _ = unreachable^
    except mer_err:
        assert_true(mer_err.is_asgi())
        if case .some(ae) = mer_err.asgi_error():
            assert_true(ae.is_output_limit())
        else:
            assert_true(False)
        body_limit_hit = True
    assert_true(body_limit_hit)
    _ = eff_over^

    # Dummy form read via `req.read_dummy_form`
    req.set_dummy_body_text(String("user=alice&role=admin"))
    var eff_form = req.read_dummy_form[NoneType, _DummyMemEnv](
        FormPolicy.bytes(256, 8, 2, 64)
    )
    var out_form = eff_form.run(env, policy)
    assert_true(out_form.is_success())
    var form_opt: Optional[MerFormParams]
    try:
        form_opt = out_form^.take()
    except mer_err:
        raise Error(String(mer_err))
    var parsed_form = form_opt.take()
    assert_equal(parsed_form.get_one_string("user"), "alice")
    assert_equal(parsed_form.get_one_string("role"), "admin")
    _ = parsed_form^
    _ = eff_form^

    # Drop request, env, and allocator; verify 0 leaked bytes across all carved segments
    _ = req^
    _ = env^
    _ = alloc^
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


def main() raises:
    test_http_errors_and_rfc9457_problem_rendering()
    test_mer_cookie_formatting_and_zero_leak()
    test_mer_response_draft_pinning_and_max_headers_overflow()
    test_mer_sse_event_encoding_and_zero_leak()
    test_form_params_and_validators_raw()
    test_mer_request_dummy_and_effects()
    print("test_mer_http: ALL PASSED")
