"""Compile-fail negative proof #67: `SqlSchema` FK referencing unknown target/mismatched type MUST fail `mojo build`."""

from effect_sql import SQL_INT64, SQL_TEXT, SqlCol, SqlSchema


def main():
    # Invalid: foreign key references nonexistent target table "missing_menu_items"!
    var _bad = SqlSchema().table[
        "cafe_pickup_orders",
        SqlCol["id", SQL_INT64, pk=True],
        SqlCol[
            "menu_slug",
            SQL_TEXT,
            fk_table="missing_menu_items",
            fk_col="slug",
        ],
    ]()
