"""Compile-fail negative proof #63: `SqlSchema.select` on nonexistent table MUST fail `mojo build`."""

from effect_sql import Cols, SQL_INT64, SQL_TEXT, SqlCol, SqlSchema

comptime DEMO_SCHEMA = SqlSchema().table[
    "orders",
    SqlCol["id", SQL_INT64, pk=True],
    SqlCol["status", SQL_TEXT],
]()


def main():
    # Invalid: table "nonexistent_table" is not declared in DEMO_SCHEMA!
    var _q = DEMO_SCHEMA.select["nonexistent_table", Cols["id"]]()
