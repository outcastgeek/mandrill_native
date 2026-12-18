"""Compile-fail negative proof #68: non-ascending or duplicate migration version MUST fail `mojo build`."""

from effect_sql import StaticMigrationCatalog, StaticMigrationStep

comptime BAD_MIGS = StaticMigrationCatalog[
    StaticMigrationStep[2, "second", "CREATE TABLE t1 (id INTEGER PRIMARY KEY)"],
    StaticMigrationStep[1, "first", "CREATE TABLE t2 (id INTEGER PRIMARY KEY)"],
]


def main():
    # Invalid: migration version 1 <= previous version 2 MUST be rejected at compile time!
    var _c = BAD_MIGS()
