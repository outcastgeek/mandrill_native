"""Mojo 1.3 unit tests for Phase 0A ASGI HTTP extras:
- Compile-time C-ABI layout locks (`assert_c_abi_layouts`)
- Typed reversible routing (`AsgiRouteTable`, `AsgiRouteSegment`, `AsgiRouteParam`, RFC 3986 `build_path`, `EXT_ASGI_ROUTE_MATCH`)
- Form policy storage demand (`FormPolicy.prepared_storage_bytes`) & URL-encoded decoder (`asgi_decode_url_encoded_static`)
- RFC 9110 conditional validators (`ResourceValidators`, `evaluate_validators_raw`)
- RFC 9110 content negotiation & media type validation (`MediaOffer`, `validate_media_type`, `negotiate_accept_headers`)
- Validated `Set-Cookie` formatting (`CookieSpec`, `SameSite`, `format_cookie_string`)
- RFC 9457 JSON problems & validation problems (`HttpProblem`, `ValidationErrorEntry`, `render_problem_string`, `render_validation_problem_string`)
- SSE framing (`SsePolicy`, `SseRecord`, `encode_sse_record_string`)
- File range request descriptor (`FileRangeRequest`)
- Strict zero-leak consumer `RegionAllocator` reclamation check.
"""

from std.collections import Array
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionAllocator,
    RegionKey,
)
from asgi import (
    ASGI_METHOD_GET,
    ASGI_ROUTE_SCALAR_STRING,
    ASGI_ROUTE_SCALAR_U64,
    ASGI_ROUTE_SCALAR_UUID,
    EXT_ASGI_ROUTE_MATCH,
    PROBLEM_JSON_CONTENT_TYPE,
    SSE_CONTENT_TYPE,
    AsgiError,
    AsgiErrorKind,
    AsgiExtensions,
    AsgiMethod,
    AsgiMiddlewareLayer,
    AsgiRouteParam,
    AsgiRouteSegment,
    AsgiRouteTable,
    AsgiServerMiddlewareRegistry,
    AsgiServerStage,
    CAsgiHeaderPair,
    CAsgiMediaOffer,
    CAsgiParamPair,
    CAsgiRouteSegment,
    CAsgiSlice,
    CAsgiValidationErrorEntry,
    ConditionalOutcome,
    CookieSpec,
    FileRangeRequest,
    FormPolicy,
    HttpProblem,
    MediaOffer,
    ResourceValidators,
    SameSite,
    SsePolicy,
    SseRecord,
    ValidationErrorEntry,
    asgi_decode_url_encoded_static,
    assert_c_abi_layouts,
    encode_sse_record_string,
    evaluate_validators_raw,
    extension_id,
    format_cookie_string,
    negotiate_accept_headers,
    render_problem_string,
    render_validation_problem_string,
    validate_media_type,
)


struct _ExtrasSeg:
    pass


def _noop_middleware_installer(exts: AsgiExtensions) raises AsgiError -> Int:
    _ = exts
    return 1


