"""Compile-time-verified, zero-allocation i18n DSL (`MerTranslator`, `LocalizedMsg`,
`LocalizedPluralMsg`, `SeoLocaleLinksNode`, `arg`, `arg_int`, `arg_val`, `make_translator`)
for `@mpkgs/mer` (`mer.i18n.dsl`).

Follows authentic Pyramid localization architecture:
- Zero per-route `localized=True` flags: route prefixes (`/{lang}`) are declared once via
  `Configurator.route_prefix_context["/{lang}"](...)` or `.include["site", "/{lang}"](...)`.
- Compile-time verification against `effect_server_web.I18nSchema` proves every key exists,
  every placeholder argument name is declared and unique, exact argument counts match, and
  pluralization keys both declare `{count}`.
- `LocalizedMsg` and `LocalizedPluralMsg` conform to both `effect_html.HtmlNode` and
  `Writable`, streaming directly from `PinnedCatalog` into `HtmlSink.escaped_writer()` with
  zero intermediate `String` or `List[TemplateArg]` allocations.
- `SeoLocaleLinksNode` emits `<link rel="canonical">` and `<link rel="alternate" hreflang=...>`
  strictly via typed `effect_html.link` + `effect_html.attr` + `effect_html.href`.
"""

from std.collections import Array
from std.collections.string import StringSpan
from effect_html import HtmlNode, HtmlSink, attr, href, link
from effect_server_web import I18nSchema, TemplateArgLookup, ascii_lower_byte
from ..config import (
    ActionEmpty,
    CommittedMerConfig,
    MerConfigSpec,
    active_route_full_pattern,
    static_str_eq,
)
from ..http import (
    MerResponse,
    QueryParam,
    RouteParamSpec,
    assert_valid_route_params_with_pregenerated,
    param_pack_has_key,
    replace_leading_locale_segment,
    route_has_capture,
    url_build_pattern_path_infallible,
)
from .localizer import MerLocalizer, canonicalize_schema_locale
from .negotiator import DEFAULT_LOCALE_PARAM_KEY


# ---------------------------------------------------------------------------
# 1. Comptime-Named Template Arguments (`I18nArgSpec`, `I18nArg`, `I18nWritableArg`)
# ---------------------------------------------------------------------------


trait I18nArgSpec(Movable & Deinitable):
    """Comptime-named translation template argument streaming its value directly into a `Writer`.
    """

    comptime Name: StaticString

    def write_value[W: Writer](self, mut out: W):
        ...


struct I18nArg[NameParam: StaticString, o: ImmOrigin](
    Copyable, I18nArgSpec, ImplicitlyCopyable, Movable
):
    """Zero-copy borrowed translation argument created via `arg["name"](val)`.
    """

    comptime Name: StaticString = Self.NameParam
    var value: StringSpan[Self.o]

    def __init__(out self, value: StringSpan[Self.o]):
        self.value = value

    def write_value[W: Writer](self, mut out: W):
        out.write_string(self.value)


def arg[
    o: ImmOrigin, //, Name: StaticString
](val: StringSpan[o]) -> I18nArg[Name, o]:
    """Bind a zero-copy `String`, `StaticString`, `StringLiteral`, or `StringSpan` to placeholder `Name`.
    """
    return I18nArg[Name, o](val)


struct I18nWritableArg[
    NameParam: StaticString, V: Writable & Movable & Deinitable
](I18nArgSpec, Movable):
    """Owned `Writable` translation argument streaming directly into a `Writer` without allocating `String`.
    """

    comptime Name: StaticString = Self.NameParam
    var value: Self.V

    def __init__(out self, var value: Self.V):
        self.value = value^

    def write_value[W: Writer](self, mut out: W):
        self.value.write_to(out)


def arg_int[Name: StaticString](val: Int) -> I18nWritableArg[Name, Int]:
    """Bind an `Int` translation argument formatted directly into a `Writer` (zero heap allocation).
    """
    return I18nWritableArg[Name, Int](val)


