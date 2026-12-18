# expected-error: ConfigurationError: add_view, add_websocket_view, or set_default_permission declares a permission without a configured SecurityPolicy
"""Negative proof #52: `Configurator.set_default_permission["orders.read"]()` without `set_security_policy[...]` MUST fail at `.commit()`."""

from mer import Configurator


def main():
    var cfg = (
        Configurator()
        .add_permission["orders.read"]()
        .set_default_permission["orders.read"]()
        .commit()
    )
    _ = cfg
