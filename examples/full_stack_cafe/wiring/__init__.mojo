"""`@mpkgs/mer` configuration, hooks, lifespan effects, Tier-1 fast_sync, and bound Cafe views."""

from .errors import CafeError
from .fast_sync import cafe_fast_sync
from .hooks import build_cafe_identity_hook, build_cafe_web_security_config
from .lifecycle import cafe_shutdown_effect, cafe_startup_effect
from .mer_config import (
    CAFE_MER_CFG,
    CafeAppCfg,
    CafeMerConfigType,
    verify_cafe_mer_config,
)
