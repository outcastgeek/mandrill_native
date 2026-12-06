"""Consolidated test suite: tests/primary_key (1/1)."""

from prepared import main as _run_prepared
from runtime import main as _run_runtime


def main() raises:
    _run_prepared()
    _run_runtime()
