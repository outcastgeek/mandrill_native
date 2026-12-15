"""Negative proof #17: `mer_identity` SQL persistence mode without `mer_sql` MUST fail to compile."""

from mer.config import MER_EXT_IDENTITY, MER_EXT_IDENTITY_SQL, MerConfig


def main():
    var cfg = (
        MerConfig()
        .enable_extension[MER_EXT_IDENTITY | MER_EXT_IDENTITY_SQL]()
        .commit()
    )
    _ = cfg