def arg_val[
    Name: StaticString, V: Writable & Movable & Deinitable
](var val: V) -> I18nWritableArg[Name, V]:
    """Bind any `Writable` translation argument formatted directly into a `Writer`.
    """
    return I18nWritableArg[Name, V](val^)


# ---------------------------------------------------------------------------
# 2. Compile-Time Verification Gates (`assert_valid_i18n_call`, `assert_valid_i18n_plural`)
# ---------------------------------------------------------------------------


def assert_valid_i18n_call[
    Schema: I18nSchema,
    Key: StaticString,
    *Args: AnyType,
]():
    """Fail compilation if `Key` is unregistered, any argument name is undeclared or duplicated,
    or the supplied argument count differs from `Schema.arg_count(Key)`.
    """
    comptime assert Schema.has_key(
        Key
    ), "I18nError: translation references an unregistered message key"
    comptime for i in range(len(Args)):
        comptime assert conforms_to(
            Args[i], I18nArgSpec
        ), "I18nError: translation argument must conform to I18nArgSpec"
        comptime if conforms_to(Args[i], I18nArgSpec):
            comptime assert Schema.has_arg(Key, Args[i].Name), (
                "I18nError: translation supplied an undeclared placeholder"
                " argument name"
            )
            comptime for j in range(i + 1, len(Args)):
                comptime if conforms_to(Args[j], I18nArgSpec):
                    comptime assert not static_str_eq(
                        Args[i].Name, Args[j].Name
                    ), (
                        "I18nError: translation supplied a duplicate"
                        " placeholder argument name"
                    )
    comptime assert len(Args) == Schema.arg_count(
        Key
    ), "I18nError: translation omits one or more required placeholder arguments"


def assert_valid_i18n_plural[
    Schema: I18nSchema,
    SingKey: StaticString,
    PlurKey: StaticString,
    *ExtraArgs: AnyType,
]():
    """Fail compilation if `SingKey` or `PlurKey` is unregistered, either lacks `{count}`,
    any extra argument is undeclared / duplicates `"count"` / is duplicated, or counts mismatch.
    """
    comptime assert Schema.has_key(
        SingKey
    ), "I18nError: plural references an unregistered singular message key"
    comptime assert Schema.has_key(
        PlurKey
    ), "I18nError: plural references an unregistered plural message key"
    comptime assert Schema.has_arg(
        SingKey, StaticString("count")
    ), "I18nError: singular pluralization key must declare {count}"
    comptime assert Schema.has_arg(
        PlurKey, StaticString("count")
    ), "I18nError: plural pluralization key must declare {count}"
    comptime for i in range(len(ExtraArgs)):
        comptime assert conforms_to(
            ExtraArgs[i], I18nArgSpec
        ), "I18nError: plural extra argument must conform to I18nArgSpec"
        comptime if conforms_to(ExtraArgs[i], I18nArgSpec):
            comptime assert not static_str_eq(
                ExtraArgs[i].Name, StaticString("count")
            ), (
                "I18nError: plural extra_args must not duplicate implicit"
                " {count}"
            )
            comptime assert Schema.has_arg(SingKey, ExtraArgs[i].Name), (
                "I18nError: plural supplied an argument undeclared by singular"
                " key"
            )
            comptime assert Schema.has_arg(
                PlurKey, ExtraArgs[i].Name
            ), "I18nError: plural supplied an argument undeclared by plural key"
            comptime for j in range(i + 1, len(ExtraArgs)):
                comptime if conforms_to(ExtraArgs[j], I18nArgSpec):
                    comptime assert not static_str_eq(
                        ExtraArgs[i].Name, ExtraArgs[j].Name
                    ), (
                        "I18nError: plural supplied a duplicate extra argument"
                        " name"
                    )
    comptime assert len(ExtraArgs) + 1 == Schema.arg_count(SingKey), (
        "I18nError: plural singular key argument count mismatch with {count} +"
        " extra_args"
    )
    comptime assert len(ExtraArgs) + 1 == Schema.arg_count(PlurKey), (
        "I18nError: plural plural key argument count mismatch with {count} +"
        " extra_args"
    )


