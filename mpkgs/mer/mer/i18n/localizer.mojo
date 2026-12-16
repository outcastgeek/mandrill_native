"""Request-scoped `MerLocalizer` and `make_localizer_for_request` wrapping
`effect_server_web`'s hot-reloadable `CatalogRuntime`, `PinnedCatalog`, and `ResolvedLocale`
for `@mpkgs/mer`.

Re-exports `EmbeddedLocaleBundle`, `EmbeddedLocaleJson`, `I18nJsonPolicy`, `ResolvedLocale`,
`CatalogRuntime`, `TemplateArg`, and `is_valid_bcp47_tag` (along with supporting BCP 47
catalog primitives) from `effect_server_web` so consumers work cleanly through `mer.i18n`.
"""

from std.collections.string import StringSpan
from effect import HasMemory, MemoryError
from effect.core.capture import UnsafeAuditedCapture
from effect_server_web import (
    CatalogLimits,
    CatalogRuntime,
    CultureId,
    CultureParentEdge,
    CultureSet,
    EmbeddedLocaleBundle,
    EmbeddedLocaleJson,
    I18nJsonPolicy,
    I18nSchema,
    LocalePreferences,
    MessageContract,
    PinnedCatalog,
    RawCatalogMessage,
    ResolvedLocale,
    StaticCultureId,
    TemplateArg,
    TemplateArgLookup,
    ascii_lower_eq,
    is_valid_bcp47_bytes,
    is_valid_bcp47_tag,
    resolve_request_locale,
)
from ..http import MerError, MerRequest, MerResponse
from .negotiator import (
    DEFAULT_LOCALE_COOKIE_KEY,
    DEFAULT_LOCALE_PARAM_KEY,
    DEFAULT_LOCALE_QUERY_KEY,
    LocaleNegotiator,
    MatchdictLocaleNegotiator,
    negotiate_request_locale,
)


# ---------------------------------------------------------------------------
# Internal Vary-Header Merge Helper
# ---------------------------------------------------------------------------


def _contains_token_ci(haystack: String, needle: StaticString) -> Bool:
    """Case-insensitive check for a comma-separated token inside a `Vary` header value.
    """
    var hb = haystack.as_bytes()
    var nb = needle.as_bytes()
    var n = len(hb)
    var m = len(nb)
    if m == 0 or n < m:
        return False
    var pos = 0
    while pos < n:
        var start = pos
        while pos < n and hb[pos] != UInt8(ord(",")):
            pos += 1
        var end = pos
        if pos < n and hb[pos] == UInt8(ord(",")):
            pos += 1
        while start < end and (hb[start] == UInt8(32) or hb[start] == UInt8(9)):
            start += 1
        while end > start and (
            hb[end - 1] == UInt8(32) or hb[end - 1] == UInt8(9)
        ):
            end -= 1
        if (end - start) == m:
            var same = True
            for k in range(m):
                var a = hb[start + k]
                var b = nb[k]
                if a >= UInt8(65) and a <= UInt8(90):
                    a = a + UInt8(32)
                if b >= UInt8(65) and b <= UInt8(90):
                    b = b + UInt8(32)
                if a != b:
                    same = False
                    break
            if same:
                return True
    return False


# ---------------------------------------------------------------------------
# 1. `MerLocalizer` (Wrapping `effect_server_web.ResolvedLocale` / `PinnedCatalog`)
# ---------------------------------------------------------------------------


