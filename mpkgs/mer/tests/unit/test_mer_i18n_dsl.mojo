"""Phase H2-B unit & runtime tests for `@mpkgs/mer` compile-time i18n DSL (`I18nSchema`,
`MatchdictLocaleNegotiator`, `make_localizer_from_matchdict`, schema locale validation,
zero-copy `MerTranslator` HTML & attribute streaming, BCP-47 fallback DAG, Pyramid
`route_prefix_context["/{lang}"]` pregenerated reverse routing, SEO hreflang alternate
links, and exact 0-leak `PreparedMemory` teardown).
"""

from std.collections.string import StringSpan
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    MemoryLayout,
    PreparedMemory,
    RegionAllocationDemand,
    RegionAllocator,
    SynchronizedRefMemory,
)
from effect_html import (
    HtmlNode,
    aria_w,
    attr_w,
    data_w,
    div,
    h1,
    h2,
    head,
    input,
    measure_html,
    p,
    render_to_allocation,
)
from effect_server_web import (
    CatalogGeneration,
    CatalogLimits,
    CatalogRuntime,
    CultureId,
    CultureParentEdge,
    CultureSet,
    MessageContract,
    RawCatalogMessage,
    ascii_lower_eq,
)
from mer import (
    Configurator,
    DEFAULT_LOCALE_PARAM_KEY,
    GET,
    I18nSchema,
    MatchdictLocaleNegotiator,
    MerLocalizer,
    MerRequest,
    MerResponse,
    MerRoutes,
    arg,
    arg_int,
    arg_val,
    canonicalize_schema_locale,
    is_schema_locale,
    make_localizer_from_matchdict,
    make_localizer_from_matchdict_checked,
    make_translator,
    mer_locale,
    param,
    replace_leading_locale_segment,
    route_has_capture,
    validate_matchdict_locale,
)
from mer.testing import DummyTestEnv, MerDummyMemory


# ---------------------------------------------------------------------------
# Test I18n Schema & Pyramid Configuration Fixtures
# ---------------------------------------------------------------------------


struct TestI18nSchema(Copyable, I18nSchema, ImplicitlyCopyable, Movable):
    """Compile-time i18n schema covering 0-arg, 1-arg, 2-arg, and plural keys across 3 locales.
    """

    comptime LOCALE_COUNT: Int = 3

    @staticmethod
    def has_key(key: StaticString) -> Bool:
        if key == "home_title":
            return True
        if key == "pickup_heading":
            return True
        if key == "order_summary":
            return True
        if key == "order_one":
            return True
        if key == "order_other":
            return True
        if key == "search_placeholder":
            return True
        return False

    @staticmethod
    def arg_count(key: StaticString) -> Int:
        if key == "pickup_heading":
            return 1
        if key == "order_summary":
            return 2
        if key == "order_one":
            return 1
        if key == "order_other":
            return 1
        return 0

    @staticmethod
    def has_arg(key: StaticString, arg: StaticString) -> Bool:
        if key == "pickup_heading":
            return arg == "user"
        if key == "order_summary":
            return arg == "user" or arg == "count"
        if key == "order_one":
            return arg == "count"
        if key == "order_other":
            return arg == "count"
        _ = arg
        return False

    @staticmethod
    def locale_at(index: Int) -> StaticString:
        if index == 0:
            return StaticString("en-US")
        if index == 1:
            return StaticString("fr")
        if index == 2:
            return StaticString("fr-CA")
        return StaticString("")


comptime TEST_CFG = (
    Configurator()
    .include["locale"](mer_locale())
    .set_locale_negotiator[MatchdictLocaleNegotiator]()
    .add_route["health", "/health", GET]()
    .route_prefix_context["/{lang}"](
        Configurator()
        .add_route["home", "/", GET]()
        .add_route["menu", "/menu", GET]()
        .add_route["order_detail", "/orders/{id}", GET]()
    )
    .commit()
)

# Exact structural control slots reserved by one `CatalogRuntime.create(..., 2, 2)`:
# 1 `SynchronizedRefMemory` plan + 1 `SemaphoreMemory` queue + 1 `_CatalogMetadata` slot.
comptime _CATALOG_CTRL_SLOTS = 3
comptime _CATALOG_RETAINED_VERSIONS = 2
comptime _CATALOG_RELOAD_WAITERS = 2


# ---------------------------------------------------------------------------
# Internal Helpers (Prefixed with `_` for TestSuite Discovery)
# ---------------------------------------------------------------------------


