"""Consolidated test suite: tests (1/1)."""

from prepared_blocking import main as _run_prepared_blocking
from prepared_blocking_bind import main as _run_prepared_blocking_bind
from prepared_blocking_callbacks import main as _run_prepared_blocking_callbacks
from prepared_scheduled_bind import main as _run_prepared_scheduled_bind
from prepared_sync_bind import main as _run_prepared_sync_bind
from prepared_then_bind import main as _run_prepared_then_bind


def main() raises:
    _run_prepared_blocking()
    _run_prepared_blocking_bind()
    _run_prepared_blocking_callbacks()
    _run_prepared_scheduled_bind()
    _run_prepared_sync_bind()
    _run_prepared_then_bind()
