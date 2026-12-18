# expected-error: ConfigurationError: set_explicit_tweens references an unregistered tween name
"""Negative proof #55: `Configurator.set_explicit_tweens[...]` referencing an unregistered tween name MUST fail at `.commit()`."""

from effect import Effect
from mer import (
    Configurator,
    CoreEnv,
    MerCallableTween,
    MerEnvHandler,
    MerError,
    MerResponse,
)


struct MetricsTween(Copyable, ImplicitlyCopyable, MerCallableTween, Movable):
    comptime Err = NoneType
    comptime Env = CoreEnv

    def __init__(out self):
        pass

    @staticmethod
    def apply(
        mut env: CoreEnv,
        next: MerEnvHandler[NoneType, CoreEnv],
    ) -> Effect[MerResponse, MerError[NoneType], CoreEnv]:
        return next(env)


def main():
    var cfg = (
        Configurator()
        .add_tween["metrics", MetricsTween]()
        .set_explicit_tweens["metrics, EXCVIEW, nonexistent_tween"]()
        .commit()
    )
    _ = cfg
