"""Pure-Mojo BCP-47 locale catalog inputs (`fr-CA -> fr -> en-US`) derived from `CAFE_I18N` & `CAFE_LOCALE_BUNDLE`."""

from effect_server_web import (
    CatalogLimits,
    CultureSet,
    MessageContract,
    RawCatalogMessage,
)
from ..i18n import CAFE_I18N, CAFE_LOCALE_BUNDLE


def build_cafe_locale_catalog_inputs() raises -> (
    Tuple[
        CultureSet,
        CatalogLimits,
        List[MessageContract],
        List[RawCatalogMessage],
    ]
):
    """Build explicit `(cultures, limits, contracts, raw_messages)` for `MerServer.with_locale_catalog(...)`.
    """
    var cset = CAFE_I18N.culture_set()
    var limits = CatalogLimits.create(512, 512, 2048)
    var contracts = CAFE_I18N.contracts()
    var raw_messages = CAFE_LOCALE_BUNDLE.to_raw_messages()
    return (cset^, limits, contracts^, raw_messages^)
