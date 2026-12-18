# expected-error: ConfigurationError: tween `over=` references an unknown tween or anchor
"""Negative proof #6: Tween referencing an unknown `over=`/`under=` anchor MUST fail to compile."""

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
        .add_tween["metrics", MetricsTween, over="nonexistent_anchor"]()
        .commit()
    )
    _ = cfg
