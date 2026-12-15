"""Internationalization & BCP 47 localization (`mer.i18n`) built directly over
`effect_server_web`'s `EmbeddedLocaleBundle`, `CatalogRuntime`, `PinnedCatalog`,
`LocalePreferences`, and `resolve_request_locale`.
"""

from effect_server_web import (
    CatalogLimits,
    CatalogRuntime,
    CultureId,
    CultureParentEdge,
    CultureSet,
    EmbeddedLocaleBundle,
    EmbeddedLocaleJson,
    I18nJsonPolicy,
    LocalePreferences,
    MessageContract,
    PinnedCatalog,
    RawCatalogMessage,
    ResolvedLocale,
    StaticCultureId,
    TemplateArg,
    is_valid_bcp47_bytes,
    is_valid_bcp47_tag,
    resolve_request_locale,
)
from .negotiator import (
    DEFAULT_LOCALE_COOKIE_KEY,
    DEFAULT_LOCALE_QUERY_KEY,
    DefaultLocaleNegotiator,
    FixedLocaleNegotiator,
    LocaleNegotiator,
    negotiate_request_locale,
)
from .localizer import (
    MerLocalizer,
    make_localizer_for_request,
    make_localizer_for_request_checked,
    make_localizer_with_negotiator,
)
