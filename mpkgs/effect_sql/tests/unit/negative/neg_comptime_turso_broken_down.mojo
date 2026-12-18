"""Compile-fail negative proof #74: `verify_migrations_comptime` with broken `down_sql` MUST fail `mojo build`."""

from effect_sql import (
    StaticMigrationCatalog,
    StaticMigrationStep,
    verify_migrations_comptime,
)

comptime BROKEN_DOWN_MIGS = StaticMigrationCatalog[
    StaticMigrationStep[
        1,
        "create_items",
        "CREATE TABLE items (id INTEGER PRIMARY KEY, title TEXT NOT NULL)",
        "DROP TABLE nonexistent_items_table",
    ],
]


def main():
    # Invalid: `down_sql` drops nonexistent table -> real Turso `up -> plan_down -> down -> up` fails `mojo build`!
    var _proof = verify_migrations_comptime[
        BROKEN_DOWN_MIGS, verify_reversibility=True
    ]()
