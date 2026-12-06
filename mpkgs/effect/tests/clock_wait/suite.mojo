"""Consolidated test suite: tests/clock_wait (1/1)."""

from consumer import main as _run_consumer
from prepared_capacity import main as _run_prepared_capacity
from runtime import main as _run_runtime


def main() raises:
    _run_consumer()
    _run_prepared_capacity()
    _run_runtime()