def _test_routing_and_reverse_urls(
    mem: PreparedMemory, alloc: RegionAllocator
) raises:
    assert_equal(EXT_ASGI_ROUTE_MATCH, extension_id("asgi.route_match"))
    var table = AsgiRouteTable.create(mem, enable_asgi_fallback=False)
    assert_equal(table.count(), 0)

    # Route 10: /items/{id:u64}/tag/{slug:[a-z0-9-]+}
    var segs10: Array[CAsgiRouteSegment, 4] = [
        AsgiRouteSegment.literal("/items"),
        AsgiRouteSegment.capture("id", ASGI_ROUTE_SCALAR_U64),
        AsgiRouteSegment.segment("tag"),
        AsgiRouteSegment.capture(
            "slug", ASGI_ROUTE_SCALAR_STRING, "[a-z0-9-]+"
        ),
    ]
    table.add_route(
        UInt32(10),
        ASGI_METHOD_GET,
        Span(segs10),
        name="item.tag",
        allow_anonymous=True,
    )

    # Duplicate route_id must fail with AsgiErrorKind.config
    var dup_failed = False
    try:
        table.add_route(
            UInt32(10),
            ASGI_METHOD_GET,
            Span(segs10),
        )
    except err:
        assert_true(err.is_config())
        assert_equal(err.kind, AsgiErrorKind.config)
        dup_failed = True
    assert_true(dup_failed)

    # Route 11: /escape/{val}
    var segs11: Array[CAsgiRouteSegment, 2] = [
        AsgiRouteSegment.literal("/escape"),
        AsgiRouteSegment.capture("val", ASGI_ROUTE_SCALAR_STRING),
    ]
    table.add_method_route(UInt32(11), AsgiMethod.get, Span(segs11))

    # Route 12: /archive/{year:u64?}
    var segs12: Array[CAsgiRouteSegment, 2] = [
        AsgiRouteSegment.literal("/archive"),
        AsgiRouteSegment.optional_capture("year", ASGI_ROUTE_SCALAR_U64),
    ]
    table.add_route(UInt32(12), ASGI_METHOD_GET, Span(segs12))

    # Route 13: /page/{num:u64=1}
    var segs13: Array[CAsgiRouteSegment, 2] = [
        AsgiRouteSegment.literal("/page"),
        AsgiRouteSegment.default_capture("num", "1", ASGI_ROUTE_SCALAR_U64),
    ]
    table.add_route(UInt32(13), ASGI_METHOD_GET, Span(segs13))

    # Route 14: /files/{*rest}
    var segs14: Array[CAsgiRouteSegment, 2] = [
        AsgiRouteSegment.literal("/files"),
        AsgiRouteSegment.catch_all("rest"),
    ]
    table.add_route(UInt32(14), ASGI_METHOD_GET, Span(segs14))

    # Route 15: /uuid/{id:uuid}
    var segs15: Array[CAsgiRouteSegment, 2] = [
        AsgiRouteSegment.literal("/uuid"),
        AsgiRouteSegment.capture("id", ASGI_ROUTE_SCALAR_UUID),
    ]
    table.add_route(UInt32(15), ASGI_METHOD_GET, Span(segs15))

    assert_equal(table.count(), 6)

    # Reverse URL building + RFC 3986 percent-encoding + validation
    var p10: Array[CAsgiParamPair, 2] = [
        AsgiRouteParam.from_static("id", "42"),
        AsgiRouteParam.from_static("slug", "rust-mojo"),
    ]
    assert_equal(
        table.build_path_string(UInt32(10), Span(p10), alloc),
        "/items/42/tag/rust-mojo",
    )

    var p10_bad: Array[CAsgiParamPair, 2] = [
        AsgiRouteParam.from_static("id", "42"),
        AsgiRouteParam.from_static("slug", "INVALID_UPPER"),
    ]
    var regex_rejected = False
    try:
        _ = table.build_path_string(UInt32(10), Span(p10_bad), alloc)
    except:
        regex_rejected = True
    assert_true(regex_rejected)

    var p11: Array[CAsgiParamPair, 1] = [
        AsgiRouteParam.from_static("val", "hello world/a?b#c"),
    ]
    assert_equal(
        table.build_path_string(UInt32(11), Span(p11), alloc),
        "/escape/hello%20world%2Fa%3Fb%23c",
    )

    var empty_params = Span[mut=False, CAsgiParamPair, ImmUnsafeUntrackedOrigin]()
    assert_equal(
        table.build_path_string(UInt32(12), empty_params, alloc), "/archive"
    )
    var p12: Array[CAsgiParamPair, 1] = [
        AsgiRouteParam.from_static("year", "2026"),
    ]
    assert_equal(
        table.build_path_string(UInt32(12), Span(p12), alloc),
        "/archive/2026",
    )

    assert_equal(
        table.build_path_string(UInt32(13), empty_params, alloc), "/page/1"
    )
    var p13: Array[CAsgiParamPair, 1] = [
        AsgiRouteParam.from_static("num", "5"),
    ]
    assert_equal(
        table.build_path_string(UInt32(13), Span(p13), alloc),
        "/page/5",
    )

    var p14: Array[CAsgiParamPair, 1] = [
        AsgiRouteParam.from_static("rest", "docs/v1/my file.txt"),
    ]
    assert_equal(
        table.build_path_string(UInt32(14), Span(p14), alloc),
        "/files/docs/v1/my%20file.txt",
    )

    var p15: Array[CAsgiParamPair, 1] = [
        AsgiRouteParam.from_static(
            "id", "550e8400-e29b-41d4-a716-446655440000"
        ),
    ]
    assert_equal(
        table.build_path_string(UInt32(15), Span(p15), alloc),
        "/uuid/550e8400-e29b-41d4-a716-446655440000",
    )

    # Attaching snapshot to AsgiExtensions must succeed cleanly
    var exts = AsgiExtensions.create(mem)
    table.attach_to(exts)
    _ = exts^
    _ = table^


