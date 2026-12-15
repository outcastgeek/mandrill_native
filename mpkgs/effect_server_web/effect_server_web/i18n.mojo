"""Reusable, effectful compile-time embedded JSON i18n bundle & locale negotiation.

Inspired by `outcastgeek.com`'s `library/i18n` (`Bundle`, `Translator`, `locales/*.json` embed)
and `LanguageMiddleware` (`?lang=` query -> `lang` cookie -> `Accept-Language` -> default):
- `native_build/i18n_locales.zig` validates and embeds `locales/*.json` into `.rodata` at compile time
  and emits compile-time checked `i18n_keys.mojo` (`i18n_key["..."]()`).
- `EmbeddedLocaleBundle[CountSym, EntrySym, JsonSym]` loads all embedded translations directly into
  `effect_server_web`'s BCP-47 `CatalogRuntime` (`load_into_catalog` / `load_catalog_effect`) with
  zero runtime JSON parsing, and optionally serves raw `GET` / `HEAD /i18n/<lang>.json` zero-copy
  from `.rodata` (`serve_json_effect`, supporting `ETag`, `If-None-Match` -> `304`, and `Cache-Control`).
- `resolve_request_locale` applies the canonical `?lang=` -> `lang` cookie -> `Accept-Language` ->
  default resolution chain and pins an immutable `PinnedCatalog` generation for the request.
"""

from std.collections.string import StringSpan
from std.ffi import c_size_t, external_call
from effect import Effect, EffectConstruction, MemoryError, PreparedMemory
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_BYTES_STATIC,
    AsgiBytes,
    AsgiError,
    AsgiScope,
    CAsgiSlice,
    HasAsgiRequest,
    HeaderBuf,
    asgi_send_http_complete,
)
from .errors import WEB_ERR_LOCALIZATION, WebError
from ._http_util import (
    cookie_header_value,
    etag_matches_str,
    query_param_value,
    rodata_str_span,
    span_eq_str,
)
from .localization import (
    CatalogLimits,
    CatalogRuntime,
    CultureId,
    CultureSet,
    MessageContract,
    PinnedCatalog,
    RawCatalogMessage,
    TemplateArg,
)


@fieldwise_init
struct I18nJsonPolicy(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Caller-explicit HTTP prefix and caching policy for embedded `/i18n/<lang>.json` serving (zero library defaults).
    """

    var url_prefix: StaticString
    var cache_control: StaticString

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct EmbeddedLocaleJson(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Zero-copy `.rodata` descriptor for one embedded `<lang>.json` translation file.
    """

    var data_addr: c_size_t
    var data_len: Int
    var etag_addr: c_size_t
    var etag_len: Int

    @staticmethod
    def audit_capture():
        pass

    def etag(self) -> StringSpan[ImmUntrackedOrigin]:
        return rodata_str_span(self.etag_addr, self.etag_len)

    def as_static_asgi_bytes(self) -> AsgiBytes:
        if self.data_len <= 0 or self.data_addr == c_size_t(0):
            return AsgiBytes.empty()
        return AsgiBytes(
            kind=ASGI_BYTES_STATIC,
            data=self.data_addr,
            length=self.data_len,
            handle=c_size_t(0),
        )


struct ResolvedLocale(Movable, UnsafeAuditedCapture):
    """Request-scoped resolved `PinnedCatalog` + canonical language code (`en-US`, `fr-CA`, ...).
    """

    var pinned: PinnedCatalog
    var lang: String
    var from_query: Bool

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var pinned: PinnedCatalog,
        var lang: String,
        from_query: Bool,
    ):
        self.pinned = pinned^
        self.lang = lang^
        self.from_query = from_query

    def translate(self, key: StringSpan) raises WebError -> String:
        """Look up a zero-argument translation key without allocating `List[TemplateArg]`.

        Returns `key` as a visible fallback only for missing-key localization misses;
        propagates `WEB_ERR_MEMORY` and `WEB_ERR_RESPONSE_LIMIT` cleanly.
        """
        try:
            return self.pinned.format_static(key)
        except err:
            if err.kind == WEB_ERR_LOCALIZATION:
                return String(key)
            raise err^

    def translate_with(
        self, key: StringSpan, args: List[TemplateArg]
    ) raises WebError -> String:
        """Look up and format a parameterized translation key, propagating non-localization errors.
        """
        try:
            return self.pinned.format(key, args)
        except err:
            if err.kind == WEB_ERR_LOCALIZATION:
                return String(key)
            raise err^

    def translate_arg1(
        self, key: StringSpan, arg_name: StaticString, arg_val: String
    ) raises WebError -> String:
        """Convenience 1-argument translation formatter."""
        var args = List[TemplateArg](capacity=1)
        args.append(TemplateArg(String(arg_name), arg_val.copy()))
        return self.translate_with(key, args)


