"""Consolidated test suite: tests/cluster (3/3)."""

from prepared_runner import main as _run_prepared_runner
from runner import main as _run_runner
from schedule import main as _run_schedule
from singleton import main as _run_singleton


def main() raises:
    _run_prepared_runner()
    _run_runner()
    _run_schedule()
    _run_singleton()
