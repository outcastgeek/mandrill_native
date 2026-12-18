# expected-error: CFG.Env (MerEnv[MER_EXT_NONE]) does not conform to HasSqlClient
"""Negative proof #15: Requiring `R: HasSqlClient` on `MerEnv` without `mer_sql` MUST fail to compile."""

from effect_sql import HasSqlClient
from mer import Configurator, MER_EXT_NONE


def _requires_sql[R: HasSqlClient]():
    pass


def main():
    comptime CFG = Configurator().enable_extension[MER_EXT_NONE]().commit()
    # CFG.Env has MER_EXT_NONE -> does NOT conform to HasSqlClient!
    _requires_sql[CFG.Env]()