def resolve_request_locale(
    scope: AsgiScope,
    catalog: CatalogRuntime,
    query_key: StaticString,
    cookie_key: StaticString,
) raises WebError -> ResolvedLocale:
    """Resolve request locale using explicit query key -> cookie key -> `Accept-Language` -> default.
    """
    var query_lang = query_param_value(
        StringSpan(unsafe_from_utf8=scope.query_bytes()), query_key
    )
    var candidate = query_lang.copy()
    var from_query = len(query_lang.as_bytes()) > 0
    if len(candidate.as_bytes()) == 0:
        var ck_opt = scope.find_header("cookie")
        if case .some(ck) = ck_opt:
            candidate = cookie_header_value(
                StringSpan(unsafe_from_utf8=ck.value_bytes()), cookie_key
            )
    if len(candidate.as_bytes()) == 0:
        var al_opt = scope.find_header("accept-language")
        if case .some(al) = al_opt:
            candidate = String(StringSpan(unsafe_from_utf8=al.value_bytes()))
    var pinned = catalog.pin_from_accept_language(StringSpan(candidate))
    var lang_tag = pinned.content_language_header()
    return ResolvedLocale(pinned^, lang_tag^, from_query)


struct EmbeddedLocaleBundle[
    CountSymbol: StaticString = "effect_web_i18n_count",
    EntrySymbol: StaticString = "effect_web_i18n_entry_at",
    JsonSymbol: StaticString = "effect_web_i18n_json_lookup",
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Effectful compile-time embedded `locales/*.json` catalog loader and `/i18n/<lang>.json` server.
    """

    var policy: I18nJsonPolicy

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, policy: I18nJsonPolicy):
        self.policy = policy

    def entry_count(self) -> Int:
        """Return total number of `(lang, key, template)` entries embedded in `.rodata`.
        """
        return Int(external_call[Self.CountSymbol, c_size_t]())

    def load_raw_messages(self) raises WebError -> List[RawCatalogMessage]:
        """Materialize all embedded `(lang, key, template)` entries for `CatalogRuntime`.
        """
        var total = self.entry_count()
        var out = List[RawCatalogMessage](capacity=total)
        for i in range(total):
            var lang_addr = c_size_t(0)
            var lang_len = c_size_t(0)
            var key_addr = c_size_t(0)
            var key_len = c_size_t(0)
            var tpl_addr = c_size_t(0)
            var tpl_len = c_size_t(0)
            var ok = external_call[Self.EntrySymbol, Int32](
                c_size_t(i),
                Pointer(to=lang_addr),
                Pointer(to=lang_len),
                Pointer(to=key_addr),
                Pointer(to=key_len),
                Pointer(to=tpl_addr),
                Pointer(to=tpl_len),
            )
            if ok != Int32(0):
                var cid = CultureId.parse(
                    rodata_str_span(lang_addr, Int(lang_len))
                )
                out.append(
                    RawCatalogMessage(
                        cid^,
                        String(rodata_str_span(key_addr, Int(key_len))),
                        String(rodata_str_span(tpl_addr, Int(tpl_len))),
                    )
                )
        return out^

    def load_into_catalog(
        self,
        control_memory: PreparedMemory,
        var cultures: CultureSet,
        limits: CatalogLimits,
        var contracts: List[MessageContract],
        retained_versions: Int,
        reload_waiters: Int,
    ) raises WebError -> CatalogRuntime:
        """Build a validated BCP-47 `CatalogRuntime` directly from embedded `locales/*.json`.
        """
        var msgs = self.load_raw_messages()
        return CatalogRuntime.create(
            control_memory,
            cultures^,
            limits,
            contracts^,
            msgs,
            retained_versions,
            reload_waiters,
        )

    def matches_scope(self, scope: AsgiScope) -> Bool:
        """Return True when the incoming HTTP request targets `/i18n/<lang>.json`.
        """
        if not scope.is_http():
            return False
        return scope.path_starts_with(self.policy.url_prefix)

    def lookup_json(self, lang: StringSpan) -> Optional[EmbeddedLocaleJson]:
        """Look up raw embedded `<lang>.json` bytes in `.rodata` (case-insensitive BCP-47 tag).
        """
        var raw = lang.as_bytes()
        if len(raw) == 0:
            return None
        var data_addr = c_size_t(0)
        var data_len = c_size_t(0)
        var etag_addr = c_size_t(0)
        var etag_len = c_size_t(0)
        var ok = external_call[Self.JsonSymbol, Int32](
            c_size_t(Int(raw.unsafe_ptr())),
            c_size_t(len(raw)),
            Pointer(to=data_addr),
            Pointer(to=data_len),
            Pointer(to=etag_addr),
            Pointer(to=etag_len),
        )
        if ok == Int32(0):
            return None
        return EmbeddedLocaleJson(
            data_addr=data_addr,
            data_len=Int(data_len),
            etag_addr=etag_addr,
            etag_len=Int(etag_len),
        )

    def serve_json_effect[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        map_err: def(AsgiError) thin -> E,
    ](
        self,
        c: EffectConstruction[E, R],
        scope: AsgiScope,
    ) -> Effect[
        NoneType, E, R
    ]:
        """Serve `GET` / `HEAD /i18n/<lang>.json` zero-copy from `.rodata` as `Effect[NoneType, E, R]`.
        """
        var is_get = scope.method_equals("GET")
        var is_head = scope.method_equals("HEAD")
        if not (is_get or is_head):
            var allow_hdrs = HeaderBuf[2]()
            _ = allow_hdrs.push_static["allow", "GET, HEAD"]()
            _ = allow_hdrs.push_static[
                "content-type", "text/plain; charset=utf-8"
            ]()
            return asgi_send_http_complete[E, R, 2](
                c,
                map_err,
                UInt16(405),
                allow_hdrs,
                AsgiBytes.from_static("method not allowed"),
            )

        var pb = scope.path_bytes()
        var prefix_len = len(self.policy.url_prefix.as_bytes())
        var suffix_len = 5  # ".json"
        if len(pb) <= prefix_len + suffix_len:
            return Self._not_found[E, R, map_err](c)
        var tail = StringSpan(
            unsafe_from_utf8=pb[len(pb) - suffix_len : len(pb)]
        )
        if not span_eq_str(tail, StringSpan(".json")):
            return Self._not_found[E, R, map_err](c)
        var lang_span = StringSpan(
            unsafe_from_utf8=pb[prefix_len : len(pb) - suffix_len]
        )
        var found_opt = self.lookup_json(lang_span)
        guard case .some(entry) = found_opt else:
            return Self._not_found[E, R, map_err](c)
        var etag_span = entry.etag()
        var etag_slice = CAsgiSlice(entry.etag_addr, c_size_t(entry.etag_len))
        var cc_slice = CAsgiSlice.from_static(self.policy.cache_control)
        var inm_opt = scope.find_header("if-none-match")
        if case .some(inm_hdr) = inm_opt:
            var inm_bytes = inm_hdr.value_bytes()
            if len(inm_bytes) > 0 and etag_matches_str(
                StringSpan(unsafe_from_utf8=inm_bytes), etag_span
            ):
                var not_mod = HeaderBuf[2]()
                _ = not_mod.push_raw(CAsgiSlice.from_static("etag"), etag_slice)
                _ = not_mod.push_raw(
                    CAsgiSlice.from_static("cache-control"), cc_slice
                )
                return asgi_send_http_complete[E, R, 2](
                    c, map_err, UInt16(304), not_mod, AsgiBytes.empty()
                )

        var ok_hdrs = HeaderBuf[3]()
        _ = ok_hdrs.push_static[
            "content-type", "application/json; charset=utf-8"
        ]()
        _ = ok_hdrs.push_raw(CAsgiSlice.from_static("etag"), etag_slice)
        _ = ok_hdrs.push_raw(CAsgiSlice.from_static("cache-control"), cc_slice)
        var body = (
            AsgiBytes.empty() if is_head else entry.as_static_asgi_bytes()
        )
        return asgi_send_http_complete[E, R, 3](
            c, map_err, UInt16(200), ok_hdrs, body^
        )

    @staticmethod
    def _not_found[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        map_err: def(AsgiError) thin -> E,
    ](c: EffectConstruction[E, R]) -> Effect[NoneType, E, R]:
        var miss = HeaderBuf[2]()
        _ = miss.push_static["content-type", "text/plain; charset=utf-8"]()
        _ = miss.push_static["cache-control", "no-store"]()
        return asgi_send_http_complete[E, R, 2](
            c,
            map_err,
            UInt16(404),
            miss,
            AsgiBytes.from_static("locale not found"),
        )
