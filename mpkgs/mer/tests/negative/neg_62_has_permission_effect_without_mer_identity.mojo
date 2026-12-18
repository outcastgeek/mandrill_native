# expected-error: MerEnv[MER_EXT_SQL] does not conform to HasIdentity required by has_permission_effect
"""Negative proof #62: Calling `has_permission_effect(...)` on a `MerEnv` without `MER_EXT_IDENTITY` (`mer_identity()`) MUST fail to compile."""

from mer import MER_EXT_SQL, MerEnv, has_permission_effect


def _bad_live_permission_check(mut env: MerEnv[MER_EXT_SQL]):
    # `MerEnv[MER_EXT_SQL]` lacks `MER_EXT_IDENTITY`, so it does NOT conform to `HasIdentity`.
    var eff = has_permission_effect[NoneType, MerEnv[MER_EXT_SQL]](
        env, String("orders.read")
    )
    _ = eff^


def main():
    pass
