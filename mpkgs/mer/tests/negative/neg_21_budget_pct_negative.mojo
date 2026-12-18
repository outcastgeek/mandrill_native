# expected-error: ServerLimits: every region percentage must be in 0..=100
"""Negative proof #21: Negative or > 100 ServerLimits region percentage MUST fail to compile."""

from mer import Configurator, GET, MB, ServerLimits


comptime _CFG = Configurator().add_route["home", "/", GET]().commit()


def main() raises:
    # 110 + (-10) sums to 100, but violates per-region `0..=100` comptime assert!
    var limits = ServerLimits[
        type_of(_CFG),
        memory=104 * MB,
        server_pct=110,
        app_pct=-10,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    _ = limits^
