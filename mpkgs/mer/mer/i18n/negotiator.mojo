"""Pyramid-style locale negotiation (`LocaleNegotiator`, `DefaultLocaleNegotiator`,
`MatchdictLocaleNegotiator`, `FixedLocaleNegotiator`, and `negotiate_request_locale`)
for `@mpkgs/mer`.

Delegates 100% of request locale resolution, RFC 9110 `Accept-Language` quality-factor
matching, cookie/query override extraction, and RFC 5646 / BCP 47 tag validation directly to
`effect_server_web` (`resolve_request_locale`, `LocalePreferences`, `query_param_value`,
`cookie_header_value`, `is_valid_bcp47_tag`, `is_valid_bcp47_bytes`).
"""

from std.collections.string import StringSpan
from effect import HasMemory, MemoryError
from effect.core.capture import UnsafeAuditedCapture
from effect_server_web import (
    CatalogRuntime,
    CultureSet,
    I18nJsonPolicy,
    LocalePreferences,
    ResolvedLocale,
    ascii_lower_byte,
    cookie_header_value,
    is_valid_bcp47_bytes,
    is_valid_bcp47_tag,
    query_param_value,
    resolve_request_locale,
)
from ..http import MerError, MerRequest


# ---------------------------------------------------------------------------
# Authoritative Query & Cookie Override Keys Matching `effect_server_web.i18n`
# ---------------------------------------------------------------------------

comptime DEFAULT_LOCALE_PARAM_KEY: StaticString = StaticString("lang")
comptime DEFAULT_LOCALE_QUERY_KEY: StaticString = StaticString("lang")
comptime DEFAULT_LOCALE_COOKIE_KEY: StaticString = StaticString("lang")


# ---------------------------------------------------------------------------
# Internal Candidate Extraction & Standalone BCP-47 Accept-Language Parser
# ---------------------------------------------------------------------------


def _is_ascii_digit(c: UInt8) -> Bool:
    return c >= UInt8(48) and c <= UInt8(57)


def _parse_q_millis(raw: Span[mut=False, UInt8, _]) -> Int:
    """Parse RFC 9110 `qvalue` into `[0..1000]` milli-units; returns `-1` if malformed.
    """
    var n = len(raw)
    var s = 0
    var e = n
    while s < e and (raw[s] == UInt8(32) or raw[s] == UInt8(9)):
        s += 1
    while e > s and (raw[e - 1] == UInt8(32) or raw[e - 1] == UInt8(9)):
        e -= 1
    var l = e - s
    if l == 0:
        return -1
    if raw[s] == UInt8(ord("1")):
        if l == 1:
            return 1000
        if raw[s + 1] != UInt8(ord(".")):
            return -1
        for i in range(s + 2, e):
            if raw[i] != UInt8(ord("0")):
                return -1
        return 1000
    if raw[s] == UInt8(ord("0")):
        if l == 1:
            return 0
        if raw[s + 1] != UInt8(ord(".")):
            return -1
        var frac = 0
        var mult = 100
        var digits = 0
        for i in range(s + 2, e):
            if not _is_ascii_digit(raw[i]) or digits >= 3:
                return -1
            frac += Int(raw[i] - UInt8(48)) * mult
            mult = mult // 10
            digits += 1
        return frac
    return -1


