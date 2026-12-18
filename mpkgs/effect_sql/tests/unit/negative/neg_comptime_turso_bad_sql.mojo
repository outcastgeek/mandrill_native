"""Compile-fail negative proof #73: `checked_raw_sql` with bogus column MUST fail `mojo build` via Turso `describe()`."""

from effect_sql import StaticMigrationCatalog, StaticMigrationStep, checked_raw_sql

comptime TEST_MIGS = StaticMigrationCatalog[
    StaticMigrationStep[
        1,
        "create_orders",
        "CREATE TABLE cafe_pickup_orders (id INTEGER PRIMARY KEY, status TEXT NOT NULL)",
        "DROP TABLE cafe_pickup_orders",
    ],
]


def main():
    # Invalid: `bogus_col` does not exist -> real Turso `describe()` fails `mojo build`!
    var _q = checked_raw_sql[
        TEST_MIGS, "SELECT bogus_col FROM cafe_pickup_orders"
    ]()