struct MerLocalizer(Movable, UnsafeAuditedCapture):
    """Request-scoped Pyramid-style localizer backed by an O(1) zero-copy
    `effect_server_web.PinnedCatalog` generation snapshot and resolved BCP 47 `locale_name`.
    """

    var _resolved: Optional[ResolvedLocale]
    var _locale_name: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        ResolvedLocale.audit_capture()

    def __init__(out self, var resolved: ResolvedLocale):
        self._locale_name = resolved.lang.copy()
        self._resolved = resolved^

    def __init__(
        out self,
        var resolved: Optional[ResolvedLocale],
        locale_name: String,
    ):
        self._resolved = resolved^
        self._locale_name = locale_name.copy()

    @staticmethod
    def from_resolved(var resolved: ResolvedLocale) -> Self:
        """Adopt an already-resolved `effect_server_web.ResolvedLocale`."""
        return Self(resolved^)

    @staticmethod
    def fallback(locale_name: String) -> Self:
        """Construct a catalog-less fallback localizer returning message keys verbatim.
        """
        return Self(None, locale_name)

    @staticmethod
    def from_catalog(
        catalog: CatalogRuntime, locale_name: String
    ) raises MerError[NoneType] -> Self:
        """Pin `catalog` directly for `locale_name` using `CatalogRuntime.pin_from_accept_language`.
        """
        try:
            var pinned = catalog.pin_from_accept_language(
                StringSpan(locale_name)
            )
            var lang_tag = pinned.content_language_header()
            return Self(ResolvedLocale(pinned^, lang_tag^, False))
        except web_err:
            raise MerError[NoneType].from_web(web_err)

    def try_clone(self) raises MemoryError -> Self:
        """Clone this localizer by incrementing the refcount on its pinned catalog generation.
        """
        if case .some(ref resolved) = self._resolved:
            var cloned_pinned = resolved.pinned.try_clone()
            return Self(
                ResolvedLocale(
                    cloned_pinned^, resolved.lang.copy(), resolved.from_query
                )
            )
        return Self.fallback(self._locale_name)

    # -----------------------------------------------------------------------
    # Metadata & HTTP Localization Headers
    # -----------------------------------------------------------------------

    def locale_name(self) -> String:
        """Return the resolved canonical BCP 47 locale tag for this request."""
        return self._locale_name.copy()

    def locale_name_span(ref self) -> StringSpan[origin_of(self._locale_name)]:
        """Borrow the resolved canonical BCP 47 locale tag zero-copy without heap allocation.
        """
        return StringSpan(self._locale_name)

    def from_query(self) -> Bool:
        """Return `True` when the locale was selected via an explicit query override (`?lang=`).
        """
        if case .some(ref resolved) = self._resolved:
            return resolved.from_query
        return False

    def has_catalog(self) -> Bool:
        """Return `True` when backed by a pinned `CatalogRuntime` generation."""
        return Bool(self._resolved)

    def content_language_header(self) -> String:
        """Return the `Content-Language` response header value for this localizer.
        """
        return self._locale_name.copy()

    @staticmethod
    def vary_header() -> StaticString:
        """Return `PinnedCatalog.vary_header()` (`"Accept-Language"`)."""
        return PinnedCatalog.vary_header()

    def apply_locale_headers(self, var response: MerResponse) -> MerResponse:
        """Attach `Content-Language` and `Vary: Accept-Language` cleanly onto `response`.
        """
        var next = response^
        if self._locale_name.byte_length() > 0:
            next = next^.set_header(
                String("content-language"), self._locale_name.copy()
            )
        var vary_tok = PinnedCatalog.vary_header()
        if next.vary.byte_length() == 0:
            next = next^.with_vary(String(vary_tok))
        elif not _contains_token_ci(next.vary, vary_tok):
            var merged = next.vary.copy() + String(", ") + String(vary_tok)
            next = next^.with_vary(merged)
        return next^

    # -----------------------------------------------------------------------
    # Translation & Pluralization APIs (Delegated to `effect_server_web`)
    # -----------------------------------------------------------------------

    def format_static_into[W: Writer](self, key: StaticString, mut out: W):
        """Stream a zero-argument localized message directly into `out` with zero heap allocation.

        Falls back to writing `key` verbatim when no catalog is pinned or lookup fails.
        """
        if case .some(ref resolved) = self._resolved:
            try:
                resolved.format_static_into(StringSpan(key), out)
                return
            except:
                out.write_string(StringSpan(key))
                return
        out.write_string(StringSpan(key))

    def format_into_lookup[
        W: Writer, L: TemplateArgLookup
    ](self, key: StaticString, lookup: L, mut out: W):
        """Stream a parameterized localized message directly into `out` via `TemplateArgLookup`
        with zero heap allocation (falls back to writing `key` on error or missing catalog).
        """
        if case .some(ref resolved) = self._resolved:
            try:
                resolved.format_into_lookup(StringSpan(key), lookup, out)
                return
            except:
                out.write_string(StringSpan(key))
                return
        out.write_string(StringSpan(key))

    def translate(self, key: StaticString) -> String:
        """Look up a zero-argument localized message key (falls back to `key` if missing).
        """
        if case .some(ref resolved) = self._resolved:
            try:
                return resolved.translate(StringSpan(key))
            except:
                return String(key)
        return String(key)

    def t(self, key: StaticString) -> String:
        """Concise alias for `translate(key)`."""
        return self.translate(key)

    def t_static[Key: StaticString](self) -> String:
        """Parametric shorthand `localizer.t_static["key"]()` delegating to `translate(Key)`.
        """
        return self.translate(Key)

    def translate_str(self, key: String) -> String:
        """Look up a runtime `String` translation key (falls back to `key` if missing).
        """
        if case .some(ref resolved) = self._resolved:
            try:
                return resolved.translate(StringSpan(key))
            except:
                return key.copy()
        return key.copy()

    def translate_with_args(
        self, key: StaticString, args: List[TemplateArg]
    ) -> String:
        """Look up and format a parameterized translation key with `args` (falls back to `key`).
        """
        if case .some(ref resolved) = self._resolved:
            try:
                return resolved.translate_with(StringSpan(key), args)
            except:
                return String(key)
        return String(key)

    def translate_arg1(
        self, key: StaticString, arg_name: StaticString, arg_val: String
    ) -> String:
        """Convenience single-argument translation formatter delegating to `ResolvedLocale.translate_arg1`.
        """
        if case .some(ref resolved) = self._resolved:
            try:
                return resolved.translate_arg1(
                    StringSpan(key), arg_name, arg_val
                )
            except:
                return String(key)
        return String(key)

    def pluralize(
        self,
        singular_key: StaticString,
        plural_key: StaticString,
        count: Int,
    ) -> String:
        """Select `singular_key` (`count == 1`) or `plural_key` (otherwise) and format with `{count}`.
        """
        var chosen = singular_key if count == 1 else plural_key
        var args = List[TemplateArg](capacity=1)
        args.append(TemplateArg(String("count"), String(count)))
        return self.translate_with_args(chosen, args)

    def pluralize_with_args(
        self,
        singular_key: StaticString,
        plural_key: StaticString,
        count: Int,
        extra_args: List[TemplateArg],
    ) -> String:
        """Select `singular_key` / `plural_key` by `count` and format with `extra_args` plus `{count}`.
        """
        var chosen = singular_key if count == 1 else plural_key
        var args = List[TemplateArg](capacity=len(extra_args) + 1)
        var has_count = False
        for i in range(len(extra_args)):
            if extra_args[i].name == "count":
                has_count = True
            args.append(extra_args[i].copy())
        if not has_count:
            args.append(TemplateArg(String("count"), String(count)))
        return self.translate_with_args(chosen, args)

    # -----------------------------------------------------------------------
    # Checked Variants (Propagate Non-Localization `WebError` as `MerError`)
    # -----------------------------------------------------------------------

    def translate_checked(
        self, key: StaticString
    ) raises MerError[NoneType] -> String:
        """Zero-argument translation propagating `WEB_ERR_MEMORY` / `WEB_ERR_RESPONSE_LIMIT`.
        """
        if case .some(ref resolved) = self._resolved:
            try:
                return resolved.translate(StringSpan(key))
            except web_err:
                raise MerError[NoneType].from_web(web_err)
        return String(key)

    def translate_with_args_checked(
        self, key: StaticString, args: List[TemplateArg]
    ) raises MerError[NoneType] -> String:
        """Parameterized translation propagating `WEB_ERR_MEMORY` / `WEB_ERR_RESPONSE_LIMIT`.
        """
        if case .some(ref resolved) = self._resolved:
            try:
                return resolved.translate_with(StringSpan(key), args)
            except web_err:
                raise MerError[NoneType].from_web(web_err)
        return String(key)

    def pluralize_checked(
        self,
        singular_key: StaticString,
        plural_key: StaticString,
        count: Int,
    ) raises MerError[NoneType] -> String:
        """Pluralized translation propagating `WEB_ERR_MEMORY` / `WEB_ERR_RESPONSE_LIMIT`.
        """
        var chosen = singular_key if count == 1 else plural_key
        var args = List[TemplateArg](capacity=1)
        args.append(TemplateArg(String("count"), String(count)))
        return self.translate_with_args_checked(chosen, args)