# ---------------------------------------------------------------------------
# 3. Zero-Allocation Stack `TemplateArgLookup` Adapters
# ---------------------------------------------------------------------------


struct _ArgTupleLookup[o: ImmOrigin, *Args: AnyType](TemplateArgLookup) where (
    Args.all_conforms_to[Movable]() and Args.all_conforms_to[Deinitable]()
):
    var _args: Pointer[Tuple[*Self.Args], Self.o]

    def __init__(out self, args: Pointer[Tuple[*Self.Args], Self.o]):
        self._args = args

    def write_arg[W: Writer](self, name: StringSpan, mut out: W) -> Bool:
        comptime if len(Self.Args) > 0:
            ref tup = self._args[]
            comptime for i in range(len(Self.Args)):
                comptime if conforms_to(Self.Args[i], I18nArgSpec):
                    if name == Self.Args[i].Name:
                        tup[i].write_value(out)
                        return True
        return False


struct _PluralArgTupleLookup[o: ImmOrigin, *ExtraArgs: AnyType](
    TemplateArgLookup
) where (
    ExtraArgs.all_conforms_to[Movable]()
    and ExtraArgs.all_conforms_to[Deinitable]()
):
    var _count: Int
    var _extra: Pointer[Tuple[*Self.ExtraArgs], Self.o]

    def __init__(
        out self,
        count: Int,
        extra: Pointer[Tuple[*Self.ExtraArgs], Self.o],
    ):
        self._count = count
        self._extra = extra

    def write_arg[W: Writer](self, name: StringSpan, mut out: W) -> Bool:
        if name == StaticString("count"):
            out.write(self._count)
            return True
        comptime if len(Self.ExtraArgs) > 0:
            ref tup = self._extra[]
            comptime for i in range(len(Self.ExtraArgs)):
                comptime if conforms_to(Self.ExtraArgs[i], I18nArgSpec):
                    if name == Self.ExtraArgs[i].Name:
                        tup[i].write_value(out)
                        return True
        return False


# ---------------------------------------------------------------------------
# 4. Zero-Copy Streaming `LocalizedMsg` & `LocalizedPluralMsg` (`HtmlNode` + `Writable`)
# ---------------------------------------------------------------------------


struct LocalizedMsg[o: ImmOrigin, *Args: AnyType](
    HtmlNode, Movable, Writable
) where (
    Args.all_conforms_to[Movable]() and Args.all_conforms_to[Deinitable]()
):
    """Zero-allocation localized message streaming directly into `HtmlSink` or any `Writer`.

    `Key` is validated at `comptime` by `MerTranslator.t[Key](...)` and stored as a `.rodata`
    `StaticString` field so all zero-arg translations share one monomorphized `HtmlNode` type.
    """

    var _loc: Pointer[MerLocalizer, Self.o]
    var _key: StaticString
    var _args: Tuple[*Self.Args]

    @inline(.always)
    def __init__(
        out self,
        loc: Pointer[MerLocalizer, Self.o],
        key: StaticString,
        var args: Tuple[*Self.Args],
    ):
        comptime for i in range(len(Self.Args)):
            comptime assert conforms_to(
                Self.Args[i], I18nArgSpec
            ), "LocalizedMsg arguments must conform to I18nArgSpec"
        self._loc = loc
        self._key = key
        self._args = args^

    def write_to(self, mut writer: Some[Writer]):
        comptime if len(Self.Args) == 0:
            self._loc[].format_static_into(self._key, writer)
        else:
            var lookup = _ArgTupleLookup[origin_of(self._args), *Self.Args](
                Pointer(to=self._args)
            )
            self._loc[].format_into_lookup(self._key, lookup, writer)

    @inline(.always)
    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)

    @inline(.always)
    def emit_node[so: MutOrigin](self, mut sink: HtmlSink[so]):
        if not sink.is_emitting():
            return
        var w = sink.escaped_writer()
        self.write_to(w)

    def to_string(self) -> String:
        var out = String()
        self.write_to(out)
        return out^


