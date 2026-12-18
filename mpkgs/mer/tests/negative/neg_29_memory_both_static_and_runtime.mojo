# expected-error: ServerLimits: cannot pass runtime memory_bytes= when compile-time memory= is set
"""Negative proof #29: Supplying BOTH static `memory=` and runtime `memory_bytes=` MUST fail to compile."""

from mer import Configurator, GET, MB, ServerLimits


comptime _CFG = Configurator().add_route["home", "/", GET]().commit()


def main() raises:
    # Both static `memory=` and runtime `memory_bytes=` supplied -> MUST fail mutual-exclusion comptime assert!
    var limits = ServerLimits[
        type_of(_CFG),
        memory=104 * MB,
        server_pct=80,
        app_pct=20,
    ](
        memory_bytes=104 * MB,
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    _ = limits^
