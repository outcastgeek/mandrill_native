# expected-error: constraint failed: (Self.Extensions & MER_EXT_SQL) != 0 on MerEnv.dbsession()
"""Negative proof #61: Calling `env.dbsession()` on a `MerEnv` without `MER_EXT_SQL` (`mer_sql()`) MUST fail to compile."""

from mer import MER_EXT_NONE, MerEnv


def _bad_read_dbsession(env: MerEnv[MER_EXT_NONE]) raises:
    # `MerEnv[MER_EXT_NONE]` lacks `MER_EXT_SQL`, violating `where (Self.Extensions & MER_EXT_SQL) != 0`.
    ref sess = env.dbsession()
    _ = sess.is_valid()


def main():
    pass
