# expected-error: CFG.Env (MerEnv[MER_EXT_SQL]) does not conform to HasIdentity
"""Negative proof #16: Requiring `R: HasIdentity` on `MerEnv` without `mer_identity` MUST fail to compile."""

from effect_server_identity import HasIdentity
from mer import Configurator, MER_EXT_SQL


def _requires_identity[R: HasIdentity]():
    pass


def main():
    comptime CFG = Configurator().enable_extension[MER_EXT_SQL]().commit()
    # CFG.Env has only MER_EXT_SQL -> does NOT conform to HasIdentity!
    _requires_identity[CFG.Env]()
