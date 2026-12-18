# expected-error: ConfigurationError: custom view deriver cannot be placed under=DERIVER_MAPPED or under=DERIVER_VIEW
"""Negative proof #59: `Configurator.add_view_deriver[..., under=DERIVER_MAPPED]()` MUST fail at `.commit()`."""

from effect import Effect, HasMemory
from mer import (
    Configurator,
    DERIVER_MAPPED,
    HasMerRequest,
    MerConfigSpec,
    MerEnvHandler,
    MerError,
    MerResponse,
    MerViewDeriver,
)


struct ValidDeriver(Copyable, ImplicitlyCopyable, MerViewDeriver, Movable):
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
        .add_view_deriver[
            "bad_under_mapped", ValidDeriver, under=DERIVER_MAPPED
        ]()
        .commit()
    )
    _ = cfg