def _header_eq(resp: MerResponse, name: StaticString, expected: String) -> Bool:
    var maybe = resp.header(name)
    if case .some(ref val) = maybe:
        return val == expected
    return False


def _make_i18n_memory(max_render_bytes: Int) raises -> MerDummyMemory:
    var ctrl_slot_bytes = SynchronizedRefMemory[
        CatalogGeneration
    ].storage_bytes(
        1,
        _CATALOG_RETAINED_VERSIONS,
        _CATALOG_RELOAD_WAITERS,
        CACHE_LINE_ALIGNMENT,
    )
    var pay_bytes = (
        max_render_bytes if max_render_bytes
        >= CACHE_LINE_ALIGNMENT else CACHE_LINE_ALIGNMENT
    )
    var pay_demand = RegionAllocationDemand.for_layout(
        MemoryLayout(pay_bytes, 1),
        CACHE_LINE_ALIGNMENT,
        CACHE_LINE_ALIGNMENT,
    )
    return MerDummyMemory(
        control_slots=_CATALOG_CTRL_SLOTS,
        control_slot_bytes=ctrl_slot_bytes,
        payload_slots=pay_demand.cells(),
        payload_slot_bytes=CACHE_LINE_ALIGNMENT,
    )


def _build_test_cultures() raises -> CultureSet:
    var id_en = CultureId.parse(StringSpan("en-US"))
    var id_fr = CultureId.parse(StringSpan("fr"))
    var id_fr_ca = CultureId.parse(StringSpan("fr-CA"))

    var supported = List[CultureId](capacity=3)
    supported.append(id_en.copy())
    supported.append(id_fr.copy())
    supported.append(id_fr_ca.copy())

    var parents = List[CultureParentEdge](capacity=2)
    parents.append(CultureParentEdge(id_fr_ca.copy(), id_fr.copy()))
    parents.append(CultureParentEdge(id_fr.copy(), id_en.copy()))

    return CultureSet(supported^, parents^, id_en^)


def _build_test_catalog(ctrl_mem: PreparedMemory) raises -> CatalogRuntime:
    var cset = _build_test_cultures()
    var id_en = CultureId.parse(StringSpan("en-US"))
    var id_fr = CultureId.parse(StringSpan("fr"))
    var id_fr_ca = CultureId.parse(StringSpan("fr-CA"))

    var contracts = List[MessageContract](capacity=6)
    contracts.append(MessageContract(String("home_title")))

    var pickup_args = List[String](capacity=1)
    pickup_args.append(String("user"))
    contracts.append(MessageContract(String("pickup_heading"), pickup_args^))

    var summary_args = List[String](capacity=2)
    summary_args.append(String("user"))
    summary_args.append(String("count"))
    contracts.append(MessageContract(String("order_summary"), summary_args^))

    var one_args = List[String](capacity=1)
    one_args.append(String("count"))
    contracts.append(MessageContract(String("order_one"), one_args^))

    var other_args = List[String](capacity=1)
    other_args.append(String("count"))
    contracts.append(MessageContract(String("order_other"), other_args^))

    contracts.append(MessageContract(String("search_placeholder")))

    # Messages exercise direct `fr-CA` hits, 1-hop `fr-CA -> fr` fallback, and
    # 2-hop `fr-CA -> fr -> en-US` fallback (omitting `order_summary` in `fr`/`fr-CA`).
    var msgs = List[RawCatalogMessage](capacity=12)
    msgs.append(
        RawCatalogMessage(
            id_en.copy(), String("home_title"), String("Mandrill Cafe")
        )
    )
    msgs.append(
        RawCatalogMessage(
            id_en.copy(), String("pickup_heading"), String("Pickup for {user}")
        )
    )
    msgs.append(
        RawCatalogMessage(
            id_en.copy(),
            String("order_summary"),
            String("{user} has {count} orders"),
        )
    )
    msgs.append(
        RawCatalogMessage(
            id_en.copy(), String("order_one"), String("{count} order")
        )
    )
    msgs.append(
        RawCatalogMessage(
            id_en.copy(), String("order_other"), String("{count} orders")
        )
    )
    msgs.append(
        RawCatalogMessage(
            id_en.copy(),
            String("search_placeholder"),
            String('Search menu & "drinks"'),
        )
    )

    msgs.append(
        RawCatalogMessage(
            id_fr.copy(), String("home_title"), String("Café Mandrill")
        )
    )
    msgs.append(
        RawCatalogMessage(
            id_fr.copy(),
            String("pickup_heading"),
            String("Commande pour {user}"),
        )
    )
    msgs.append(
        RawCatalogMessage(
            id_fr.copy(), String("order_one"), String("{count} commande")
        )
    )
    msgs.append(
        RawCatalogMessage(
            id_fr.copy(), String("order_other"), String("{count} commandes")
        )
    )

    msgs.append(
        RawCatalogMessage(
            id_fr_ca.copy(),
            String("home_title"),
            String("Café Mandrill Montréal"),
        )
    )
    msgs.append(
        RawCatalogMessage(
            id_fr_ca.copy(),
            String("search_placeholder"),
            String('Rechercher café & "thé"'),
        )
    )

    var max_tpl_bytes = 0
    for i in range(len(msgs)):
        var blen = msgs[i].text.byte_length()
        if blen > max_tpl_bytes:
            max_tpl_bytes = blen
    var limits = CatalogLimits.create(
        len(msgs), max_tpl_bytes, max_tpl_bytes * 4
    )
    return CatalogRuntime.create(
        ctrl_mem,
        cset^,
        limits,
        contracts^,
        msgs,
        _CATALOG_RETAINED_VERSIONS,
        _CATALOG_RELOAD_WAITERS,
    )


