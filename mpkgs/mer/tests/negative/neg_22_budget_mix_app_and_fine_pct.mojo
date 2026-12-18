# expected-error: ServerLimits: cannot mix app_pct with fine-grained driver_pct/payload_pct/cleanup_pct/control_pct
"""Negative proof #22: Mixing coarse `app_pct` with fine-grained Mojo splits MUST fail to compile."""

from mer import Configurator, GET, MB, ServerLimits


comptime _CFG = Configurator().add_route["home", "/", GET]().commit()


def main() raises:
    # Mixing `app_pct` with `driver_pct`/`payload_pct` -> MUST fail mutual-exclusion comptime assert!
    var limits = ServerLimits[
        type_of(_CFG),
        memory=104 * MB,
        server_pct=70,
        app_pct=20,
        driver_pct=5,
        payload_pct=5,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    _ = limits^