def _test_forms_and_url_encoded(alloc: RegionAllocator) raises:
    var policy = FormPolicy.bytes(4096, 16, 4, 256)
    var storage = policy.prepared_storage_bytes()
    assert_true(storage > 0)

    var zero_rejected = False
    try:
        _ = FormPolicy.bytes(4096, 0, 4, 256).prepared_storage_bytes()
    except err:
        assert_true(err.is_config())
        zero_rejected = True
    assert_true(zero_rejected)

    var form = asgi_decode_url_encoded_static(
        "a=hello+world&b=1%2B2&a=second", alloc
    )
    assert_equal(form.pair_count(), 3)
    assert_equal(form.count_for("a"), 2)
    assert_equal(form.count_for("b"), 1)
    if case .some(val_a) = form.find_first_string("a"):
        assert_equal(val_a, "hello world")
    else:
        raise Error("missing form key `a`")
    if case .some(val_b) = form.find_first_string("b"):
        assert_equal(val_b, "1+2")
    else:
        raise Error("missing form key `b`")
    _ = form^

    var semi_rejected = False
    try:
        var bad_form = asgi_decode_url_encoded_static(
            "a=1;b=2", alloc, reject_raw_semicolons=True
        )
        _ = bad_form^
    except:
        semi_rejected = True
    assert_true(semi_rejected)


def _test_validators_and_negotiation(alloc: RegionAllocator) raises:
    var vals = ResourceValidators.with_both('"v1"', Int64(1700000000))
    var empty_hdrs = Span[mut=False, CAsgiHeaderPair, ImmUnsafeUntrackedOrigin]()
    var ev = evaluate_validators_raw("GET", empty_hdrs, vals, alloc)
    assert_true(ev.outcome.is_proceed())
    assert_equal(ev.outcome, ConditionalOutcome.proceed)
    assert_true(ev.has_etag())
    assert_true(ev.has_last_modified())
    assert_equal(ev.etag_string(), '"v1"')
    var lm_text = ev.last_modified_string()
    assert_true(lm_text.byte_length() > 0)
    _ = ev^

    var inm: Array[CAsgiHeaderPair, 1] = [
        CAsgiHeaderPair(
            CAsgiSlice.from_static("if-none-match"),
            CAsgiSlice.from_static('W/"v1"'),
        ),
    ]
    var ev_inm = evaluate_validators_raw("GET", Span(inm), vals, alloc)
    assert_true(ev_inm.outcome.is_not_modified())
    assert_equal(ev_inm.outcome, ConditionalOutcome.not_modified)
    _ = ev_inm^

    var im: Array[CAsgiHeaderPair, 1] = [
        CAsgiHeaderPair(
            CAsgiSlice.from_static("if-match"),
            CAsgiSlice.from_static('"v2"'),
        ),
    ]
    var ev_im = evaluate_validators_raw("PUT", Span(im), vals, alloc)
    assert_true(ev_im.outcome.is_precondition_failed())
    assert_equal(ev_im.outcome, ConditionalOutcome.precondition_failed)
    _ = ev_im^

    var bad_etag_failed = False
    try:
        var ev_bad = evaluate_validators_raw(
            "GET", empty_hdrs, ResourceValidators.with_etag("unquoted"), alloc
        )
        _ = ev_bad^
    except:
        bad_etag_failed = True
    assert_true(bad_etag_failed)

    # Media type validation & RFC 9110 Accept / Accept-Language negotiation
    validate_media_type("text/html; charset=utf-8")
    var dup_param_failed = False
    try:
        validate_media_type("text/html; charset=utf-8; charset=ascii")
    except:
        dup_param_failed = True
    assert_true(dup_param_failed)

    var wild_failed = False
    try:
        validate_media_type("text/*")
    except:
        wild_failed = True
    assert_true(wild_failed)

    var offers: Array[CAsgiMediaOffer, 3] = [
        MediaOffer.from_static("text/html", "en"),
        MediaOffer.from_static("application/json"),
        MediaOffer.from_static("text/html", "fr-CA"),
    ]
    var offers_span = Span(offers)

    var h_json: Array[CAsgiHeaderPair, 1] = [
        CAsgiHeaderPair(
            CAsgiSlice.from_static("accept"),
            CAsgiSlice.from_static("text/html;q=0.4, application/json;q=0.9"),
        ),
    ]
    var sel_json = negotiate_accept_headers(Span(h_json), offers_span)
    if case .some(idx) = sel_json:
        assert_equal(idx, 1)
    else:
        raise Error("expected JSON match")

    var h_fr: Array[CAsgiHeaderPair, 2] = [
        CAsgiHeaderPair(
            CAsgiSlice.from_static("accept"),
            CAsgiSlice.from_static("text/html"),
        ),
        CAsgiHeaderPair(
            CAsgiSlice.from_static("accept-language"),
            CAsgiSlice.from_static("fr, en;q=0.2"),
        ),
    ]
    var sel_fr = negotiate_accept_headers(Span(h_fr), offers_span)
    if case .some(idx) = sel_fr:
        assert_equal(idx, 2)
    else:
        raise Error("expected French HTML match")

    var h_406: Array[CAsgiHeaderPair, 1] = [
        CAsgiHeaderPair(
            CAsgiSlice.from_static("accept"),
            CAsgiSlice.from_static("image/png, */*;q=0"),
        ),
    ]
    var sel_406 = negotiate_accept_headers(Span(h_406), offers_span)
    assert_true(not sel_406)