def _select_best_bcp47_from_accept_language(
    header_val: String,
) -> Optional[String]:
    """Select the highest quality-factor valid BCP 47 tag from an `Accept-Language` header.
    """
    var b = header_val.as_bytes()
    var n = len(b)
    if n == 0:
        return None

    var best_q = 0
    var best_tag = String("")
    var found = False
    var pos = 0

    while pos < n:
        var item_start = pos
        while pos < n and b[pos] != UInt8(ord(",")):
            pos += 1
        var item_end = pos
        if pos < n and b[pos] == UInt8(ord(",")):
            pos += 1

        var semi = item_start
        while semi < item_end and b[semi] != UInt8(ord(";")):
            semi += 1

        var tag_s = item_start
        var tag_e = semi
        while tag_s < tag_e and (b[tag_s] == UInt8(32) or b[tag_s] == UInt8(9)):
            tag_s += 1
        while tag_e > tag_s and (
            b[tag_e - 1] == UInt8(32) or b[tag_e - 1] == UInt8(9)
        ):
            tag_e -= 1
        if tag_e <= tag_s:
            continue

        var q_millis = 1000
        if semi < item_end:
            var ps = semi + 1
            while ps < item_end and (b[ps] == UInt8(32) or b[ps] == UInt8(9)):
                ps += 1
            if (
                ps + 2 <= item_end
                and ascii_lower_byte(b[ps]) == UInt8(ord("q"))
                and b[ps + 1] == UInt8(ord("="))
            ):
                var q_end = ps + 2
                while q_end < item_end and b[q_end] != UInt8(ord(";")):
                    q_end += 1
                q_millis = _parse_q_millis(b[ps + 2 : q_end])
                if q_millis <= 0:
                    continue

        var tag_bytes = b[tag_s:tag_e]
        if len(tag_bytes) == 1 and tag_bytes[0] == UInt8(ord("*")):
            continue
        if is_valid_bcp47_bytes(tag_bytes) and q_millis > best_q:
            best_q = q_millis
            best_tag = String(StringSpan(unsafe_from_utf8=tag_bytes))
            found = True

    if found:
        return best_tag^
    return None


def _extract_request_locale_candidate[
    R: HasMemory & Deinitable
](
    req: MerRequest[R], query_key: StaticString, cookie_key: StaticString
) -> Tuple[String, Bool]:
    """Extract locale candidate in canonical `effect_server_web` order:
    `?query_key=` -> `cookie_key` cookie -> `Accept-Language` header.
    """
    if len(query_key.as_bytes()) > 0:
        var qs = req.query_string()
        if qs.byte_length() > 0:
            var q_val = query_param_value(StringSpan(qs), query_key)
            if q_val.byte_length() > 0:
                return (q_val^, True)
    if len(cookie_key.as_bytes()) > 0:
        var ck_opt = req.header("cookie")
        if case .some(ref ck) = ck_opt:
            if ck.byte_length() > 0:
                var c_val = cookie_header_value(StringSpan(ck), cookie_key)
                if c_val.byte_length() > 0:
                    return (c_val^, False)
    var al_opt = req.header("accept-language")
    if case .some(ref al) = al_opt:
        if al.byte_length() > 0:
            return (al.copy(), False)
    return (String(""), False)


def _has_live_locale_signal[
    R: HasMemory & Deinitable
](
    req: MerRequest[R], query_key: StaticString, cookie_key: StaticString
) -> Bool:
    var candidate, from_query = _extract_request_locale_candidate(
        req, query_key, cookie_key
    )
    _ = from_query
    return candidate.byte_length() > 0


# ---------------------------------------------------------------------------
# 1. Request-Level Catalog Resolution (`negotiate_request_locale`)
# ---------------------------------------------------------------------------


def negotiate_request_locale[
    R: HasMemory & Deinitable
](
    req: MerRequest[R],
    catalog: CatalogRuntime,
    query_key: StaticString = DEFAULT_LOCALE_QUERY_KEY,
    cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
    default_locale: StaticString = StaticString(""),
) raises MerError[NoneType] -> ResolvedLocale:
    """Resolve and pin a request-scoped `ResolvedLocale` from `catalog`.

    Inspects `req.matchdict(DEFAULT_LOCALE_PARAM_KEY)` first when it matches a supported
    culture in `catalog` (`catalog.contains_culture_tag`), then falls back to
    `effect_server_web.resolve_request_locale` (`?query_key=` -> `cookie_key` cookie ->
    `Accept-Language` -> `default_locale` / catalog fallback).
    """
    var md_opt = req.matchdict(DEFAULT_LOCALE_PARAM_KEY)
    if case .some(ref md_lang) = md_opt:
        if md_lang.byte_length() > 0 and catalog.contains_culture_tag(
            StringSpan(md_lang)
        ):
            try:
                var pinned = catalog.pin_from_accept_language(
                    StringSpan(md_lang)
                )
                var lang_tag = pinned.content_language_header()
                return ResolvedLocale(pinned^, lang_tag^, False)
            except web_err:
                raise MerError[NoneType].from_web(web_err)

    if case .some(sc) = req.scope():
        if len(default_locale.as_bytes()) == 0 or _has_live_locale_signal(
            req, query_key, cookie_key
        ):
            try:
                return resolve_request_locale(
                    sc, catalog, query_key, cookie_key
                )
            except web_err:
                raise MerError[NoneType].from_web(web_err)
        try:
            var pinned = catalog.pin_from_accept_language(
                StringSpan(default_locale)
            )
            var lang_tag = pinned.content_language_header()
            return ResolvedLocale(pinned^, lang_tag^, False)
        except web_err:
            raise MerError[NoneType].from_web(web_err)

    var candidate, from_query = _extract_request_locale_candidate(
        req, query_key, cookie_key
    )
    if candidate.byte_length() == 0 and len(default_locale.as_bytes()) > 0:
        candidate = String(default_locale)
    try:
        var pinned = catalog.pin_from_accept_language(StringSpan(candidate))
        var lang_tag = pinned.content_language_header()
        return ResolvedLocale(pinned^, lang_tag^, from_query)
    except web_err:
        raise MerError[NoneType].from_web(web_err)


