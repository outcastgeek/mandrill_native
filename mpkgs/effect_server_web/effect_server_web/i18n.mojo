"""Reusable, effectful compile-time embedded JSON i18n bundle, pure-Mojo `comptime` `I18nCatalog`,
and locale negotiation.

- `native_build/i18n_locales.zig` validates `locales/*.json` (JSON shape + `{arg}` placeholder
  parity) and embeds pure `.rodata` data tables into `embedded_i18n_locales.o` (ZERO generated
  `.mojo` files).
- `I18nCatalog` declares BCP-47 culture hierarchies (cycle-free DAG validated at `comptime`),
  message keys, and `{placeholder}` contracts in 100% pure Mojo, conforming directly to
  `I18nSchema` and deriving `contracts()` + `culture_set()` with zero boilerplate.
- `EmbeddedLocaleBundle[CountSym, EntrySym, JsonSym]` loads all embedded translations directly into
  `effect_server_web`'s BCP-47 `CatalogRuntime` (`load_into_catalog`) with zero runtime JSON
  parsing, and optionally serves raw `GET` / `HEAD /i18n/<lang>.json` zero-copy from `.rodata`
  (`serve_json_effect`, supporting `ETag`, `If-None-Match` -> `304`, and `Cache-Control`).
- `resolve_request_locale` applies the canonical `?lang=` -> `lang` cookie -> `Accept-Language` ->
  default resolution chain and pins an immutable `PinnedCatalog` generation for the request.
"""

