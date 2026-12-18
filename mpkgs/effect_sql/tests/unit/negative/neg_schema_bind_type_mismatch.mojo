"""Compile-fail negative proof #65: `SqlSchema` typed `.bind(...)` type mismatch MUST fail `mojo build`."""

from effect_sql import Cols, SQL_INT64, SQL_TEXT, SqlCol, SqlSchema

comptime DEMO_SCHEMA = SqlSchema().table[
    "cafe_pickup_orders",
    SqlCol["id", SQL_INT64, pk=True],
    SqlCol["status", SQL_TEXT],
]()

comptime Q_BY_ID = (
    DEMO_SCHEMA.select["cafe_pickup_orders", Cols["id", "status"]]()
    .where_eq["id"]()
)


def main():
    # Invalid: "id" is SQL_INT64, passing String MUST be rejected at compile time!
    var _stmt = Q_BY_ID.bind(String("not_int"))