# ---------------------------------------------------------------------------
# 2. `LocaleNegotiator` Trait
# ---------------------------------------------------------------------------


trait LocaleNegotiator:
    """Pyramid-style locale negotiator selecting the canonical BCP 47 locale tag for a request.
    """

    def negotiate[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R]) -> String:
        ...


# ---------------------------------------------------------------------------
# 3. `DefaultLocaleNegotiator` (Over `effect_server_web.resolve_request_locale`)
# ---------------------------------------------------------------------------


struct DefaultLocaleNegotiator(LocaleNegotiator, Movable, UnsafeAuditedCapture):
    """Default RFC 9110 + BCP 47 locale negotiator delegating directly to
    `effect_server_web.resolve_request_locale` and `LocalePreferences`.

    Resolution precedence:
    1. Explicit `query_key` query parameter (e.g. `?lang=fr-CA`)
    2. Explicit `cookie_key` request cookie (e.g. `Cookie: lang=fr-CA`)
    3. RFC 9110 `Accept-Language` header (`q`-factor weighted)
    4. Consumer's explicit `default_locale` fallback (validated via `is_valid_bcp47_tag`).
    """

    var default_locale: String
    var query_key: StaticString
    var cookie_key: StaticString
    var _cultures: Optional[CultureSet]
    var _catalog: Optional[CatalogRuntime]
    var _json_policy: Optional[I18nJsonPolicy]

    @staticmethod
    @inline(.always)
    def audit_capture():
        CultureSet.audit_capture()
        CatalogRuntime.audit_capture()
        I18nJsonPolicy.audit_capture()

    def __init__(
        out self,
        default_locale: String,
        query_key: StaticString = DEFAULT_LOCALE_QUERY_KEY,
        cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
        var cultures: Optional[CultureSet] = None,
        var catalog: Optional[CatalogRuntime] = None,
        json_policy: Optional[I18nJsonPolicy] = None,
    ):
        self.default_locale = default_locale.copy()
        self.query_key = query_key
        self.cookie_key = cookie_key
        self._cultures = cultures^
        self._catalog = catalog^
        var pol_copy: Optional[I18nJsonPolicy] = None
        if case .some(pol) = json_policy:
            pol_copy = pol
        self._json_policy = pol_copy^

    @staticmethod
    def create(
        default_locale: String,
        query_key: StaticString = DEFAULT_LOCALE_QUERY_KEY,
        cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
        json_policy: Optional[I18nJsonPolicy] = None,
    ) raises MerError[NoneType] -> Self:
        """Construct a validated `DefaultLocaleNegotiator`, rejecting malformed BCP 47 `default_locale`.
        """
        if not is_valid_bcp47_bytes(default_locale.as_bytes()):
            raise MerError[NoneType].config(
                String(
                    "DefaultLocaleNegotiator default_locale must be a valid"
                    " RFC 5646 / BCP 47 tag"
                )
            )
        return Self(
            default_locale,
            query_key=query_key,
            cookie_key=cookie_key,
            json_policy=json_policy,
        )

    @staticmethod
    def from_static[
        DefaultTag: StaticString
    ](
        query_key: StaticString = DEFAULT_LOCALE_QUERY_KEY,
        cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
        json_policy: Optional[I18nJsonPolicy] = None,
    ) -> Self:
        """Construct a compile-time BCP 47 validated `DefaultLocaleNegotiator` (`is_valid_bcp47_tag`).
        """
        comptime assert is_valid_bcp47_tag(DefaultTag), (
            "DefaultLocaleNegotiator default_locale must be a valid RFC 5646 /"
            " BCP 47 tag"
        )
        return Self(
            String(DefaultTag),
            query_key=query_key,
            cookie_key=cookie_key,
            json_policy=json_policy,
        )

    @staticmethod
    def with_cultures(
        var cultures: CultureSet,
        query_key: StaticString = DEFAULT_LOCALE_QUERY_KEY,
        cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
        json_policy: Optional[I18nJsonPolicy] = None,
    ) -> Self:
        """Construct a `DefaultLocaleNegotiator` backed by a validated `effect_server_web.CultureSet`.
        """
        var fallback = cultures.fallback().as_str()
        return Self(
            fallback,
            query_key=query_key,
            cookie_key=cookie_key,
            cultures=cultures^,
            json_policy=json_policy,
        )

    @staticmethod
    def with_catalog(
        var catalog: CatalogRuntime,
        default_locale: String,
        query_key: StaticString = DEFAULT_LOCALE_QUERY_KEY,
        cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
        json_policy: Optional[I18nJsonPolicy] = None,
    ) -> Self:
        """Construct a `DefaultLocaleNegotiator` backed directly by a hot-reloadable `CatalogRuntime`.
        """
        return Self(
            default_locale,
            query_key=query_key,
            cookie_key=cookie_key,
            catalog=catalog^,
            json_policy=json_policy,
        )

    def try_clone(self) raises MemoryError -> Self:
        var cloned_cultures: Optional[CultureSet] = None
        if case .some(ref cs) = self._cultures:
            cloned_cultures = cs.copy()
        var cloned_catalog: Optional[CatalogRuntime] = None
        if case .some(ref cat) = self._catalog:
            cloned_catalog = cat.try_clone()
        var cloned_policy: Optional[I18nJsonPolicy] = None
        if case .some(pol) = self._json_policy:
            cloned_policy = pol
        return Self(
            self.default_locale,
            query_key=self.query_key,
            cookie_key=self.cookie_key,
            cultures=cloned_cultures^,
            catalog=cloned_catalog^,
            json_policy=cloned_policy,
        )

    def json_policy(self) -> Optional[I18nJsonPolicy]:
        if case .some(pol) = self._json_policy:
            return pol
        return None

    def resolve_locale[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], catalog: CatalogRuntime) raises MerError[
        NoneType
    ] -> ResolvedLocale:
        """Resolve and pin a `ResolvedLocale` against `catalog` via `effect_server_web.resolve_request_locale`.
        """
        if case .some(sc) = req.scope():
            if (
                self.default_locale.byte_length() == 0
                or _has_live_locale_signal(req, self.query_key, self.cookie_key)
            ):
                try:
                    return resolve_request_locale(
                        sc, catalog, self.query_key, self.cookie_key
                    )
                except web_err:
                    raise MerError[NoneType].from_web(web_err)
            try:
                var pinned = catalog.pin_from_accept_language(
                    StringSpan(self.default_locale)
                )
                var lang_tag = pinned.content_language_header()
                return ResolvedLocale(pinned^, lang_tag^, False)
            except web_err:
                raise MerError[NoneType].from_web(web_err)

        var candidate, from_query = _extract_request_locale_candidate(
            req, self.query_key, self.cookie_key
        )
        if candidate.byte_length() == 0:
            candidate = self.default_locale.copy()
        try:
            var pinned = catalog.pin_from_accept_language(StringSpan(candidate))
            var lang_tag = pinned.content_language_header()
            return ResolvedLocale(pinned^, lang_tag^, from_query)
        except web_err:
            raise MerError[NoneType].from_web(web_err)

    def negotiate[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R]) -> String:
        """Negotiate the canonical BCP 47 locale tag for `req` with fallback to `self.default_locale`.
        """
        if case .some(ref cat) = self._catalog:
            try:
                var resolved = self.resolve_locale(req, cat)
                return resolved.lang.copy()
            except:
                return self.default_locale.copy()

        if case .some(ref cultures) = self._cultures:
            var candidate, from_query = _extract_request_locale_candidate(
                req, self.query_key, self.cookie_key
            )
            _ = from_query
            var matched = LocalePreferences.negotiate(
                StringSpan(candidate), cultures
            )
            return matched.as_str()

        # Standalone BCP 47 negotiation when no `CatalogRuntime` / `CultureSet` is bound.
        if len(self.query_key.as_bytes()) > 0:
            var qs = req.query_string()
            if qs.byte_length() > 0:
                var q_val = query_param_value(StringSpan(qs), self.query_key)
                if q_val.byte_length() > 0 and is_valid_bcp47_bytes(
                    q_val.as_bytes()
                ):
                    return q_val^

        if len(self.cookie_key.as_bytes()) > 0:
            var ck_opt = req.header("cookie")
            if case .some(ref ck) = ck_opt:
                if ck.byte_length() > 0:
                    var c_val = cookie_header_value(
                        StringSpan(ck), self.cookie_key
                    )
                    if c_val.byte_length() > 0 and is_valid_bcp47_bytes(
                        c_val.as_bytes()
                    ):
                        return c_val^

        var al_opt = req.header("accept-language")
        if case .some(ref al) = al_opt:
            var best = _select_best_bcp47_from_accept_language(al)
            if case .some(var winner) = best^:
                return winner^

        return self.default_locale.copy()


