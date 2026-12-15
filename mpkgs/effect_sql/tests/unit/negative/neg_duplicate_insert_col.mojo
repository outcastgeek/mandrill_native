"""Compile-fail negative test: duplicate column in StaticInsert MUST fail at comptime."""

from effect_sql import StaticCol, StaticInsert


def main():
    # Invalid: duplicate column `"id"` must trigger `comptime assert` in `StaticInsert`.
    _ = StaticInsert["accounts", Tuple[StaticCol["id"], StaticCol["id"]]]()
