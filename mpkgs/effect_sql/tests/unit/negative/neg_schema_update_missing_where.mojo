"""Compile-fail negative proof #66: `SqlSchema.update` without `.where_*()` MUST fail `mojo build`."""

from effect_sql import Cols, SQL_INT64, SQL_TEXT, SqlCol, SqlSchema

comptime DEMO_SCHEMA = SqlSchema().table[
    "cafe_pickup_orders",
    SqlCol["id", SQL_INT64, pk=True],
    SqlCol["status", SQL_TEXT],
]()

comptime Q_UNGUARDED_UPDATE = DEMO_SCHEMA.update[
    "cafe_pickup_orders", Cols["status"]
]()


def main():
    # Invalid: UPDATE without explicit `.where_*()` clause MUST fail at compile time!
    var _stmt = Q_UNGUARDED_UPDATE.bind(String("cancelled"))