struct LocalizedPluralMsg[
    o: ImmOrigin,
    *ExtraArgs: AnyType,
](HtmlNode, Movable, Writable) where (
    ExtraArgs.all_conforms_to[Movable]()
    and ExtraArgs.all_conforms_to[Deinitable]()
):
    """Zero-allocation pluralized localized message selecting `sing_key` (`count == 1`) or `plur_key`.
    """

    var _loc: Pointer[MerLocalizer, Self.o]
    var _sing_key: StaticString
    var _plur_key: StaticString
    var _count: Int
    var _extra: Tuple[*Self.ExtraArgs]

    @inline(.always)
    def __init__(
        out self,
        loc: Pointer[MerLocalizer, Self.o],
        sing_key: StaticString,
        plur_key: StaticString,
        count: Int,
        var extra: Tuple[*Self.ExtraArgs],
    ):
        comptime for i in range(len(Self.ExtraArgs)):
            comptime assert conforms_to(
                Self.ExtraArgs[i], I18nArgSpec
            ), "LocalizedPluralMsg extra arguments must conform to I18nArgSpec"
        self._loc = loc
        self._sing_key = sing_key
        self._plur_key = plur_key
        self._count = count
        self._extra = extra^

    def write_to(self, mut writer: Some[Writer]):
        var chosen = self._sing_key if self._count == 1 else self._plur_key
        var lookup = _PluralArgTupleLookup[
            origin_of(self._extra), *Self.ExtraArgs
        ](self._count, Pointer(to=self._extra))
        self._loc[].format_into_lookup(chosen, lookup, writer)

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)

    def emit_node[so: MutOrigin](self, mut sink: HtmlSink[so]):
        if not sink.is_emitting():
            return
        var w = sink.escaped_writer()
        self.write_to(w)

    def to_string(self) -> String:
        var out = String()
        self.write_to(out)
        return out^


# ---------------------------------------------------------------------------
# 5. Typed SEO Canonical & Alternate `hreflang` Node (`SeoLocaleLinksNode`)
# ---------------------------------------------------------------------------


def _trim_trailing_slash_str(s: StringSpan) -> String:
    var raw = s.as_bytes()
    var end = len(raw)
    while end > 0 and raw[end - 1] == UInt8(ord("/")):
        end -= 1
    if end == 0:
        return String("")
    return String(StringSpan(unsafe_from_utf8=raw[0:end]))


def _schema_locale_array[
    Schema: I18nSchema
]() -> Array[StaticString, Schema.LOCALE_COUNT]:
    var out = Array[StaticString, Schema.LOCALE_COUNT](fill=StaticString(""))
    comptime for i in range(Schema.LOCALE_COUNT):
        out[i] = Schema.locale_at(i)
    return out^


struct SeoLocaleLinksNode[
    LocaleCount: Int, orig_o: ImmOrigin, path_o: ImmOrigin
](HtmlNode, Movable):
    """Typed `effect_html` node emitting `<link rel="canonical">` and `<link rel="alternate" hreflang=...>`
    strictly via `effect_html.link`, `effect_html.attr`, and `effect_html.href` (zero raw HTML strings).

    Parameterized only by `LocaleCount: Int` (never the full `I18nSchema` type tree) so enclosing
    `<head>` trees stay compact and avoid symbol bloat.
    """

    var origin: StringSpan[Self.orig_o]
    var current_path: StringSpan[Self.path_o]
    var canonical_lang: String
    var default_locale: StaticString
    var locales: Array[StaticString, Self.LocaleCount]

    def __init__(
        out self,
        origin: StringSpan[Self.orig_o],
        current_path: StringSpan[Self.path_o],
        var canonical_lang: String,
        default_locale: StaticString,
        var locales: Array[StaticString, Self.LocaleCount],
    ):
        self.origin = origin
        self.current_path = current_path
        self.canonical_lang = canonical_lang^
        self.default_locale = default_locale
        self.locales = locales^

    def emit_node[so: MutOrigin](self, mut sink: HtmlSink[so]):
        if not sink.is_emitting():
            return
        var clean_origin = _trim_trailing_slash_str(self.origin)
        var canon_path = replace_leading_locale_segment(
            self.current_path, StringSpan(self.canonical_lang)
        )
        var canon_href = clean_origin + canon_path
        link(
            rel=StaticString("canonical"), href=StringSpan(canon_href)
        ).emit_node(sink)
        if sink.has_error():
            return

        for i in range(Self.LocaleCount):
            var loc_tag = self.locales[i]
            var switched = replace_leading_locale_segment(
                self.current_path, loc_tag
            )
            var alt_href = clean_origin + switched
            link(
                attr["hreflang"](loc_tag),
                href(StringSpan(alt_href)),
                rel=StaticString("alternate"),
            ).emit_node(sink)
            if sink.has_error():
                return

        var def_path = replace_leading_locale_segment(
            self.current_path, self.default_locale
        )
        var def_href = clean_origin + def_path
        link(
            attr["hreflang"](StaticString("x-default")),
            href(StringSpan(def_href)),
            rel=StaticString("alternate"),
        ).emit_node(sink)