# ---------------------------------------------------------------------------
# 2. Request-Scoped Localizer Factories
# ---------------------------------------------------------------------------


def make_localizer_for_request_checked[
    R: HasMemory & Deinitable
](
    req: MerRequest[R],
    catalog: CatalogRuntime,
    default_locale: StaticString,
    query_key: StaticString = DEFAULT_LOCALE_QUERY_KEY,
    cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
) raises MerError[NoneType] -> MerLocalizer:
    """Resolve `req`'s locale against `catalog` and pin a `MerLocalizer`, propagating `WebError`.

    Honors an already-populated `req.locale_name` if present; otherwise delegates directly to
    `negotiate_request_locale` (`effect_server_web.resolve_request_locale`).
    """
    if req.locale_name.byte_length() > 0:
        return MerLocalizer.from_catalog(catalog, req.locale_name)
    var resolved = negotiate_request_locale(
        req,
        catalog,
        query_key=query_key,
        cookie_key=cookie_key,
        default_locale=default_locale,
    )
    return MerLocalizer(resolved^)


def make_localizer_for_request[
    R: HasMemory & Deinitable
](
    req: MerRequest[R],
    catalog: CatalogRuntime,
    default_locale: StaticString,
    query_key: StaticString = DEFAULT_LOCALE_QUERY_KEY,
    cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
) -> MerLocalizer:
    """Resolve `req`'s locale against `catalog` and return a pinned `MerLocalizer`
    (gracefully falling back to `default_locale` if catalog pinning is refused).
    """
    try:
        return make_localizer_for_request_checked(
            req,
            catalog,
            default_locale,
            query_key=query_key,
            cookie_key=cookie_key,
        )
    except:
        var fallback_name = (
            req.locale_name.copy() if req.locale_name.byte_length()
            > 0 else String(default_locale)
        )
        return MerLocalizer.fallback(fallback_name)


