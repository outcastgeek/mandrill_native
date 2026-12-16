"""Identity subsystem configuration and pure-Effect startup role/operator seeding."""

from .config import (
    CAFE_KEYRING_XML,
    CAFE_SEED_OPERATOR_PASS,
    CAFE_SEED_OPERATOR_USER,
    CAFE_TRUSTED_ORIGIN,
    build_cafe_identity_config,
    build_cafe_trusted_origins,
)
from .seed import seed_cafe_identity_effect