def _test_cookies_problems_sse_and_file_req(alloc: RegionAllocator) raises:
    var ck = (
        CookieSpec.create(
            "sid",
            "abc123",
            path="/",
            domain="example.com",
            secure=True,
            http_only=True,
            same_site=SameSite.lax,
        )
        .with_max_age(Int64(3600))
        .with_partitioned(True)
    )
    var ck_str = format_cookie_string(ck, alloc)
    assert_true("sid=abc123" in ck_str)
    assert_true("HttpOnly" in ck_str)
    assert_true("Secure" in ck_str)
    assert_true("SameSite=Lax" in ck_str)
    assert_true("Partitioned" in ck_str)
    assert_true("Path=/" in ck_str)
    assert_true("Domain=example.com" in ck_str)
    assert_true("Max-Age=3600" in ck_str)

    var del_str = format_cookie_string(CookieSpec.deletion("sid", "/"), alloc)
    assert_true("sid=" in del_str)
    assert_true("Max-Age=0" in del_str)

    assert_equal(String(PROBLEM_JSON_CONTENT_TYPE), "application/problem+json")
    var prob = (
        HttpProblem.create(
            UInt16(422),
            "https://example.test/problems/invalid",
            "Unprocessable Input",
        )
        .with_detail("quantity must be positive")
        .with_instance("/orders/99")
    )
    var pjson = render_problem_string(prob, alloc)
    assert_true('"status":422' in pjson)
    assert_true("Unprocessable Input" in pjson)
    assert_true("/orders/99" in pjson)

    var bad_prob_rejected = False
    try:
        _ = render_problem_string(
            HttpProblem.create(UInt16(200), "about:blank", "OK"), alloc
        )
    except:
        bad_prob_rejected = True
    assert_true(bad_prob_rejected)

    var entries: Array[CAsgiValidationErrorEntry, 2] = [
        ValidationErrorEntry.from_static("email", "invalid format"),
        ValidationErrorEntry.from_static("email", "must be lowercase"),
    ]
    var vjson = render_validation_problem_string(
        UInt16(400),
        "Validation Failed",
        Span(entries),
        alloc,
    )
    assert_true('"status":400' in vjson)
    assert_true('"email"' in vjson)
    assert_true("invalid format" in vjson)

    assert_equal(String(SSE_CONTENT_TYPE), "text/event-stream; charset=utf-8")
    var sse_policy = SsePolicy(512, 64)
    var sse_rec = (
        SseRecord.data_only("line1\r\nline2\nline3")
        .with_event("update")
        .with_id("evt-1")
        .with_retry_ms(UInt64(2500))
    )
    var framed = encode_sse_record_string(sse_rec, sse_policy, alloc)
    assert_equal(
        framed,
        (
            "event: update\nid: evt-1\nretry: 2500\ndata: line1\ndata:"
            " line2\ndata: line3\n\n"
        ),
    )

    var bad_sse_rejected = False
    try:
        _ = encode_sse_record_string(
            SseRecord.data_only("ok").with_event("bad\nevent"),
            sse_policy,
            alloc,
        )
    except:
        bad_sse_rejected = True
    assert_true(bad_sse_rejected)

    # Verify FileRangeRequest descriptor builder with validators
    var f_req = (
        FileRangeRequest[4]
        .create("/tmp/example.txt", "text/plain; charset=utf-8")
        .with_validators(ResourceValidators.with_etag('"f1"'))
    )
    assert_true(f_req.has_validators)