from std.builtin.variadics import _MLIR
from std.collections.string import StringSpan
from std.ffi import c_size_t, external_call
from effect import (
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    HasMemory,
    MemoryError,
    PreparedMemory,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.encoding.owned import EncodingBytes
from effect.schema.owned_writer import JsonWriter
from effect.schema.writer_state import JsonWriterPolicy
from asgi import (
    ASGI_BYTES_STATIC,
    AsgiBytes,
    AsgiError,
    AsgiScope,
    CAsgiSlice,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HeaderBuf,
    asgi_send_http_complete,
)
from .errors import WEB_ERR_LOCALIZATION, WEB_ERR_MEMORY, WebError
from ._http_util import (
    ascii_lower_byte,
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
    CultureParentEdge,
    CultureSet,
    MessageContract,
    PinnedCatalog,
    RawCatalogMessage,
    TemplateArg,
    TemplateArgLookup,
    is_valid_bcp47_tag,
)


trait I18nSchema:
    """Compile-time i18n schema contract implemented by pure-Mojo `I18nCatalog` definitions.
    """

    comptime LOCALE_COUNT: Int

    @staticmethod
    def has_key(key: StaticString) -> Bool:
        ...

    @staticmethod
    def arg_count(key: StaticString) -> Int:
        ...

    @staticmethod
    def has_arg(key: StaticString, arg: StaticString) -> Bool:
        ...

    @staticmethod
    def locale_at(index: Int) -> StaticString:
        ...


# ---------------------------------------------------------------------------
# Pure-Mojo Comptime `I18nCatalog` Builder (Zero Zig Codegen)
# ---------------------------------------------------------------------------


def _static_eq_ci(a: StaticString, b: StaticString) -> Bool:
    var ab = a.as_bytes()
    var bb = b.as_bytes()
    if len(ab) != len(bb):
        return False
    for i in range(len(ab)):
        if ascii_lower_byte(ab[i]) != ascii_lower_byte(bb[i]):
            return False
    return True


def _nonempty_arg_count(
    a0: StaticString, a1: StaticString, a2: StaticString, a3: StaticString
) -> Int:
    var n = 0
    if len(a0.as_bytes()) > 0:
        n += 1
    if len(a1.as_bytes()) > 0:
        n += 1
    if len(a2.as_bytes()) > 0:
        n += 1
    if len(a3.as_bytes()) > 0:
        n += 1
    return n


def _has_duplicate_arg_names(
    a0: StaticString, a1: StaticString, a2: StaticString, a3: StaticString
) -> Bool:
    if len(a0.as_bytes()) > 0 and (
        (len(a1.as_bytes()) > 0 and a0 == a1)
        or (len(a2.as_bytes()) > 0 and a0 == a2)
        or (len(a3.as_bytes()) > 0 and a0 == a3)
    ):
        return True
    if len(a1.as_bytes()) > 0 and (
        (len(a2.as_bytes()) > 0 and a1 == a2)
        or (len(a3.as_bytes()) > 0 and a1 == a3)
    ):
        return True
    if len(a2.as_bytes()) > 0 and len(a3.as_bytes()) > 0 and a2 == a3:
        return True
    return False


trait LocaleDeclSpec:
    comptime Tag: StaticString
    comptime Parent: StaticString


struct LocaleDecl[
    TagParam: StaticString, ParentParam: StaticString = StaticString("")
](Copyable, ImplicitlyCopyable, LocaleDeclSpec, Movable):
    comptime Tag: StaticString = Self.TagParam
    comptime Parent: StaticString = Self.ParentParam


trait LocaleDeclList:
    comptime Count: Int

    @staticmethod
    def locale_types() -> _MLIR.KGENParamListType[LocaleDeclSpec]:
        ...


struct EmptyLocaleDecls(Copyable, ImplicitlyCopyable, LocaleDeclList, Movable):
    comptime Count: Int = 0

    @staticmethod
    def locale_types() -> _MLIR.KGENParamListType[LocaleDeclSpec]:
        return TypeList.of[Trait=LocaleDeclSpec]().values


struct PushLocaleDecl[
    Base: LocaleDeclList, Tag: StaticString, Parent: StaticString
](Copyable, ImplicitlyCopyable, LocaleDeclList, Movable):
    comptime Count: Int = Self.Base.Count + 1
    comptime Items = TypeList._concat[
        Self.Base.locale_types(),
        TypeList.of[
            Trait=LocaleDeclSpec, LocaleDecl[Self.Tag, Self.Parent]
        ]().values,
    ]()

    @staticmethod
    def locale_types() -> _MLIR.KGENParamListType[LocaleDeclSpec]:
        return Self.Items.values


struct ConcatLocaleDecls[A: LocaleDeclList, B: LocaleDeclList](
    Copyable, ImplicitlyCopyable, LocaleDeclList, Movable
):
    comptime Count: Int = Self.A.Count + Self.B.Count
    comptime Items = TypeList._concat[
        Self.A.locale_types(),
        Self.B.locale_types(),
    ]()

    @staticmethod
    def locale_types() -> _MLIR.KGENParamListType[LocaleDeclSpec]:
        return Self.Items.values


trait MsgDeclSpec:
    comptime Key: StaticString
    comptime ArgCount: Int

    @staticmethod
    def has_arg(arg: StaticString) -> Bool:
        ...

    @staticmethod
    def has_arg_span(arg: StringSpan) -> Bool:
        ...

    @staticmethod
    def append_args(mut out: List[String]):
        ...


struct MsgDecl[
    KeyParam: StaticString,
    A0: StaticString = StaticString(""),
    A1: StaticString = StaticString(""),
    A2: StaticString = StaticString(""),
    A3: StaticString = StaticString(""),
](Copyable, ImplicitlyCopyable, Movable, MsgDeclSpec):
    comptime Key: StaticString = Self.KeyParam
    comptime ArgCount: Int = _nonempty_arg_count(
        Self.A0, Self.A1, Self.A2, Self.A3
    )

    @staticmethod
    def has_arg(arg: StaticString) -> Bool:
        if len(arg.as_bytes()) == 0:
            return False
        if len(Self.A0.as_bytes()) > 0 and arg == Self.A0:
            return True
        if len(Self.A1.as_bytes()) > 0 and arg == Self.A1:
            return True
        if len(Self.A2.as_bytes()) > 0 and arg == Self.A2:
            return True
        if len(Self.A3.as_bytes()) > 0 and arg == Self.A3:
            return True
        return False

    @staticmethod
    def has_arg_span(arg: StringSpan) -> Bool:
        if len(arg.as_bytes()) == 0:
            return False
        if len(Self.A0.as_bytes()) > 0 and span_eq_str(
            arg, StringSpan(Self.A0)
        ):
            return True
        if len(Self.A1.as_bytes()) > 0 and span_eq_str(
            arg, StringSpan(Self.A1)
        ):
            return True
        if len(Self.A2.as_bytes()) > 0 and span_eq_str(
            arg, StringSpan(Self.A2)
        ):
            return True
        if len(Self.A3.as_bytes()) > 0 and span_eq_str(
            arg, StringSpan(Self.A3)
        ):
            return True
        return False

    @staticmethod
    def append_args(mut out: List[String]):
        comptime if len(Self.A0.as_bytes()) > 0:
            out.append(String(Self.A0))
        comptime if len(Self.A1.as_bytes()) > 0:
            out.append(String(Self.A1))
        comptime if len(Self.A2.as_bytes()) > 0:
            out.append(String(Self.A2))
        comptime if len(Self.A3.as_bytes()) > 0:
            out.append(String(Self.A3))


trait MsgDeclList:
    comptime Count: Int

    @staticmethod
    def msg_types() -> _MLIR.KGENParamListType[MsgDeclSpec]:
        ...


struct EmptyMsgDecls(Copyable, ImplicitlyCopyable, Movable, MsgDeclList):
    comptime Count: Int = 0

    @staticmethod
    def msg_types() -> _MLIR.KGENParamListType[MsgDeclSpec]:
        return TypeList.of[Trait=MsgDeclSpec]().values


struct PushMsgDecl[
    Base: MsgDeclList,
    Key: StaticString,
    A0: StaticString = StaticString(""),
    A1: StaticString = StaticString(""),
    A2: StaticString = StaticString(""),
    A3: StaticString = StaticString(""),
](Copyable, ImplicitlyCopyable, Movable, MsgDeclList):
    comptime Count: Int = Self.Base.Count + 1
    comptime Items = TypeList._concat[
        Self.Base.msg_types(),
        TypeList.of[
            Trait=MsgDeclSpec,
            MsgDecl[Self.Key, Self.A0, Self.A1, Self.A2, Self.A3],
        ]().values,
    ]()

    @staticmethod
    def msg_types() -> _MLIR.KGENParamListType[MsgDeclSpec]:
        return Self.Items.values


struct ConcatMsgDecls[A: MsgDeclList, B: MsgDeclList](
    Copyable, ImplicitlyCopyable, Movable, MsgDeclList
):
    comptime Count: Int = Self.A.Count + Self.B.Count
    comptime Items = TypeList._concat[
        Self.A.msg_types(),
        Self.B.msg_types(),
    ]()

    @staticmethod
    def msg_types() -> _MLIR.KGENParamListType[MsgDeclSpec]:
        return Self.Items.values


struct I18nCatalog[
    Locales: LocaleDeclList = EmptyLocaleDecls,
    Msgs: MsgDeclList = EmptyMsgDecls,
](Copyable, I18nSchema, ImplicitlyCopyable, Movable):
    """100% pure-Mojo `comptime` i18n catalog & BCP-47 culture schema builder.

    Validates BCP-47 tags, cycle-free parent fallback DAG edges, unique keys, and
    placeholder argument sets at `comptime`, conforms directly to `I18nSchema`, and
    derives `CultureSet` and `List[MessageContract]` without any code generation.
    """

    comptime LOCALE_COUNT: Int = Self.Locales.Count
    comptime MSG_COUNT: Int = Self.Msgs.Count

    def __init__(out self):
        pass

    @staticmethod
    def has_locale(tag: StaticString) -> Bool:
        comptime items = TypeList[
            Trait=LocaleDeclSpec, Self.Locales.locale_types()
        ]()
        comptime for i in range(len(items)):
            if _static_eq_ci(items[i].Tag, tag):
                return True
        return False

    @staticmethod
    def has_key(key: StaticString) -> Bool:
        comptime items = TypeList[Trait=MsgDeclSpec, Self.Msgs.msg_types()]()
        comptime for i in range(len(items)):
            if items[i].Key == key:
                return True
        return False

    @staticmethod
    def arg_count(key: StaticString) -> Int:
        comptime items = TypeList[Trait=MsgDeclSpec, Self.Msgs.msg_types()]()
        comptime for i in range(len(items)):
            if items[i].Key == key:
                return items[i].ArgCount
        return 0

    @staticmethod
    def has_arg(key: StaticString, arg: StaticString) -> Bool:
        comptime items = TypeList[Trait=MsgDeclSpec, Self.Msgs.msg_types()]()
        comptime for i in range(len(items)):
            if items[i].Key == key:
                return items[i].has_arg(arg)
        return False

    @staticmethod
    def has_arg_span(key: StaticString, arg: StringSpan) -> Bool:
        comptime items = TypeList[Trait=MsgDeclSpec, Self.Msgs.msg_types()]()
        comptime for i in range(len(items)):
            if items[i].Key == key:
                return items[i].has_arg_span(arg)
        return False

    @staticmethod
    def is_valid_template(key: StaticString, template: StaticString) -> Bool:
        """Comptime-callable validator checking `{placeholder}` syntax and contract membership.
        """
        if not Self.has_key(key):
            return False
        var b = template.as_bytes()
        var n = len(b)
        var i = 0
        while i < n:
            var c = b[i]
            if c == UInt8(ord("{")):
                if i + 1 < n and b[i + 1] == UInt8(ord("{")):
                    i += 2
                    continue
                var start = i + 1
                var end = start
                while end < n and b[end] != UInt8(ord("}")):
                    if b[end] == UInt8(ord("{")):
                        return False
                    end += 1
                if end >= n or end == start:
                    return False
                var ph_span = StringSpan(unsafe_from_utf8=b[start:end])
                if not Self.has_arg_span(key, ph_span):
                    return False
                i = end + 1
            elif c == UInt8(ord("}")):
                if i + 1 < n and b[i + 1] == UInt8(ord("}")):
                    i += 2
                    continue
                return False
            else:
                i += 1
        return True

    @staticmethod
    def locale_at(index: Int) -> StaticString:
        comptime items = TypeList[
            Trait=LocaleDeclSpec, Self.Locales.locale_types()
        ]()
        comptime for i in range(len(items)):
            if index == i:
                return items[i].Tag
        return StaticString("")

    def locale[
        Tag: StaticString, parent: StaticString = StaticString("")
    ](self) -> I18nCatalog[
        PushLocaleDecl[Self.Locales, Tag, parent], Self.Msgs
    ]:
        """Declare a BCP-47 locale tag and optional parent edge (first locale is root fallback).
        """
        comptime assert is_valid_bcp47_tag(
            Tag
        ), "I18nCatalog.locale requires a valid RFC 5646 / BCP-47 tag"
        comptime assert not Self.has_locale(
            Tag
        ), "I18nCatalog.locale duplicate BCP-47 locale tag"
        comptime if Self.Locales.Count == 0:
            comptime assert len(parent.as_bytes()) == 0, (
                "First locale in I18nCatalog is the root fallback and cannot"
                " specify a parent"
            )
        elif len(parent.as_bytes()) > 0:
            comptime assert Self.has_locale(parent), (
                "I18nCatalog.locale parent must be declared earlier (guarantees"
                " a cycle-free fallback DAG)"
            )
        return I18nCatalog[
            PushLocaleDecl[Self.Locales, Tag, parent], Self.Msgs
        ]()

    def msg[
        Key: StaticString,
        A0: StaticString = StaticString(""),
        A1: StaticString = StaticString(""),
        A2: StaticString = StaticString(""),
        A3: StaticString = StaticString(""),
    ](self) -> I18nCatalog[
        Self.Locales, PushMsgDecl[Self.Msgs, Key, A0, A1, A2, A3]
    ]:
        """Declare a message key and its 0..4 required `{placeholder}` names."""
        comptime assert (
            len(Key.as_bytes()) > 0
        ), "I18nCatalog.msg key must be non-empty"
        comptime assert not Self.has_key(
            Key
        ), "I18nCatalog.msg duplicate message key"
        comptime assert not _has_duplicate_arg_names(
            A0, A1, A2, A3
        ), "I18nCatalog.msg duplicate placeholder argument name"
        return I18nCatalog[
            Self.Locales, PushMsgDecl[Self.Msgs, Key, A0, A1, A2, A3]
        ]()

    def include[
        OtherLocales: LocaleDeclList, OtherMsgs: MsgDeclList
    ](self, other: I18nCatalog[OtherLocales, OtherMsgs]) -> I18nCatalog[
        ConcatLocaleDecls[Self.Locales, OtherLocales],
        ConcatMsgDecls[Self.Msgs, OtherMsgs],
    ]:
        """Merge a modular sub-catalog into this catalog, rejecting duplicates at comptime.
        """
        _ = other
        comptime other_locs = TypeList[
            Trait=LocaleDeclSpec, OtherLocales.locale_types()
        ]()
        comptime for i in range(len(other_locs)):
            comptime assert not Self.has_locale(
                other_locs[i].Tag
            ), "I18nCatalog.include duplicate BCP-47 locale tag"
        comptime other_msgs = TypeList[
            Trait=MsgDeclSpec, OtherMsgs.msg_types()
        ]()
        comptime for i in range(len(other_msgs)):
            comptime assert not Self.has_key(
                other_msgs[i].Key
            ), "I18nCatalog.include duplicate message key"
        return I18nCatalog[
            ConcatLocaleDecls[Self.Locales, OtherLocales],
            ConcatMsgDecls[Self.Msgs, OtherMsgs],
        ]()

    @staticmethod
    def key[Key: StaticString]() -> StaticString:
        """Compile-time validated message key lookup."""
        comptime assert Self.has_key(
            Key
        ), "I18nCatalog.key references an undeclared message key"
        return Key

    @staticmethod
    def contracts() raises WebError -> List[MessageContract]:
        """Build the exact `List[MessageContract]` directly from declared catalog keys.
        """
        comptime items = TypeList[Trait=MsgDeclSpec, Self.Msgs.msg_types()]()
        var out = List[MessageContract](capacity=len(items))
        comptime for i in range(len(items)):
            var args = List[String](capacity=items[i].ArgCount)
            items[i].append_args(args)
            out.append(MessageContract(String(items[i].Key), args^))
        return out^

    @staticmethod
    def culture_set() raises WebError -> CultureSet:
        """Build the validated BCP-47 `CultureSet` DAG directly from declared locales.
        """
        comptime items = TypeList[
            Trait=LocaleDeclSpec, Self.Locales.locale_types()
        ]()
        comptime assert (
            len(items) > 0
        ), "I18nCatalog.culture_set requires at least one declared locale"
        var supported = List[CultureId](capacity=len(items))
        var edges = List[CultureParentEdge]()
        comptime for i in range(len(items)):
            var cid = CultureId.parse(StringSpan(items[i].Tag))
            supported.append(cid.copy())
            comptime if len(items[i].Parent.as_bytes()) > 0:
                var pid = CultureId.parse(StringSpan(items[i].Parent))
                edges.append(CultureParentEdge(cid^, pid^))
        var fallback = CultureId.parse(StringSpan(items[0].Tag))
        return CultureSet(supported^, edges^, fallback^)

    @staticmethod
    def locale_tags() -> List[StaticString]:
        """Return all declared BCP-47 locale tags in declaration order."""
        comptime items = TypeList[
            Trait=LocaleDeclSpec, Self.Locales.locale_types()
        ]()
        var out = List[StaticString](capacity=len(items))
        comptime for i in range(len(items)):
            out.append(items[i].Tag)
        return out^


trait HasLocaleCatalog(HasMemory):
    """Supplies the consumer's hot-reloadable BCP-47 `CatalogRuntime` inside `R`.
    """

    def locale_catalog(ref self) -> ref[self] CatalogRuntime:
        ...


trait LocaleEntrySpec:
    comptime Locale: StaticString
    comptime Key: StaticString
    comptime Template: StaticString


struct LocaleEntry[
    LocaleParam: StaticString,
    KeyParam: StaticString,
    TemplateParam: StaticString,
](Copyable, ImplicitlyCopyable, LocaleEntrySpec, Movable):
    comptime Locale: StaticString = Self.LocaleParam
    comptime Key: StaticString = Self.KeyParam
    comptime Template: StaticString = Self.TemplateParam


trait LocaleEntryList:
    comptime Count: Int

    @staticmethod
    def entry_types() -> _MLIR.KGENParamListType[LocaleEntrySpec]:
        ...


struct EmptyLocaleEntries(
    Copyable, ImplicitlyCopyable, LocaleEntryList, Movable
):
    comptime Count: Int = 0

    @staticmethod
    def entry_types() -> _MLIR.KGENParamListType[LocaleEntrySpec]:
        return TypeList.of[Trait=LocaleEntrySpec]().values


struct PushLocaleEntry[
    Base: LocaleEntryList,
    Locale: StaticString,
    Key: StaticString,
    Template: StaticString,
](Copyable, ImplicitlyCopyable, LocaleEntryList, Movable):
    comptime Count: Int = Self.Base.Count + 1
    comptime Items = TypeList._concat[
        Self.Base.entry_types(),
        TypeList.of[
            Trait=LocaleEntrySpec,
            LocaleEntry[Self.Locale, Self.Key, Self.Template],
        ]().values,
    ]()

    @staticmethod
    def entry_types() -> _MLIR.KGENParamListType[LocaleEntrySpec]:
        return Self.Items.values


struct ConcatLocaleEntries[A: LocaleEntryList, B: LocaleEntryList](
    Copyable, ImplicitlyCopyable, LocaleEntryList, Movable
):
    comptime Count: Int = Self.A.Count + Self.B.Count
    comptime Items = TypeList._concat[
        Self.A.entry_types(),
        Self.B.entry_types(),
    ]()

    @staticmethod
    def entry_types() -> _MLIR.KGENParamListType[LocaleEntrySpec]:
        return Self.Items.values


# Exact JSON nesting depth for flat `{"key": "template"}` locale JSON maps.
comptime _LOCALE_JSON_OBJECT_DEPTH = 2


@fieldwise_init
struct _LoadCatalogCap(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var limits: CatalogLimits
    var retained_versions: Int
    var reload_waiters: Int

    @staticmethod
    def audit_capture():
        pass


struct _EncodeLocaleJsonCap(Movable, UnsafeAuditedCapture):
    var lang: String
    var max_bytes: Int

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, var lang: String, max_bytes: Int):
        self.lang = lang^
        self.max_bytes = max_bytes


struct _ServeStaticJsonCap(Movable, UnsafeAuditedCapture):
    var lang: String
    var is_head: Bool
    var policy: I18nJsonPolicy
    var max_bytes: Int

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var lang: String,
        is_head: Bool,
        policy: I18nJsonPolicy,
        max_bytes: Int,
    ):
        self.lang = lang^
        self.is_head = is_head
        self.policy = policy
        self.max_bytes = max_bytes


