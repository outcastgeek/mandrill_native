"""Concrete C-ABI export verifying 100% pure-Mojo `mer` package compilation."""

from mer import Configurator


@export("mer_native_config_smoke")
def native_mer_config_smoke() abi(.c) -> Int32:
    """Verify compile-time committed `Configurator` lowers cleanly with zero Rust crate dependencies.
    """
    comptime CFG = Configurator().add_route["smoke", "/smoke"]().commit()
    return Int32(CFG.route_count())