def _test_middleware_registry_and_enums(
    mem: PreparedMemory, alloc: RegionAllocator
) raises:
    # Verify native AsgiMethod enum round-trip
    if case .some(m) = AsgiMethod.from_bytes(StaticString("POST").as_bytes()):
        assert_equal(m, AsgiMethod.post)
        assert_equal(String(m), "POST")
    else:
        raise Error("expected AsgiMethod.post")

    # Deterministic stage ordering: web_security -> otel -> identity -> identity_endpoints
    var reg = AsgiServerMiddlewareRegistry.create(mem, enable_asgi_fallback=False)
    assert_false(reg.has_web_security())
    assert_false(reg.has_otel())
    assert_false(reg.has_identity())
    assert_false(reg.has_identity_endpoints())

    assert_equal(reg.add_web_security[Int](_noop_middleware_installer), 1)
    assert_true(reg.has_layer(AsgiMiddlewareLayer.web_security))
    assert_true(reg.has_stage(AsgiServerStage.before_routing_checked))
    assert_true(reg.has_stage(AsgiServerStage.after_response))

    # Duplicate web_security registration must fail with AsgiErrorKind.config
    var dup_web = False
    try:
        _ = reg.add_web_security[Int](_noop_middleware_installer)
    except err:
        assert_equal(err.kind, AsgiErrorKind.config)
        dup_web = True
    assert_true(dup_web)

    assert_equal(reg.add_otel[Int](_noop_middleware_installer), 1)
    assert_true(reg.has_otel())
    assert_true(reg.has_stage(AsgiServerStage.around_selection))
    assert_true(reg.has_stage(AsgiServerStage.on_exit))

    assert_equal(reg.add_identity[Int](_noop_middleware_installer), 1)
    assert_true(reg.has_identity())
    assert_true(reg.has_stage(AsgiServerStage.before_environment))

    # Out-of-order otel after identity must fail with AsgiErrorKind.config
    var reg_bad = AsgiServerMiddlewareRegistry.create(mem)
    assert_equal(reg_bad.add_identity[Int](_noop_middleware_installer), 1)
    var out_of_order = False
    try:
        _ = reg_bad.add_otel[Int](_noop_middleware_installer)
    except err:
        assert_equal(err.kind, AsgiErrorKind.config)
        out_of_order = True
    assert_true(out_of_order)
    _ = reg_bad^

    assert_equal(
        reg.add_identity_endpoints[Int](_noop_middleware_installer), 1
    )
    assert_true(reg.has_identity_endpoints())

    # Route registration + cloning route table for runtime reverse URL generation
    var segs: Array[CAsgiRouteSegment, 2] = [
        AsgiRouteSegment.literal("/users"),
        AsgiRouteSegment.capture("id", ASGI_ROUTE_SCALAR_U64),
    ]
    reg.add_method_route(
        UInt32(100), AsgiMethod.get, Span(segs), name="users.show"
    )
    assert_equal(reg.route_count(), 1)
    var maybe_rt = reg.route_table()
    if case .some(var rt) = maybe_rt^:
        var params: Array[CAsgiParamPair, 1] = [
            AsgiRouteParam.from_static("id", "7"),
        ]
        assert_equal(
            rt.build_path_string(UInt32(100), Span(params), alloc), "/users/7"
        )
        _ = rt^
    else:
        raise Error("expected cloned route table")

    var exts = reg^.into_extensions()
    _ = exts^


def main() raises:
    assert_c_abi_layouts()

    var plan = MemoryPlan(2 * 1024 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var reg = plan.partition(
        Partition[_ExtrasSeg](256, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    var mem = reg.select(RegionKey[_ExtrasSeg]()).try_clone()
    var alloc = RegionAllocator(mem)

    _test_routing_and_reverse_urls(mem, alloc)
    _test_forms_and_url_encoded(alloc)
    _test_validators_and_negotiation(alloc)
    _test_cookies_problems_sse_and_file_req(alloc)
    _test_middleware_registry_and_enums(mem, alloc)

    _ = alloc^
    assert_equal(mem.usage().active, 0)
    _ = sealed^
    print("PASS: test_asgi_http_extras")
