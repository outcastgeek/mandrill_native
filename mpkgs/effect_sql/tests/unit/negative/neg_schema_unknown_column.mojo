"""Compile-fail negative proof #64: `SqlSchema.select` on unknown column MUST fail `mojo build`."""

from effect_sql import Cols, SQL_INT64, SQL_TEXT, SqlCol, SqlSchema

comptime DEMO_SCHEMA = SqlSchema().table[
    "cafe_pickup_orders",
    SqlCol["id", SQL_INT64, pk=True],
    SqlCol["status", SQL_TEXT],
]()


def main():
    # Invalid: column "bogus_col" does not exist on "cafe_pickup_orders"!
    var _q = DEMO_SCHEMA.select["cafe_pickup_orders", Cols["bogus_col"]]()
