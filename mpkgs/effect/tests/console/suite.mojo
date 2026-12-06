"""Consolidated test suite: tests/console (1/1)."""

from regional_format import main as _run_regional_format
from runtime import main as _run_runtime


def main() raises:
    _run_regional_format()
    _run_runtime()
