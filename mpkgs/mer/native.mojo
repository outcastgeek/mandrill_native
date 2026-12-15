"""Concrete C-ABI export verifying 100% pure-Mojo `mer` package compilation."""

from mer.config import MerConfig, MER_EXT_NONE


@export("mer_native_config_smoke")
def native_mer_config_smoke() abi("C") -> Int32:
    """Verify compile-time committed `MerConfig` lowers cleanly with zero Rust crate dependencies.
    """
    comptime CFG = (MerConfig().add_route["smoke", "/smoke"]().commit())
    return Int32(CFG.route_count())
