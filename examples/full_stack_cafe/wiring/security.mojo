"""Leaf Pyramid `IdentitySecurityPolicy` config slice for `examples/full_stack_cafe`.

Kept in a leaf module so BOTH `wiring/mer_config.mojo` (single-source root `Configurator`)
and `wiring/identity/{login_cookies,logout}.mojo` (calling Pyramid `remember` / `forget`)
share the exact same security policy specification with zero circular imports or duplication.
"""

from mer import Configurator, IdentitySecurityPolicy, MerConfigSpec
from ..env import CafeEnv
from .errors import CafeError

comptime CAFE_SECURITY_MOD = Configurator().set_security_policy[
    IdentitySecurityPolicy[CafeError, CafeEnv]
]()

comptime _CAFE_SECURITY_COMMITTED = CAFE_SECURITY_MOD.commit()
comptime _CafeSecurityCfgInner = type_of(_CAFE_SECURITY_COMMITTED)


struct CafeSecurityCfg(Copyable, ImplicitlyCopyable, MerConfigSpec, Movable):
    """Nominal `MerConfigSpec` for dispatching Pyramid `remember` / `forget` via `IdentitySecurityPolicy`."""

    comptime ActionsType = _CafeSecurityCfgInner.ActionsType
    comptime ExtensionsMask: UInt32 = _CafeSecurityCfgInner.ExtensionsMask
    comptime IdentityCapsMask: UInt32 = _CafeSecurityCfgInner.IdentityCapsMask
    comptime IdentityPoliciesMask: UInt32 = (
        _CafeSecurityCfgInner.IdentityPoliciesMask
    )
    comptime TaskWidthValue: Int = _CafeSecurityCfgInner.TaskWidthValue
    comptime AppStateType = _CafeSecurityCfgInner.AppStateType
