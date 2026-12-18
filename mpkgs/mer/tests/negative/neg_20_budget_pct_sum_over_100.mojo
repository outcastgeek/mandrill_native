# expected-error: ServerLimits: active region percentages must sum to exactly 100
"""Negative proof #20: ServerLimits region percentages summing to > 100 MUST fail to compile."""

from mer import Configurator, GET, MB, ServerLimits


comptime _CFG = Configurator().add_route["home", "/", GET]().commit()


def main() raises:
    # 80 + 30 = 110 != 100 -> MUST fail `total_pct == 100` comptime assert!
    var limits = ServerLimits[
        type_of(_CFG),
        memory=104 * MB,
        server_pct=80,
        app_pct=30,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    _ = limits^