# ---------------------------------------------------------------------------
# 4. `MatchdictLocaleNegotiator` (Authentic Pyramid `/{lang}` Route-Prefix ILocaleNegotiator)
# ---------------------------------------------------------------------------


struct MatchdictLocaleNegotiator(
    LocaleNegotiator, Movable, UnsafeAuditedCapture
):
    """Pyramid `ILocaleNegotiator` designed for `Configurator.set_locale_negotiator[MatchdictLocaleNegotiator]()`
    paired with `.route_prefix_context["/{lang}"](...)` or `.include["site", "/{lang}"](...)`.

    Resolution precedence:
    1. `req.matchdict(self.param_name)` (validated BCP 47, checked against `_catalog` / `_cultures` when bound)
    2. `req.locale_name` (Pyramid `request._LOCALE_`, if non-empty & valid BCP 47)
    3. Optional `self.query_key` (only if non-empty) -> `self.cookie_key` -> `Accept-Language` -> `self.default_locale`.
    """

    var default_locale: String
    var param_name: StaticString
    var query_key: StaticString
    var cookie_key: StaticString
    var _cultures: Optional[CultureSet]
    var _catalog: Optional[CatalogRuntime]

    @staticmethod
    @inline(.always)
    def audit_capture():
        CultureSet.audit_capture()
        CatalogRuntime.audit_capture()

    def __init__(
        out self,
        default_locale: String = String("en-US"),
        param_name: StaticString = DEFAULT_LOCALE_PARAM_KEY,
        query_key: StaticString = StaticString(""),
        cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
        var cultures: Optional[CultureSet] = None,
        var catalog: Optional[CatalogRuntime] = None,
    ):
        self.default_locale = default_locale.copy()
        self.param_name = param_name
        self.query_key = query_key
        self.cookie_key = cookie_key
        self._cultures = cultures^
        self._catalog = catalog^

    @staticmethod
    def from_static[
        DefaultTag: StaticString
    ](
        param_name: StaticString = DEFAULT_LOCALE_PARAM_KEY,
        query_key: StaticString = StaticString(""),
        cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
    ) -> Self:
        """Construct a compile-time BCP 47 validated `MatchdictLocaleNegotiator` (`is_valid_bcp47_tag`).
        """
        comptime assert is_valid_bcp47_tag(DefaultTag), (
            "MatchdictLocaleNegotiator default_locale must be a valid RFC 5646"
            " / BCP 47 tag"
        )
        return Self(
            String(DefaultTag),
            param_name=param_name,
            query_key=query_key,
            cookie_key=cookie_key,
        )

    @staticmethod
    def with_cultures(
        var cultures: CultureSet,
        param_name: StaticString = DEFAULT_LOCALE_PARAM_KEY,
        query_key: StaticString = StaticString(""),
        cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
    ) -> Self:
        """Construct a `MatchdictLocaleNegotiator` backed by a validated `effect_server_web.CultureSet`.
        """
        var fallback = cultures.fallback().as_str()
        return Self(
            fallback,
            param_name=param_name,
            query_key=query_key,
            cookie_key=cookie_key,
            cultures=cultures^,
        )

    @staticmethod
    def with_catalog(
        var catalog: CatalogRuntime,
        default_locale: String,
        param_name: StaticString = DEFAULT_LOCALE_PARAM_KEY,
        query_key: StaticString = StaticString(""),
        cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
    ) -> Self:
        """Construct a `MatchdictLocaleNegotiator` backed directly by a hot-reloadable `CatalogRuntime`.
        """
        return Self(
            default_locale,
            param_name=param_name,
            query_key=query_key,
            cookie_key=cookie_key,
            catalog=catalog^,
        )

    def try_clone(self) raises MemoryError -> Self:
        var cloned_cultures: Optional[CultureSet] = None
        if case .some(ref cs) = self._cultures:
            cloned_cultures = cs.copy()
        var cloned_catalog: Optional[CatalogRuntime] = None
        if case .some(ref cat) = self._catalog:
            cloned_catalog = cat.try_clone()
        return Self(
            self.default_locale,
            param_name=self.param_name,
            query_key=self.query_key,
            cookie_key=self.cookie_key,
            cultures=cloned_cultures^,
            catalog=cloned_catalog^,
        )

    def resolve_locale[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], catalog: CatalogRuntime) raises MerError[
        NoneType
    ] -> ResolvedLocale:
        """Pin `catalog` using `matchdict[param_name]` -> `req.locale_name` -> optional query
        -> cookie -> `Accept-Language` -> `default_locale`.
        """
        if len(self.param_name.as_bytes()) > 0:
            var md_opt = req.matchdict(self.param_name)
            if case .some(ref md_val) = md_opt:
                if md_val.byte_length() > 0 and catalog.contains_culture_tag(
                    StringSpan(md_val)
                ):
                    try:
                        var pinned = catalog.pin_from_accept_language(
                            StringSpan(md_val)
                        )
                        var lang_tag = pinned.content_language_header()
                        return ResolvedLocale(pinned^, lang_tag^, False)
                    except web_err:
                        raise MerError[NoneType].from_web(web_err)

        if req.locale_name.byte_length() > 0 and is_valid_bcp47_bytes(
            req.locale_name.as_bytes()
        ):
            try:
                var pinned = catalog.pin_from_accept_language(
                    StringSpan(req.locale_name)
                )
                var lang_tag = pinned.content_language_header()
                return ResolvedLocale(pinned^, lang_tag^, False)
            except web_err:
                raise MerError[NoneType].from_web(web_err)

        var candidate, from_query = _extract_request_locale_candidate(
            req, self.query_key, self.cookie_key
        )
        if candidate.byte_length() == 0:
            candidate = self.default_locale.copy()
        try:
            var pinned = catalog.pin_from_accept_language(StringSpan(candidate))
            var lang_tag = pinned.content_language_header()
            return ResolvedLocale(pinned^, lang_tag^, from_query)
        except web_err:
            raise MerError[NoneType].from_web(web_err)

    def negotiate[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R]) -> String:
        """Negotiate the canonical BCP 47 locale tag for `req` from matchdict -> `req.locale_name`
        -> optional query -> cookie -> `Accept-Language` -> `self.default_locale`.
        """
        # 1. URL prefix route capture (`matchdict[param_name]`).
        if len(self.param_name.as_bytes()) > 0:
            var md_opt = req.matchdict(self.param_name)
            if case .some(ref md_val) = md_opt:
                if md_val.byte_length() > 0 and is_valid_bcp47_bytes(
                    md_val.as_bytes()
                ):
                    if case .some(ref cat) = self._catalog:
                        if cat.contains_culture_tag(StringSpan(md_val)):
                            var canon_opt = cat.canonical_culture_tag(
                                StringSpan(md_val)
                            )
                            if case .some(var canon) = canon_opt^:
                                return canon^
                            return md_val.copy()
                    elif case .some(ref cs) = self._cultures:
                        if cs.contains_tag_ci(StringSpan(md_val)):
                            var canon_opt = cs.canonical_tag(StringSpan(md_val))
                            if case .some(var canon) = canon_opt^:
                                return canon^
                            return md_val.copy()
                    else:
                        return md_val.copy()

        # 2. Explicit Pyramid `request._LOCALE_` (`req.locale_name`).
        if req.locale_name.byte_length() > 0 and is_valid_bcp47_bytes(
            req.locale_name.as_bytes()
        ):
            if case .some(ref cat) = self._catalog:
                var canon_opt = cat.canonical_culture_tag(
                    StringSpan(req.locale_name)
                )
                if case .some(var canon) = canon_opt^:
                    return canon^
                try:
                    var pinned = cat.pin_from_accept_language(
                        StringSpan(req.locale_name)
                    )
                    return pinned.content_language_header()
                except:
                    return req.locale_name.copy()
            elif case .some(ref cs) = self._cultures:
                var matched = LocalePreferences.negotiate(
                    StringSpan(req.locale_name), cs
                )
                return matched.as_str()
            else:
                return req.locale_name.copy()

        # 3. Optional query -> cookie -> Accept-Language -> default_locale.
        if case .some(ref cat) = self._catalog:
            var candidate, from_query = _extract_request_locale_candidate(
                req, self.query_key, self.cookie_key
            )
            _ = from_query
            if candidate.byte_length() == 0:
                candidate = self.default_locale.copy()
            try:
                var pinned = cat.pin_from_accept_language(StringSpan(candidate))
                return pinned.content_language_header()
            except:
                return self.default_locale.copy()

        if case .some(ref cs) = self._cultures:
            var candidate, from_query = _extract_request_locale_candidate(
                req, self.query_key, self.cookie_key
            )
            _ = from_query
            if candidate.byte_length() == 0:
                candidate = self.default_locale.copy()
            var matched = LocalePreferences.negotiate(StringSpan(candidate), cs)
            return matched.as_str()

        if len(self.query_key.as_bytes()) > 0:
            var qs = req.query_string()
            if qs.byte_length() > 0:
                var q_val = query_param_value(StringSpan(qs), self.query_key)
                if q_val.byte_length() > 0 and is_valid_bcp47_bytes(
                    q_val.as_bytes()
                ):
                    return q_val^

        if len(self.cookie_key.as_bytes()) > 0:
            var ck_opt = req.header("cookie")
            if case .some(ref ck) = ck_opt:
                if ck.byte_length() > 0:
                    var c_val = cookie_header_value(
                        StringSpan(ck), self.cookie_key
                    )
                    if c_val.byte_length() > 0 and is_valid_bcp47_bytes(
                        c_val.as_bytes()
                    ):
                        return c_val^

        var al_opt = req.header("accept-language")
        if case .some(ref al) = al_opt:
            var best = _select_best_bcp47_from_accept_language(al)
            if case .some(var winner) = best^:
                return winner^

        return self.default_locale.copy()


