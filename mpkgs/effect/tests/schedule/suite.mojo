"""Consolidated test suite: tests/schedule (1/1)."""

from duration_parity import main as _run_duration_parity
from runtime import main as _run_runtime
from typed import main as _run_typed


def main() raises:
    _run_duration_parity()
    _run_runtime()
    _run_typed()