def make_localizer_with_negotiator[
    N: LocaleNegotiator, R: HasMemory & Deinitable
](
    req: MerRequest[R],
    catalog: CatalogRuntime,
    negotiator: N,
    default_locale: StaticString,
) -> MerLocalizer:
    """Negotiate `req`'s locale via a custom `LocaleNegotiator` and pin a `MerLocalizer`.
    """
    var chosen = negotiator.negotiate(req)
    if chosen.byte_length() == 0:
        chosen = String(default_locale)
    try:
        return MerLocalizer.from_catalog(catalog, chosen)
    except:
        return MerLocalizer.fallback(chosen)


def make_localizer_from_matchdict_checked[
    R: HasMemory & Deinitable
](
    req: MerRequest[R],
    catalog: CatalogRuntime,
    default_locale: StaticString,
    param_name: StaticString = DEFAULT_LOCALE_PARAM_KEY,
    query_key: StaticString = StaticString(""),
    cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
) raises MerError[NoneType] -> MerLocalizer:
    """Resolve `req`'s locale via `MatchdictLocaleNegotiator` (`matchdict[param_name]` ->
    `req.locale_name` -> optional query -> cookie -> `Accept-Language` -> `default_locale`)
    and pin a `MerLocalizer`, propagating `WebError`.
    """
    var neg = MatchdictLocaleNegotiator(
        String(default_locale),
        param_name=param_name,
        query_key=query_key,
        cookie_key=cookie_key,
    )
    var resolved = neg.resolve_locale(req, catalog)
    return MerLocalizer(resolved^)


def make_localizer_from_matchdict[
    R: HasMemory & Deinitable
](
    req: MerRequest[R],
    catalog: CatalogRuntime,
    default_locale: StaticString,
    param_name: StaticString = DEFAULT_LOCALE_PARAM_KEY,
    query_key: StaticString = StaticString(""),
    cookie_key: StaticString = DEFAULT_LOCALE_COOKIE_KEY,
) -> MerLocalizer:
    """Resolve `req`'s locale via `MatchdictLocaleNegotiator` and return a pinned `MerLocalizer`
    (gracefully falling back when catalog pinning is refused).
    """
    try:
        return make_localizer_from_matchdict_checked(
            req,
            catalog,
            default_locale,
            param_name=param_name,
            query_key=query_key,
            cookie_key=cookie_key,
        )
    except:
        if len(param_name.as_bytes()) > 0:
            var md_opt = req.matchdict(param_name)
            if case .some(ref md_val) = md_opt:
                if md_val.byte_length() > 0 and is_valid_bcp47_bytes(
                    md_val.as_bytes()
                ):
                    return MerLocalizer.fallback(md_val)
        var fallback_name = (
            req.locale_name.copy() if req.locale_name.byte_length()
            > 0 else String(default_locale)
        )
        return MerLocalizer.fallback(fallback_name)


# ---------------------------------------------------------------------------
# 3. Compile-Time Schema BCP 47 Locale Helpers (Zero Heap Allocation)
# ---------------------------------------------------------------------------


def canonicalize_schema_locale[
    Schema: I18nSchema
](tag: StringSpan) -> Optional[StaticString]:
    """Case-insensitively match `tag` against `Schema`'s compiled locales (zero heap allocation),
    returning the exact canonical casing declared by `Schema` (e.g. `"fr-CA"`, `"en-US"`).
    """
    var raw = tag.as_bytes()
    if len(raw) == 0:
        return None
    comptime for i in range(Schema.LOCALE_COUNT):
        comptime candidate = Schema.locale_at(i)
        if ascii_lower_eq(raw, candidate):
            return candidate
    return None


def is_schema_locale[Schema: I18nSchema](tag: StringSpan) -> Bool:
    """Return True iff `tag` matches a compiled locale in `Schema` (ASCII case-insensitive, zero allocation).
    """
    return Bool(canonicalize_schema_locale[Schema](tag))


def validate_matchdict_locale[
    Schema: I18nSchema, R: HasMemory & Deinitable
](
    req: MerRequest[R],
    param_name: StaticString = DEFAULT_LOCALE_PARAM_KEY,
) -> Optional[StaticString]:
    """Read `req.matchdict(param_name)` and canonicalize against `Schema` (`None` if absent or unknown).
    """
    if len(param_name.as_bytes()) == 0:
        return None
    var md_opt = req.matchdict(param_name)
    if case .some(ref raw_lang) = md_opt:
        return canonicalize_schema_locale[Schema](StringSpan(raw_lang))
    return None