# ---------------------------------------------------------------------------
# 5. `FixedLocaleNegotiator` (Testing & Single-Locale Applications)
# ---------------------------------------------------------------------------


struct FixedLocaleNegotiator(
    Copyable,
    Equatable,
    LocaleNegotiator,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Deterministic single-locale negotiator for testing and single-locale applications.
    """

    var locale: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, locale: String):
        self.locale = locale.copy()

    def __init__(out self, *, copy: Self):
        self.locale = copy.locale.copy()

    @staticmethod
    def create(locale: String) raises MerError[NoneType] -> Self:
        """Construct a validated `FixedLocaleNegotiator`, rejecting malformed BCP 47 tags.
        """
        if not is_valid_bcp47_bytes(locale.as_bytes()):
            raise MerError[NoneType].config(
                String(
                    "FixedLocaleNegotiator locale must be a valid RFC 5646 /"
                    " BCP 47 tag"
                )
            )
        return Self(locale)

    @staticmethod
    def from_static[Tag: StaticString]() -> Self:
        """Construct a compile-time BCP 47 validated `FixedLocaleNegotiator`."""
        comptime assert is_valid_bcp47_tag(
            Tag
        ), "FixedLocaleNegotiator locale must be a valid RFC 5646 / BCP 47 tag"
        return Self(String(Tag))

    def negotiate[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R]) -> String:
        _ = req
        return self.locale.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.locale == other.locale

    def write_to(self, mut writer: Some[Writer]):
        writer.write("FixedLocaleNegotiator(locale=", self.locale, ")")

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)