def seo_locale_links[
    orig_o: ImmOrigin, path_o: ImmOrigin, //, Schema: I18nSchema
](
    origin: StringSpan[orig_o],
    current_path: StringSpan[path_o],
    var canonical_lang: String,
    default_locale: StaticString,
) -> SeoLocaleLinksNode[Schema.LOCALE_COUNT, orig_o, path_o]:
    """Construct a schema-erased `SeoLocaleLinksNode` from `Schema`'s compile-time locale list.
    """
    comptime locales = _schema_locale_array[Schema]()
    return SeoLocaleLinksNode[Schema.LOCALE_COUNT, orig_o, path_o](
        origin,
        current_path,
        canonical_lang^,
        default_locale,
        materialize[locales](),
    )


# ---------------------------------------------------------------------------
# 6. `EmptyI18nRouteConfig`, `MerTranslator`, and `make_translator`
# ---------------------------------------------------------------------------

comptime EmptyI18nRouteConfig = CommittedMerConfig[ActionEmpty]


struct MerTranslator[
    Schema: I18nSchema,
    Cfg: MerConfigSpec,
    o: ImmOrigin,
    LocaleParam: StaticString = DEFAULT_LOCALE_PARAM_KEY,
](Copyable, ImplicitlyCopyable, Movable):
    """Zero-copy, compile-time-verified request translator combining schema-checked
    translations, pluralization, locale-aware reverse URL building, SEO alternate links,
    and HTTP localization response headers.
    """

    var _loc: Pointer[MerLocalizer, Self.o]
    var _canonical_lang: Optional[StaticString]

    def __init__(out self, loc: Pointer[MerLocalizer, Self.o]):
        self._loc = loc
        self._canonical_lang = canonicalize_schema_locale[Self.Schema](
            loc[].locale_name_span()
        )

    def lang(self) -> String:
        """Return canonical schema BCP 47 casing (e.g. `"fr-CA"`, `"en-US"`) when matched,
        else `self._loc[].locale_name()`.
        """
        if case .some(tag) = self._canonical_lang:
            return String(tag)
        return self._loc[].locale_name()

    def lang_static(self) -> Optional[StaticString]:
        """Return the zero-allocation canonical schema `StaticString` locale tag if matched.
        """
        return self._canonical_lang

    def is_lang(self, prefix: StaticString) -> Bool:
        """Case-insensitive BCP 47 subtag prefix check (`"fr"` matches `"fr"` and `"fr-CA"`, NOT `"fren"`).
        """
        var pb = prefix.as_bytes()
        var pn = len(pb)
        if pn == 0:
            return False
        var raw = self._loc[].locale_name_span().as_bytes()
        var n = len(raw)
        if n < pn:
            return False
        for i in range(pn):
            if ascii_lower_byte(raw[i]) != ascii_lower_byte(pb[i]):
                return False
        return n == pn or raw[pn] == UInt8(ord("-"))

    @inline(.always)
    def t[Key: StaticString](self) -> LocalizedMsg[Self.o]:
        """Fast 0-arg compile-time-verified `LocalizedMsg` avoiding variadic tuple construction.
        """
        assert_valid_i18n_call[Self.Schema, Key]()
        return LocalizedMsg[Self.o](self._loc, Key, Tuple[]())

    @inline(.always)
    def t[
        Key: StaticString, *Args: AnyType
    ](self, var *args: *Args) -> LocalizedMsg[Self.o, *Args] where (
        Args.all_conforms_to[Movable]() and Args.all_conforms_to[Deinitable]()
    ):
        """Build a zero-allocation compile-time-verified `LocalizedMsg` (`HtmlNode` + `Writable`).
        """
        assert_valid_i18n_call[Self.Schema, Key, *Args]()
        return LocalizedMsg[Self.o, *Args](
            self._loc, Key, Tuple[*Args](*args^)
        )

    @inline(.always)
    def str[Key: StaticString](self) -> String:
        """Render a 0-arg compile-time-verified translation immediately to an owned `String`.
        """
        assert_valid_i18n_call[Self.Schema, Key]()
        var msg = LocalizedMsg[Self.o](self._loc, Key, Tuple[]())
        return msg.to_string()

    @inline(.always)
    def str[
        Key: StaticString, *Args: AnyType
    ](self, var *args: *Args) -> String where (
        Args.all_conforms_to[Movable]() and Args.all_conforms_to[Deinitable]()
    ):
        """Render a compile-time-verified translation immediately to an owned `String`.
        """
        assert_valid_i18n_call[Self.Schema, Key, *Args]()
        var msg = LocalizedMsg[Self.o, *Args](
            self._loc, Key, Tuple[*Args](*args^)
        )
        return msg.to_string()

    @inline(.always)
    def plural[
        SingKey: StaticString,
        PlurKey: StaticString,
    ](self, count: Int) -> LocalizedPluralMsg[Self.o]:
        """Fast 0-extra-arg compile-time-verified `LocalizedPluralMsg`."""
        assert_valid_i18n_plural[Self.Schema, SingKey, PlurKey]()
        return LocalizedPluralMsg[Self.o](
            self._loc, SingKey, PlurKey, count, Tuple[]()
        )

    @inline(.always)
    def plural[
        SingKey: StaticString,
        PlurKey: StaticString,
        *ExtraArgs: AnyType,
    ](self, count: Int, var *extra_args: *ExtraArgs) -> LocalizedPluralMsg[
        Self.o, *ExtraArgs
    ] where (
        ExtraArgs.all_conforms_to[Movable]()
        and ExtraArgs.all_conforms_to[Deinitable]()
    ):
        """Build a zero-allocation compile-time-verified `LocalizedPluralMsg` selecting
        `SingKey` when `count == 1` else `PlurKey`.
        """
        assert_valid_i18n_plural[Self.Schema, SingKey, PlurKey, *ExtraArgs]()
        return LocalizedPluralMsg[Self.o, *ExtraArgs](
            self._loc,
            SingKey,
            PlurKey,
            count,
            Tuple[*ExtraArgs](*extra_args^),
        )

    def path[
        RouteName: StaticString,
        *Ps: RouteParamSpec,
    ](
        self,
        *params: *Ps,
        elements: List[String] = List[String](),
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
    ) -> String:
        """Build a compile-time-checked RFC 3986 path, auto-filling `{LocaleParam}` with `self.lang()`
        when declared by `RouteName` and not explicitly provided in `*params`.
        """
        assert_valid_route_params_with_pregenerated[
            Self.Cfg, RouteName, Self.LocaleParam, *Ps
        ]()
        comptime needs_lang = route_has_capture[
            Self.Cfg, RouteName, Self.LocaleParam
        ]() and not param_pack_has_key[Self.LocaleParam, *Ps]()
        var keys = List[String](capacity=len(Ps) + (1 if needs_lang else 0))
        var values = List[String](capacity=len(Ps) + (1 if needs_lang else 0))
        comptime if needs_lang:
            keys.append(String(Self.LocaleParam))
            values.append(self.lang())
        comptime for i in range(len(Ps)):
            keys.append(String(Ps[i].Key))
            values.append(params[i].param_value_string())
        comptime pat = active_route_full_pattern[
            Self.Cfg.ActionsType, RouteName
        ]()
        return url_build_pattern_path_infallible(
            pat, keys, values, elements, query, anchor
        )

    def path_for[
        RouteName: StaticString,
        *Ps: RouteParamSpec,
    ](
        self,
        target_locale: StringSpan,
        *params: *Ps,
        elements: List[String] = List[String](),
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
    ) -> String:
        """Build a compile-time-checked RFC 3986 path targeting `target_locale` for `{LocaleParam}`.
        """
        assert_valid_route_params_with_pregenerated[
            Self.Cfg, RouteName, Self.LocaleParam, *Ps
        ]()
        comptime needs_lang = route_has_capture[
            Self.Cfg, RouteName, Self.LocaleParam
        ]() and not param_pack_has_key[Self.LocaleParam, *Ps]()
        var keys = List[String](capacity=len(Ps) + (1 if needs_lang else 0))
        var values = List[String](capacity=len(Ps) + (1 if needs_lang else 0))
        comptime if needs_lang:
            keys.append(String(Self.LocaleParam))
            values.append(String(target_locale))
        else:
            _ = target_locale
        comptime for i in range(len(Ps)):
            keys.append(String(Ps[i].Key))
            values.append(params[i].param_value_string())
        comptime pat = active_route_full_pattern[
            Self.Cfg.ActionsType, RouteName
        ]()
        return url_build_pattern_path_infallible(
            pat, keys, values, elements, query, anchor
        )

    def switch_locale(
        self, current_path: StringSpan, target_locale: StringSpan
    ) -> String:
        """Replace the leading locale segment in `current_path` with `target_locale`,
        preserving `/rest...`, `?query`, and `#fragment`.
        """
        return replace_leading_locale_segment(current_path, target_locale)

    def apply_headers(self, var resp: MerResponse) -> MerResponse:
        """Set `content-language` to `self.lang()` and merge `Vary: Accept-Language` via `MerLocalizer`.
        """
        var out = self._loc[].apply_locale_headers(resp^)
        var canonical = self.lang()
        if canonical.byte_length() > 0:
            out = out^.set_header(String("content-language"), canonical)
        return out^

    def seo_alternate_links[
        orig_o: ImmOrigin, path_o: ImmOrigin
    ](
        self,
        origin: StringSpan[orig_o],
        current_path: StringSpan[path_o],
        default_locale: StaticString,
    ) -> SeoLocaleLinksNode[Self.Schema.LOCALE_COUNT, orig_o, path_o]:
        """Build a typed `effect_html` `<link rel="canonical">` + `<link rel="alternate" hreflang=...>` node.
        """
        return seo_locale_links[Self.Schema](
            origin, current_path, self.lang(), default_locale
        )


def make_translator[
    Schema: I18nSchema,
    Cfg: MerConfigSpec,
    LocaleParam: StaticString = DEFAULT_LOCALE_PARAM_KEY,
](loc: MerLocalizer) -> MerTranslator[Schema, Cfg, origin_of(loc), LocaleParam]:
    """Bind a zero-copy compile-time-verified `MerTranslator` over `loc` with route-aware URL helpers.
    """
    return MerTranslator[Schema, Cfg, origin_of(loc), LocaleParam](
        Pointer(to=loc)
    )


def make_translator[
    Schema: I18nSchema
](loc: MerLocalizer) -> MerTranslator[
    Schema, EmptyI18nRouteConfig, origin_of(loc), DEFAULT_LOCALE_PARAM_KEY
]:
    """Bind a zero-copy compile-time-verified `MerTranslator` over `loc` without a route config.
    """
    return MerTranslator[
        Schema, EmptyI18nRouteConfig, origin_of(loc), DEFAULT_LOCALE_PARAM_KEY
    ](Pointer(to=loc))
