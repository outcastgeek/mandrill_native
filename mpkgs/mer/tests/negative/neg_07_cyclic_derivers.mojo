# expected-error: CyclicDependencyError: view deriver ordering constraints contain a cycle
"""Negative proof #7: Cyclic view derivers (`D1 over D2`, `D2 over D1`) MUST fail to compile."""

from effect import Effect, HasMemory
from mer import (
    Configurator,
    HasMerRequest,
    MerConfigSpec,
    MerEnvHandler,
    MerError,
    MerResponse,
    MerViewDeriver,
)


struct Deriver1(Copyable, ImplicitlyCopyable, MerViewDeriver, Movable):
    def __init__(out self):
        pass

    @staticmethod
    def derive[
        Cfg: MerConfigSpec,
        ViewIdx: Int,
        E: Movable & Deinitable,
        R: HasMerRequest & HasMemory & Deinitable,
        inner: MerEnvHandler[E, R],
    ](mut env: R) -> Effect[MerResponse, MerError[E], R]:
        return inner(env)


struct Deriver2(Copyable, ImplicitlyCopyable, MerViewDeriver, Movable):
    def __init__(out self):
        pass

    @staticmethod
    def derive[
        Cfg: MerConfigSpec,
        ViewIdx: Int,
        E: Movable & Deinitable,
        R: HasMerRequest & HasMemory & Deinitable,
        inner: MerEnvHandler[E, R],
    ](mut env: R) -> Effect[MerResponse, MerError[E], R]:
        return inner(env)


def main():
    var cfg = (
        Configurator()
        .add_view_deriver["d1", Deriver1, over="d2"]()
        .add_view_deriver["d2", Deriver2, over="d1"]()
        .commit()
    )
    _ = cfg
