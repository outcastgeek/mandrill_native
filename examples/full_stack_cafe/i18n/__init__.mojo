"""100% pure-Mojo i18n package (`CAFE_I18N`, `CAFE_LOCALE_BUNDLE`, `CafeTranslator`)
for `examples/full_stack_cafe` — zero Zig codegen, zero C `.rodata` shims.
"""

from mer import MerTranslator, static_locale_bundle
from ..routes import CafeRouteCfg
from .catalog import (
    ADMIN_I18N,
    AUTH_I18N,
    CAFE_I18N,
    CafeI18n,
    DASHBOARD_I18N,
    HOME_I18N,
    MENU_I18N,
    PICKUP_I18N,
    THEME_I18N,
)
from .messages_en_us import EN_US_BUNDLE
from .messages_fr import FR_BUNDLE
from .messages_fr_ca import FR_CA_BUNDLE

comptime CAFE_LOCALE_BUNDLE = (
    static_locale_bundle(CAFE_I18N)
    .include(EN_US_BUNDLE)
    .include(FR_BUNDLE)
    .include(FR_CA_BUNDLE)
)
comptime CafeLocaleBundle = type_of(CAFE_LOCALE_BUNDLE)
comptime CafeTranslator[o: ImmOrigin] = MerTranslator[CafeI18n, CafeRouteCfg, o]
