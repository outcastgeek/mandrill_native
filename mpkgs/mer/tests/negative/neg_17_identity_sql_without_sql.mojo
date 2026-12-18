# expected-error: mer_identity SQL persistence mode (MER_EXT_IDENTITY_SQL) requires mer_sql (MER_EXT_SQL)
"""Negative proof #17: `mer_identity` SQL persistence mode without `mer_sql` MUST fail to compile."""

from mer import Configurator, MER_EXT_IDENTITY, MER_EXT_IDENTITY_SQL


def main():
    var cfg = (
        Configurator()
        .enable_extension[MER_EXT_IDENTITY | MER_EXT_IDENTITY_SQL]()
        .commit()
    )
    _ = cfg