@fieldwise_init
struct _ServeStaticJsonReplyCap(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var cache_control: StaticString

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct _ResolveLocaleCap(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var query_key: StaticString
    var cookie_key: StaticString

    @staticmethod
    def audit_capture():
        pass


struct StaticLocaleBundle[
    Locales: LocaleDeclList,
    Msgs: MsgDeclList,
    Entries: LocaleEntryList = EmptyLocaleEntries,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """0-byte pure-Mojo `comptime` `.rodata` translation bundle & first-class `Effect[A, E, R]` source.

    Zero Zig codegen, zero C `.rodata` shims, zero `external_call`, zero global-heap `List` storage:
    - Every `.add[Locale, Key, Template]()` validates locale membership, key membership,
      brace syntax, placeholder contract parity, and uniqueness at **Mojo `comptime`**.
    - All runtime allocations (`load_catalog_effect`, `encode_locale_json_effect`,
      `serve_json_effect`) draw strictly from the consumer's pre-allocated regional budgets in `R`.
    """

    comptime Catalog = I18nCatalog[Self.Locales, Self.Msgs]
    comptime ENTRY_COUNT: Int = Self.Entries.Count

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        pass

    @staticmethod
    def has_entry(locale: StaticString, key: StaticString) -> Bool:
        comptime items = TypeList[
            Trait=LocaleEntrySpec, Self.Entries.entry_types()
        ]()
        comptime for i in range(len(items)):
            if _static_eq_ci(items[i].Locale, locale) and items[i].Key == key:
                return True
        return False

    def add[
        Locale: StaticString,
        Key: StaticString,
        TemplateText: StaticString,
    ](self) -> StaticLocaleBundle[
        Self.Locales,
        Self.Msgs,
        PushLocaleEntry[Self.Entries, Locale, Key, TemplateText],
    ]:
        """Register one native Mojo `.rodata` `StaticString` translation, validated at `comptime`.
        """
        comptime assert Self.Catalog.has_locale(
            Locale
        ), "StaticLocaleBundle.add: locale is not declared in I18nCatalog"
        comptime assert Self.Catalog.has_key(
            Key
        ), "StaticLocaleBundle.add: key is not declared in I18nCatalog"
        comptime assert not Self.has_entry(
            Locale, Key
        ), "StaticLocaleBundle.add: duplicate (locale, key) translation entry"
        comptime assert Self.Catalog.is_valid_template(Key, TemplateText), (
            "StaticLocaleBundle.add: template has invalid braces or undeclared"
            " placeholder(s)"
        )
        return StaticLocaleBundle[
            Self.Locales,
            Self.Msgs,
            PushLocaleEntry[Self.Entries, Locale, Key, TemplateText],
        ]()

    def include[
        OtherEntries: LocaleEntryList
    ](
        self,
        other: StaticLocaleBundle[Self.Locales, Self.Msgs, OtherEntries],
    ) -> StaticLocaleBundle[
        Self.Locales,
        Self.Msgs,
        ConcatLocaleEntries[Self.Entries, OtherEntries],
    ]:
        """Compose another pure-Mojo `StaticLocaleBundle` over the same `I18nCatalog` at `comptime`.
        """
        _ = other
        comptime other_items = TypeList[
            Trait=LocaleEntrySpec, OtherEntries.entry_types()
        ]()
        comptime for i in range(len(other_items)):
            comptime assert not Self.has_entry(
                other_items[i].Locale, other_items[i].Key
            ), "StaticLocaleBundle.include: duplicate (locale, key) entry"
        return StaticLocaleBundle[
            Self.Locales,
            Self.Msgs,
            ConcatLocaleEntries[Self.Entries, OtherEntries],
        ]()

    @staticmethod
    def to_raw_messages() raises WebError -> List[RawCatalogMessage]:
        """Materialize all pure-Mojo `.rodata` entries as `List[RawCatalogMessage]` for `CatalogRuntime`.
        """
        comptime items = TypeList[
            Trait=LocaleEntrySpec, Self.Entries.entry_types()
        ]()
        var out = List[RawCatalogMessage](capacity=len(items))
        comptime for i in range(len(items)):
            var cid = CultureId.parse(StringSpan(items[i].Locale))
            out.append(
                RawCatalogMessage(
                    cid^, String(items[i].Key), String(items[i].Template)
                )
            )
        return out^

    @staticmethod
    def has_locale_entries(lang: StringSpan) -> Bool:
        """Return `True` if at least one `.rodata` entry matches `lang` (case-insensitive BCP-47).
        """
        var lb = lang.as_bytes()
        if len(lb) == 0:
            return False
        comptime items = TypeList[
            Trait=LocaleEntrySpec, Self.Entries.entry_types()
        ]()
        comptime for i in range(len(items)):
            var eb = items[i].Locale.as_bytes()
            if len(eb) == len(lb):
                var same = True
                for j in range(len(lb)):
                    if ascii_lower_byte(eb[j]) != ascii_lower_byte(lb[j]):
                        same = False
                        break
                if same:
                    return True
        return False

    @staticmethod
    def encode_locale_json(
        lang: StringSpan,
        control_memory: PreparedMemory,
        max_bytes: Int,
    ) raises WebError -> EncodingBytes:
        """Encode all `.rodata` entries for `lang` as RFC 8259 JSON via `effect.schema.JsonWriter`.
        """
        var lb = lang.as_bytes()
        comptime items = TypeList[
            Trait=LocaleEntrySpec, Self.Entries.entry_types()
        ]()
        try:
            var writer = JsonWriter.new(
                JsonWriterPolicy(max_bytes, _LOCALE_JSON_OBJECT_DEPTH),
                control_memory,
            )
            writer.begin_object()
            comptime for i in range(len(items)):
                var eb = items[i].Locale.as_bytes()
                if len(eb) == len(lb):
                    var same = True
                    for j in range(len(lb)):
                        if ascii_lower_byte(eb[j]) != ascii_lower_byte(lb[j]):
                            same = False
                            break
                    if same:
                        writer.property(StringSpan(items[i].Key))
                        writer.string(StringSpan(items[i].Template))
            writer.end_object()
            return writer^.finish()
        except issue:
            if case .some(mem_err) = issue.memory:
                raise WebError.memory(mem_err)
            raise WebError.metadata(
                String("StaticLocaleBundle JSON encode failed")
            )

    @staticmethod
    def _load_catalog_step[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        map_web_err: def(var WebError) thin -> E,
    ](var cap: _LoadCatalogCap, mut env: R) -> Exit[CatalogRuntime, E]:
        try:
            var cs = Self.Catalog.culture_set()
            var contracts = Self.Catalog.contracts()
            var raw = Self.to_raw_messages()
            var rt = CatalogRuntime.create(
                env.memory(),
                cs^,
                cap.limits,
                contracts^,
                raw,
                cap.retained_versions,
                cap.reload_waiters,
            )
            return Exit[CatalogRuntime, E].success(rt^)
        except web_err:
            return Exit[CatalogRuntime, E].failure(
                FailureReason[E].expected(map_web_err(web_err^))
            )

    def load_catalog_effect[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        map_web_err: def(var WebError) thin -> E,
    ](
        self,
        c: EffectConstruction[E, R],
        limits: CatalogLimits,
        retained_versions: Int,
        reload_waiters: Int,
    ) -> Effect[CatalogRuntime, E, R]:
        """Effectfully construct `CatalogRuntime` drawing all memory from `env.memory()` in `R`.
        """
        return Effect[CatalogRuntime, E, R].leaf_once_reason_with_storage[
            _LoadCatalogCap,
            Self._load_catalog_step[E, R, map_web_err],
        ](c, _LoadCatalogCap(limits, retained_versions, reload_waiters))

    @staticmethod
    def _encode_json_step[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        map_web_err: def(var WebError) thin -> E,
    ](var cap: _EncodeLocaleJsonCap, mut env: R) -> Exit[EncodingBytes, E]:
        try:
            var encoded = Self.encode_locale_json(
                StringSpan(cap.lang), env.memory(), cap.max_bytes
            )
            return Exit[EncodingBytes, E].success(encoded^)
        except web_err:
            return Exit[EncodingBytes, E].failure(
                FailureReason[E].expected(map_web_err(web_err^))
            )

    def encode_locale_json_effect[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        map_web_err: def(var WebError) thin -> E,
    ](
        self,
        c: EffectConstruction[E, R],
        lang: StringSpan,
        max_bytes: Int,
    ) -> Effect[EncodingBytes, E, R]:
        """Effectfully encode `<lang>.json` via `effect.schema.JsonWriter` funded by `env.memory()` in `R`.
        """
        return Effect[EncodingBytes, E, R].leaf_once_reason_with_storage[
            _EncodeLocaleJsonCap,
            Self._encode_json_step[E, R, map_web_err],
        ](c, _EncodeLocaleJsonCap(String(lang), max_bytes))

    @staticmethod
    def _build_json_bytes_step[
        E: Movable & Deinitable,
        R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
        map_web_err: def(var WebError) thin -> E,
    ](var cap: _ServeStaticJsonCap, mut env: R) -> Exit[AsgiBytes, E]:
        if cap.is_head:
            return Exit[AsgiBytes, E].success(AsgiBytes.empty())
        var encoded: EncodingBytes
        try:
            encoded = Self.encode_locale_json(
                StringSpan(cap.lang), env.memory(), cap.max_bytes
            )
        except web_err:
            return Exit[AsgiBytes, E].failure(
                FailureReason[E].expected(map_web_err(web_err^))
            )
        try:
            var body = AsgiBytes.copy_from_bytes(
                env.asgi_payload_allocator(), encoded.as_slice()
            )
            return Exit[AsgiBytes, E].success(body^)
        except mem_err:
            return Exit[AsgiBytes, E].failure(
                FailureReason[E].expected(map_web_err(WebError.memory(mem_err)))
            )

    @staticmethod
    def _send_json_bytes_step[
        E: Movable & Deinitable,
        R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
        map_asgi_err: def(AsgiError) thin -> E,
        on_mem: def(MemoryError) thin -> E,
    ](
        var cap: _ServeStaticJsonReplyCap, var body: AsgiBytes, mut env: R
    ) -> Effect[NoneType, E, R]:
        var c: EffectConstruction[E, R]
        try:
            c = EffectConstruction[E, R](env.memory().try_clone(), on_mem)
        except mem_err:
            _ = body^
            return Effect[NoneType, E, R].refused(mem_err^, on_mem)
        var ok_hdrs = HeaderBuf[2]()
        _ = ok_hdrs.push_static[
            "content-type", "application/json; charset=utf-8"
        ]()
        _ = ok_hdrs.push_raw(
            CAsgiSlice.from_static("cache-control"),
            CAsgiSlice.from_static(cap.cache_control),
        )
        return asgi_send_http_complete[E, R, 2](
            c, map_asgi_err, UInt16(200), ok_hdrs, body^
        )

    @staticmethod
    def matches_scope(scope: AsgiScope, policy: I18nJsonPolicy) -> Bool:
        """Return `True` when the incoming HTTP request targets `<policy.url_prefix>...`.
        """
        if not scope.is_http():
            return False
        return scope.path_starts_with(policy.url_prefix)

    def serve_json_effect[
        E: Movable & Deinitable,
        R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
        map_asgi_err: def(AsgiError) thin -> E,
        map_web_err: def(var WebError) thin -> E,
        on_mem: def(MemoryError) thin -> E,
    ](
        self,
        c: EffectConstruction[E, R],
        scope: AsgiScope,
        policy: I18nJsonPolicy,
        max_bytes: Int,
    ) -> Effect[NoneType, E, R]:
        """Serve `GET` / `HEAD /i18n/<lang>.json` as pure `Effect[NoneType, E, R]` funded strictly by `R`.

        Draws `JsonWriter` scratch memory from `env.memory()` (`HasMemory`) and outbound HTTP body
        bytes from `env.asgi_payload_allocator()` (`HasAsgiPayloadMemory`) — zero Zig, zero outside-`R` budgets.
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
                map_asgi_err,
                UInt16(405),
                allow_hdrs,
                AsgiBytes.from_static("method not allowed"),
            )

        var pb = scope.path_bytes()
        var prefix_len = len(policy.url_prefix.as_bytes())
        var suffix_len = 5  # ".json"
        if len(pb) <= prefix_len + suffix_len:
            return Self._not_found[E, R, map_asgi_err](c)
        var tail = StringSpan(
            unsafe_from_utf8=pb[len(pb) - suffix_len : len(pb)]
        )
        if not span_eq_str(tail, StringSpan(".json")):
            return Self._not_found[E, R, map_asgi_err](c)
        var lang_span = StringSpan(
            unsafe_from_utf8=pb[prefix_len : len(pb) - suffix_len]
        )
        if not Self.has_locale_entries(lang_span):
            return Self._not_found[E, R, map_asgi_err](c)

        var build_eff = Effect[AsgiBytes, E, R].leaf_once_reason_with_storage[
            _ServeStaticJsonCap,
            Self._build_json_bytes_step[E, R, map_web_err],
        ](c, _ServeStaticJsonCap(String(lang_span), is_head, policy, max_bytes))
        return build_eff^.flat_map_once_with_storage[
            _ServeStaticJsonReplyCap,
            NoneType,
            Self._send_json_bytes_step[E, R, map_asgi_err, on_mem],
        ](c, _ServeStaticJsonReplyCap(policy.cache_control))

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
            AsgiBytes.from_static("not found"),
        )


def static_locale_bundle[
    Locales: LocaleDeclList,
    Msgs: MsgDeclList,
](
    catalog: I18nCatalog[Locales, Msgs],
) -> StaticLocaleBundle[
    Locales, Msgs, EmptyLocaleEntries
]:
    """Construct a 0-byte `comptime` `StaticLocaleBundle` bound to `catalog` (zero Zig, zero heap).
    """
    _ = catalog
    return StaticLocaleBundle[Locales, Msgs, EmptyLocaleEntries]()


def _resolve_request_locale_step[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasLocaleCatalog & Deinitable,
    map_web_err: def(var WebError) thin -> E,
](var cap: _ResolveLocaleCap, mut env: R) -> Exit[ResolvedLocale, E]:
    guard case .some(conn) = env.asgi_connection() else:
        return Exit[ResolvedLocale, E].failure(
            FailureReason[E].expected(
                map_web_err(
                    WebError.localization(
                        String(
                            "resolve_request_locale_effect requires an active"
                            " ASGI connection in R"
                        )
                    )
                )
            )
        )
    try:
        var resolved = resolve_request_locale(
            conn.scope(), env.locale_catalog(), cap.query_key, cap.cookie_key
        )
        return Exit[ResolvedLocale, E].success(resolved^)
    except web_err:
        return Exit[ResolvedLocale, E].failure(
            FailureReason[E].expected(map_web_err(web_err^))
        )


def resolve_request_locale_effect[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasLocaleCatalog & Deinitable,
    map_web_err: def(var WebError) thin -> E,
](
    c: EffectConstruction[E, R],
    query_key: StaticString,
    cookie_key: StaticString,
) -> Effect[ResolvedLocale, E, R]:
    """Effectfully resolve and pin a request-scoped `ResolvedLocale` using `R`'s ASGI connection and `CatalogRuntime`.
    """
    return Effect[ResolvedLocale, E, R].leaf_once_reason_with_storage[
        _ResolveLocaleCap,
        _resolve_request_locale_step[E, R, map_web_err],
    ](c, _ResolveLocaleCap(query_key, cookie_key))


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

    def format_static_into[
        W: Writer
    ](self, key: StringSpan, mut out: W) raises WebError:
        """Stream a zero-argument translation directly into `out` with zero heap allocations.

        Falls back to writing `key` only on `WEB_ERR_LOCALIZATION` misses;
        propagates `WEB_ERR_MEMORY` and `WEB_ERR_RESPONSE_LIMIT` cleanly.
        """
        try:
            self.pinned.format_static_into(key, out)
        except err:
            if err.kind == WEB_ERR_LOCALIZATION:
                out.write_string(key)
                return
            raise err^

    def format_into[
        W: Writer
    ](
        self, key: StringSpan, args: List[TemplateArg], mut out: W
    ) raises WebError:
        """Stream a parameterized translation directly into `out` with zero heap allocations.

        Falls back to writing `key` only on `WEB_ERR_LOCALIZATION` misses;
        propagates `WEB_ERR_MEMORY` and `WEB_ERR_RESPONSE_LIMIT` cleanly.
        """
        try:
            self.pinned.format_into(key, args, out)
        except err:
            if err.kind == WEB_ERR_LOCALIZATION:
                out.write_string(key)
                return
            raise err^

    def format_into_lookup[
        W: Writer, L: TemplateArgLookup
    ](self, key: StringSpan, lookup: L, mut out: W) raises WebError:
        """Stream a parameterized translation via `TemplateArgLookup` directly into `out` with zero heap allocations.

        Falls back to writing `key` only on `WEB_ERR_LOCALIZATION` misses;
        propagates `WEB_ERR_MEMORY` and `WEB_ERR_RESPONSE_LIMIT` cleanly.
        """
        try:
            self.pinned.format_into_lookup(key, lookup, out)
        except err:
            if err.kind == WEB_ERR_LOCALIZATION:
                out.write_string(key)
                return
            raise err^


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
