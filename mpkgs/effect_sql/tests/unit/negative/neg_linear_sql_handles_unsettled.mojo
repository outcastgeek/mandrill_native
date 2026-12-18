"""Compile-fail negative proof #76: abandoning unsettled linear `SqlTransaction` MUST fail `mojo build`."""

from effect_sql import SqlTransaction


def drop_unsettled_tx(var tx: SqlTransaction):
    # Invalid: `SqlTransaction` is `not Deinitable` — leaving scope without `commit()` or `rollback()` MUST fail!
    _ = tx.raw_handle()