def _render_html[
    Node: HtmlNode
](
    node: Node,
    alloc: RegionAllocator,
    pay_mem: PreparedMemory,
    max_bytes: Int,
) raises -> String:
    var expected_len = measure_html(node, max_bytes)
    var rendered = render_to_allocation(node, alloc, max_bytes)
    assert_equal(len(rendered), expected_len)
    var text = String(StringSpan(unsafe_from_utf8=rendered.as_span()))
    _ = rendered^
    assert_equal(pay_mem.usage().active, 0)
    return text^


def _assert_zero_memory_leaks(mem: MerDummyMemory) raises:
    assert_equal(mem.control_memory().usage().active, 0)
    assert_equal(mem.control_memory().usage().active_payload, 0)
    assert_equal(mem.payload_memory().usage().active, 0)
    assert_equal(mem.payload_memory().usage().active_payload, 0)
    assert_equal(mem.assert_zero_leaks(), 0)


# ---------------------------------------------------------------------------
# 1. `MatchdictLocaleNegotiator` Precedence & Schema Locale Validation
# ---------------------------------------------------------------------------


def test_matchdict_negotiator_precedence_and_schema_validation() raises:
    assert_equal(String(DEFAULT_LOCALE_PARAM_KEY), "lang")

    var mem = _make_i18n_memory(CACHE_LINE_ALIGNMENT)
    var neg = MatchdictLocaleNegotiator.from_static["en-US"]()

    # Tier 1: `matchdict["lang"]` overrides `req.locale_name`, cookie, `Accept-Language`, and default.
    var req_match = MerRequest[DummyTestEnv].dummy(
        String("GET"),
        String("/fr-CA/menu"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    req_match.set_matchdict_entry(String("lang"), String("fr-CA"))
    req_match.locale_name = String("fr")
    req_match.set_dummy_header(String("Cookie"), String("lang=en-US"))
    req_match.set_dummy_header(
        String("Accept-Language"), String("en-US;q=1.0, fr;q=0.5")
    )
    assert_equal(neg.negotiate(req_match), "fr-CA")

    # Tier 2: `req.locale_name` overrides cookie, `Accept-Language`, and default.
    var req_loc = MerRequest[DummyTestEnv].dummy(
        String("GET"),
        String("/menu"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    req_loc.locale_name = String("fr")
    req_loc.set_dummy_header(String("Cookie"), String("lang=en-US"))
    req_loc.set_dummy_header(String("Accept-Language"), String("en-US"))
    assert_equal(neg.negotiate(req_loc), "fr")

    # Tier 3: `Cookie: lang=...` overrides `Accept-Language` and default.
    var req_cookie = MerRequest[DummyTestEnv].dummy(
        String("GET"),
        String("/menu"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    req_cookie.set_dummy_header(String("Cookie"), String("lang=fr-CA"))
    req_cookie.set_dummy_header(String("Accept-Language"), String("en-US"))
    assert_equal(neg.negotiate(req_cookie), "fr-CA")

    # Tier 4: `Accept-Language` overrides default.
    var req_al = MerRequest[DummyTestEnv].dummy(
        String("GET"),
        String("/menu"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    req_al.set_dummy_header(
        String("Accept-Language"), String("fr;q=0.9, en-US;q=0.5")
    )
    assert_equal(neg.negotiate(req_al), "fr")

    # Tier 5: explicit default when no locale signal is present.
    var req_default = MerRequest[DummyTestEnv].dummy(
        String("GET"),
        String("/menu"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    assert_equal(neg.negotiate(req_default), "en-US")

    # Catalog-backed & CultureSet-backed `MatchdictLocaleNegotiator` + `make_localizer_from_matchdict`.
    var catalog = _build_test_catalog(mem.control_memory())
    var neg_cultures = MatchdictLocaleNegotiator.with_cultures(
        _build_test_cultures()
    )
    var cult_picked = neg_cultures.negotiate(req_match)
    assert_true(ascii_lower_eq(cult_picked.as_bytes(), "fr-ca"))

    var neg_catalog = MatchdictLocaleNegotiator.with_catalog(
        catalog.try_clone(), String("en-US")
    )
    var cat_picked = neg_catalog.negotiate(req_match)
    assert_true(ascii_lower_eq(cat_picked.as_bytes(), "fr-ca"))

    var resolved = neg_catalog.resolve_locale(req_match, catalog)
    assert_true(ascii_lower_eq(resolved.lang.as_bytes(), "fr-ca"))
    assert_equal(
        resolved.translate(StringSpan("home_title")), "Café Mandrill Montréal"
    )
    _ = resolved^

    var loc_match = make_localizer_from_matchdict(
        req_match, catalog, default_locale=StaticString("en-US")
    )
    assert_true(loc_match.has_catalog())
    var tr_match = make_translator[TestI18nSchema, type_of(TEST_CFG)](loc_match)
    assert_equal(tr_match.lang(), "fr-CA")
    assert_equal(tr_match.str["home_title"](), "Café Mandrill Montréal")
    _ = tr_match
    _ = loc_match^

    var loc_checked = make_localizer_from_matchdict_checked(
        req_default, catalog, default_locale=StaticString("en-US")
    )
    assert_true(loc_checked.has_catalog())
    var tr_default = make_translator[TestI18nSchema](loc_checked)
    assert_equal(tr_default.lang(), "en-US")
    assert_equal(tr_default.str["home_title"](), "Mandrill Cafe")
    _ = tr_default
    _ = loc_checked^

    # `canonicalize_schema_locale`, `is_schema_locale`, and `validate_matchdict_locale`.
    var dyn_fr_ca = String("FR-ca")
    var canon_fr_ca = canonicalize_schema_locale[TestI18nSchema](
        StringSpan(dyn_fr_ca)
    )
    assert_true(Bool(canon_fr_ca))
    if case .some(ref tag) = canon_fr_ca:
        assert_true(tag == "fr-CA")

    var canon_en = canonicalize_schema_locale[TestI18nSchema]("en-us")
    assert_true(Bool(canon_en))
    if case .some(ref tag) = canon_en:
        assert_true(tag == "en-US")

    var canon_fr = canonicalize_schema_locale[TestI18nSchema]("FR")
    assert_true(Bool(canon_fr))
    if case .some(ref tag) = canon_fr:
        assert_true(tag == "fr")

    assert_false(Bool(canonicalize_schema_locale[TestI18nSchema]("bogus")))
    assert_false(Bool(canonicalize_schema_locale[TestI18nSchema]("")))

    assert_true(is_schema_locale[TestI18nSchema]("fr-ca"))
    assert_true(is_schema_locale[TestI18nSchema]("EN-US"))
    assert_true(is_schema_locale[TestI18nSchema]("fr"))
    assert_false(is_schema_locale[TestI18nSchema]("bogus"))
    assert_false(is_schema_locale[TestI18nSchema]("de-DE"))
    assert_false(is_schema_locale[TestI18nSchema](""))

    # Valid `matchdict["lang"]` validates and returns canonical casing.
    var req_valid_lang = MerRequest[DummyTestEnv].dummy(
        String("GET"),
        String("/fr-ca/menu"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    req_valid_lang.set_matchdict_entry(String("lang"), String("fr-ca"))
    var validated_opt = validate_matchdict_locale[TestI18nSchema](
        req_valid_lang
    )
    assert_true(Bool(validated_opt))
    if case .some(vtag) = validated_opt:
        assert_true(vtag == "fr-CA")
    _ = req_valid_lang^

    # Unknown `matchdict["lang"]` ("bogus") returns `None` cleanly (allowing handler to return 404).
    var req_bogus = MerRequest[DummyTestEnv].dummy(
        String("GET"),
        String("/bogus/menu"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    req_bogus.set_matchdict_entry(String("lang"), String("bogus"))
    var bogus_opt = validate_matchdict_locale[TestI18nSchema](req_bogus)
    assert_false(Bool(bogus_opt))
    _ = req_bogus^

    _ = req_match^
    _ = req_loc^
    _ = req_cookie^
    _ = req_al^
    _ = req_default^
    _ = neg_catalog^
    _ = neg_cultures^
    _ = neg^
    _ = catalog^
    _assert_zero_memory_leaks(mem)


# ---------------------------------------------------------------------------
# 2. Zero-Copy HTML Translation, Pluralization & Attribute Streaming
# ---------------------------------------------------------------------------


def test_zero_copy_html_translation_plural_and_attr_streaming() raises:
    var expected_input = String(
        '<input type="search"'
        ' placeholder="Rechercher café &amp; &quot;thé&quot;"'
        ' aria-label="Café Mandrill Montréal"'
        ' data-count-label="2 commandes">'
    )
    var expected_card = String(
        "<div>"
        "<h1>Café Mandrill Montréal</h1>"
        "<h2>Commande pour Alice &lt;admin&gt;</h2>"
        "<p>Bob has 3 orders</p>"
        "<p>1 commande</p>"
        "<p>5 commandes</p>"
        "</div>"
    )
    var max_render_bytes = (
        expected_card.byte_length() if expected_card.byte_length()
        >= expected_input.byte_length() else expected_input.byte_length()
    )

    var mem = _make_i18n_memory(max_render_bytes)
    var catalog = _build_test_catalog(mem.control_memory())
    var loc = MerLocalizer.from_catalog(catalog, String("fr-CA"))
    var tr = make_translator[TestI18nSchema, type_of(TEST_CFG)](loc)

    var user_xss = String("Alice <admin>")
    var card_node = div[
        h1[tr.t["home_title"]()],
        h2[tr.t["pickup_heading"](arg["user"](user_xss))],
        p[tr.t["order_summary"](arg["user"]("Bob"), arg_int["count"](3))],
        p[tr.plural["order_one", "order_other"](1)],
        p[tr.plural["order_one", "order_other"](5)],
    ]
    var rendered_card = _render_html(
        card_node,
        mem.payload_allocator(),
        mem.payload_memory(),
        max_render_bytes,
    )
    assert_equal(rendered_card, expected_card)

    # Verify `Writable` (`String(...)`), `tr.str[...]`, `StaticString`/`StringSpan` `arg`,
    # `arg_val`, and extra-argument `tr.plural`.
    assert_equal(String(tr.t["home_title"]()), "Café Mandrill Montréal")
    assert_equal(
        tr.str["pickup_heading"](arg["user"](user_xss)),
        "Commande pour Alice <admin>",
    )
    var count_val = Int(3)
    var bob_static = StaticString("Bob")
    var bob_span = StringSpan("Bob")
    assert_equal(
        tr.str["order_summary"](
            arg["user"](bob_static), arg_val["count"](count_val)
        ),
        "Bob has 3 orders",
    )
    assert_equal(
        tr.str["order_summary"](arg_int["count"](3), arg["user"](bob_span)),
        "Bob has 3 orders",
    )
    assert_equal(String(tr.plural["order_one", "order_other"](1)), "1 commande")
    assert_equal(
        String(tr.plural["order_one", "order_other"](5)), "5 commandes"
    )
    assert_equal(
        _render_html(
            p[
                tr.plural["order_summary", "order_summary"](
                    3, arg["user"]("Bob")
                )
            ],
            mem.payload_allocator(),
            mem.payload_memory(),
            max_render_bytes,
        ),
        "<p>Bob has 3 orders</p>",
    )

    # Zero-copy attribute streaming via `attr_w`, `aria_w`, and `data_w` (with escaping).
    var search_input = input(
        attr_w["placeholder"](tr.t["search_placeholder"]()),
        aria_w["label"](tr.t["home_title"]()),
        data_w["count-label"](tr.plural["order_one", "order_other"](2)),
        type="search",
    )
    var rendered_input = _render_html(
        search_input,
        mem.payload_allocator(),
        mem.payload_memory(),
        max_render_bytes,
    )
    assert_equal(rendered_input, expected_input)

    # Route-less `make_translator[TestI18nSchema](loc)` supports identical translation APIs.
    var tr_plain = make_translator[TestI18nSchema](loc)
    assert_equal(tr_plain.lang(), "fr-CA")
    assert_equal(
        _render_html(
            h1[tr_plain.t["home_title"]()],
            mem.payload_allocator(),
            mem.payload_memory(),
            max_render_bytes,
        ),
        "<h1>Café Mandrill Montréal</h1>",
    )

    _ = tr_plain
    _ = tr
    _ = loc^
    _ = catalog^
    _assert_zero_memory_leaks(mem)


# ---------------------------------------------------------------------------
# 3. BCP-47 Fallback DAG, Canonical Casing, `is_lang` & Response Headers
# ---------------------------------------------------------------------------


def test_bcp47_fallback_dag_lang_helpers_and_response_headers() raises:
    var mem = _make_i18n_memory(CACHE_LINE_ALIGNMENT)
    var catalog = _build_test_catalog(mem.control_memory())

    var loc_fr_ca = MerLocalizer.from_catalog(catalog, String("fr-ca"))
    var loc_fr = MerLocalizer.from_catalog(catalog, String("fr"))
    var loc_en = MerLocalizer.from_catalog(catalog, String("en-us"))
    var loc_fren = MerLocalizer.fallback(String("fren"))

    var tr_fr_ca = make_translator[TestI18nSchema, type_of(TEST_CFG)](loc_fr_ca)
    var tr_fr = make_translator[TestI18nSchema, type_of(TEST_CFG)](loc_fr)
    var tr_en = make_translator[TestI18nSchema, type_of(TEST_CFG)](loc_en)
    var tr_fren = make_translator[TestI18nSchema](loc_fren)

    # Canonical BCP-47 schema casing via `tr.lang()` and `tr.lang_static()`.
    assert_equal(tr_fr_ca.lang(), "fr-CA")
    assert_equal(tr_fr.lang(), "fr")
    assert_equal(tr_en.lang(), "en-US")

    var static_fr_ca = tr_fr_ca.lang_static()
    assert_true(Bool(static_fr_ca))
    if case .some(ref tag) = static_fr_ca:
        assert_true(tag == "fr-CA")

    # 3-level BCP-47 fallback DAG (`fr-CA -> fr -> en-US`).
    assert_equal(tr_fr_ca.str["home_title"](), "Café Mandrill Montréal")
    assert_equal(
        tr_fr_ca.str["pickup_heading"](arg["user"]("Ada")), "Commande pour Ada"
    )
    assert_equal(
        tr_fr_ca.str["order_summary"](arg["user"]("Ada"), arg_int["count"](2)),
        "Ada has 2 orders",
    )
    assert_equal(tr_fr.str["home_title"](), "Café Mandrill")
    assert_equal(
        tr_fr.str["order_summary"](arg["user"]("Ada"), arg_int["count"](2)),
        "Ada has 2 orders",
    )
    assert_equal(tr_en.str["home_title"](), "Mandrill Cafe")
    assert_equal(String(tr_en.plural["order_one", "order_other"](1)), "1 order")
    assert_equal(
        String(tr_en.plural["order_one", "order_other"](5)), "5 orders"
    )

    # Subtag-boundary `is_lang("fr")` matching.
    assert_true(tr_fr.is_lang("fr"))
    assert_true(tr_fr_ca.is_lang("fr"))
    assert_true(tr_fr_ca.is_lang("fr-CA"))
    assert_false(tr_en.is_lang("fr"))
    assert_false(tr_fren.is_lang("fr"))
    assert_false(tr_fr_ca.is_lang("fren"))
    assert_true(tr_en.is_lang("en"))

    # `tr.apply_headers(resp^)` attaches `content-language: fr-CA` and `vary: Accept-Language`.
    var base_resp = MerResponse.static_text(StaticString("ok"))
    var localized_resp = tr_fr_ca.apply_headers(base_resp^)
    assert_true(_header_eq(localized_resp, "content-language", String("fr-CA")))
    assert_true(_header_eq(localized_resp, "vary", String("Accept-Language")))
    _ = localized_resp^

    var vary_resp = MerResponse.static_text(StaticString("ok")).with_vary(
        String("Accept-Encoding")
    )
    var merged_resp = tr_fr_ca.apply_headers(vary_resp^)
    assert_true(_header_eq(merged_resp, "content-language", String("fr-CA")))
    assert_true(
        _header_eq(
            merged_resp, "vary", String("Accept-Encoding, Accept-Language")
        )
    )
    _ = merged_resp^

    _ = tr_fren
    _ = tr_en
    _ = tr_fr
    _ = tr_fr_ca
    _ = loc_fren^
    _ = loc_en^
    _ = loc_fr^
    _ = loc_fr_ca^
    _ = catalog^
    _assert_zero_memory_leaks(mem)


# ---------------------------------------------------------------------------
# 4. Pyramid `route_prefix_context["/{lang}"]` Pregenerated Reverse Routing
# ---------------------------------------------------------------------------


def test_route_prefix_context_pregenerated_reverse_routing() raises:
    comptime assert route_has_capture[type_of(TEST_CFG), "home", "lang"]()
    comptime assert route_has_capture[type_of(TEST_CFG), "menu", "lang"]()
    comptime assert route_has_capture[
        type_of(TEST_CFG), "order_detail", "lang"
    ]()
    comptime assert route_has_capture[type_of(TEST_CFG), "order_detail", "id"]()
    comptime assert not route_has_capture[type_of(TEST_CFG), "health", "lang"]()

    assert_true(route_has_capture[type_of(TEST_CFG), "menu", "lang"]())
    assert_false(route_has_capture[type_of(TEST_CFG), "health", "lang"]())

    var mem = _make_i18n_memory(CACHE_LINE_ALIGNMENT)
    var catalog = _build_test_catalog(mem.control_memory())
    var loc = MerLocalizer.from_catalog(catalog, String("fr-CA"))
    var tr = make_translator[TestI18nSchema, type_of(TEST_CFG)](loc)

    # Automatic `{lang}` pregeneration for `route_prefix_context["/{lang}"]` routes,
    # explicit override, `path_for`, unprefixed `/health`, and locale switching.
    assert_equal(tr.path["home"](), "/fr-CA")
    assert_equal(tr.path["menu"](), "/fr-CA/menu")
    assert_equal(tr.path["order_detail"](param["id"](42)), "/fr-CA/orders/42")
    assert_equal(tr.path["menu"](param["lang"]("en-US")), "/en-US/menu")
    assert_equal(tr.path_for["menu"]("en-US"), "/en-US/menu")
    assert_equal(tr.path["health"](), "/health")
    assert_equal(tr.switch_locale("/fr-CA/menu", "en-US"), "/en-US/menu")

    assert_equal(
        replace_leading_locale_segment("/fr-CA/menu", "en-US"), "/en-US/menu"
    )
    assert_equal(replace_leading_locale_segment("/fr-CA", "fr"), "/fr")
    assert_equal(
        replace_leading_locale_segment("/fr-CA/orders/42", "en-US"),
        "/en-US/orders/42",
    )

    # `MerRoutes[type_of(TEST_CFG)]().bind(req).see_other_route["menu"]()` auto-preserves `req.locale_name`.
    var req = MerRequest[DummyTestEnv].dummy(
        String("POST"),
        String("/fr-CA/orders"),
        mem.control_memory(),
        mem.payload_allocator(),
        scheme=String("https"),
        host=String("cafe.example"),
    )
    req.locale_name = String("fr-CA")
    var bound = MerRoutes[type_of(TEST_CFG)]().bind(req)
    var redir = bound.see_other_route["menu"]()
    assert_equal(redir.status_code, UInt16(303))
    assert_true(_header_eq(redir, "location", String("/fr-CA/menu")))
    _ = redir^

    _ = bound
    _ = req^
    _ = tr
    _ = loc^
    _ = catalog^
    _assert_zero_memory_leaks(mem)


# ---------------------------------------------------------------------------
# 5. Typed `SeoLocaleLinksNode` (`canonical` + `hreflang` Alternates + `x-default`)
# ---------------------------------------------------------------------------


def test_seo_alternate_links_html_node() raises:
    var expected_hreflang_first = String(
        '<link rel="canonical" href="https://cafe.example/fr-CA/menu">'
        '<link rel="alternate" hreflang="en-US"'
        ' href="https://cafe.example/en-US/menu">'
        '<link rel="alternate" hreflang="fr"'
        ' href="https://cafe.example/fr/menu">'
        '<link rel="alternate" hreflang="fr-CA"'
        ' href="https://cafe.example/fr-CA/menu">'
        '<link rel="alternate" hreflang="x-default"'
        ' href="https://cafe.example/en-US/menu">'
    )
    var expected_href_first = String(
        '<link rel="canonical" href="https://cafe.example/fr-CA/menu">'
        '<link rel="alternate" href="https://cafe.example/en-US/menu"'
        ' hreflang="en-US">'
        '<link rel="alternate" href="https://cafe.example/fr/menu"'
        ' hreflang="fr">'
        '<link rel="alternate" href="https://cafe.example/fr-CA/menu"'
        ' hreflang="fr-CA">'
        '<link rel="alternate" href="https://cafe.example/en-US/menu"'
        ' hreflang="x-default">'
    )
    var expected_head_a = String(
        "<head>"
        '<link rel="canonical" href="https://cafe.example/fr-CA/menu">'
        '<link rel="alternate" hreflang="en-US"'
        ' href="https://cafe.example/en-US/menu">'
        '<link rel="alternate" hreflang="fr"'
        ' href="https://cafe.example/fr/menu">'
        '<link rel="alternate" hreflang="fr-CA"'
        ' href="https://cafe.example/fr-CA/menu">'
        '<link rel="alternate" hreflang="x-default"'
        ' href="https://cafe.example/en-US/menu">'
        "</head>"
    )
    var expected_head_b = String(
        "<head>"
        '<link rel="canonical" href="https://cafe.example/fr-CA/menu">'
        '<link rel="alternate" href="https://cafe.example/en-US/menu"'
        ' hreflang="en-US">'
        '<link rel="alternate" href="https://cafe.example/fr/menu"'
        ' hreflang="fr">'
        '<link rel="alternate" href="https://cafe.example/fr-CA/menu"'
        ' hreflang="fr-CA">'
        '<link rel="alternate" href="https://cafe.example/en-US/menu"'
        ' hreflang="x-default">'
        "</head>"
    )
    var max_render_bytes = expected_head_a.byte_length()

    var mem = _make_i18n_memory(max_render_bytes)
    var catalog = _build_test_catalog(mem.control_memory())
    var loc = MerLocalizer.from_catalog(catalog, String("fr-CA"))
    var tr = make_translator[TestI18nSchema, type_of(TEST_CFG)](loc)

    var seo_html = _render_html(
        tr.seo_alternate_links("https://cafe.example", "/fr-CA/menu", "en-US"),
        mem.payload_allocator(),
        mem.payload_memory(),
        max_render_bytes,
    )
    assert_true(
        seo_html == expected_hreflang_first or seo_html == expected_href_first
    )

    var head_html = _render_html(
        head[
            tr.seo_alternate_links(
                "https://cafe.example", "/fr-CA/menu", "en-US"
            )
        ],
        mem.payload_allocator(),
        mem.payload_memory(),
        max_render_bytes,
    )
    assert_true(head_html == expected_head_a or head_html == expected_head_b)

    _ = tr
    _ = loc^
    _ = catalog^
    _assert_zero_memory_leaks(mem)


# ---------------------------------------------------------------------------
# 6. Explicit `PreparedMemory` Active-Slot Accounting & Exact Zero-Leak Teardown
# ---------------------------------------------------------------------------


def test_prepared_memory_zero_leak_teardown() raises:
    var expected_msg = String("<h1>Café Mandrill Montréal</h1>")
    var mem = _make_i18n_memory(expected_msg.byte_length())

    # Before constructing catalog: 0 active control & payload slots.
    assert_equal(mem.control_memory().usage().active, 0)
    assert_equal(mem.payload_memory().usage().active, 0)

    var catalog = _build_test_catalog(mem.control_memory())
    assert_equal(mem.control_memory().usage().active, _CATALOG_CTRL_SLOTS)

    var req = MerRequest[DummyTestEnv].dummy(
        String("GET"),
        String("/fr-CA/menu"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    req.set_matchdict_entry(String("lang"), String("fr-CA"))

    var loc = make_localizer_from_matchdict(
        req, catalog, default_locale=StaticString("en-US")
    )
    var tr = make_translator[TestI18nSchema, type_of(TEST_CFG)](loc)
    var rendered = _render_html(
        h1[tr.t["home_title"]()],
        mem.payload_allocator(),
        mem.payload_memory(),
        expected_msg.byte_length(),
    )
    assert_equal(rendered, expected_msg)

    # Tear down translator -> localizer -> request -> catalog and assert 0 leaked regional bytes.
    _ = tr
    _ = loc^
    _ = req^
    _ = catalog^
    _assert_zero_memory_leaks(mem)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
