# expected-error: ServerLimits: app_pct slice is below minimum Mojo MerControlSeg + MerAsgiDriverSeg + MerAsgiCleanupSeg + MerAsgiPayloadSeg layout floor
"""Negative proof #30: Static `memory=32 * KB` violating Mojo driver/control/payload slot layout floor MUST fail to compile."""

from mer import Configurator, GET, KB, ServerLimits


comptime _CFG = Configurator().add_route["home", "/", GET]().commit()


def main() raises:
    # 20% of 32 KiB (~6.4 KiB) is below minimum MerControlSeg + MerAsgiDriverSeg + MerAsgiCleanupSeg + MerAsgiPayloadSeg layout floor!
    var limits = ServerLimits[
        type_of(_CFG),
        memory=32 * KB,
        server_pct=80,
        app_pct=20,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    _ = limits^
