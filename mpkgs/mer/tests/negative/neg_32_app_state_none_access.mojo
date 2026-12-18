# expected-error: constraint failed: Self.AppState != NoneType on MerEnv.app_state()
"""Negative proof #32: Accessing `env.app_state()` on `MerEnv[MER_EXT_NONE]` (default `AppState = NoneType`) MUST fail to compile."""

from mer import MER_EXT_NONE, MerEnv


def _bad_read_app_state(env: MerEnv[MER_EXT_NONE]):
    # `MerEnv[MER_EXT_NONE]` has `AppState == NoneType`, violating `where Self.AppState != NoneType`.
    _ = env.app_state()


def main():
    pass
