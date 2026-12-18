# expected-error: CyclicDependencyError: tween ordering constraints contain a cycle
"""Negative proof #5: Cyclic tweens (`A over B`, `B over A`) MUST fail to compile."""

from effect import Effect
from mer import (
    Configurator,
    CoreEnv,
    MerCallableTween,
    MerEnvHandler,
    MerError,
    MerResponse,
)


struct TweenA(Copyable, ImplicitlyCopyable, MerCallableTween, Movable):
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


struct TweenB(Copyable, ImplicitlyCopyable, MerCallableTween, Movable):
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
        .add_tween["tween_a", TweenA, over="tween_b"]()
        .add_tween["tween_b", TweenB, over="tween_a"]()
        .commit()
    )
    _ = cfg
