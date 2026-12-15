"""Compile-fail negative test: `StaticGrantPolicy` with `RecentLifetimeSecs > SelfLifetimeSecs` must fail."""

from effect_server_identity import StaticGrantPolicy


def main():
    # Must fail `comptime assert`: 120 > 60!
    var _bad = StaticGrantPolicy[60, 120]().to_grant_policy()
    _ = _bad
