"""Consolidated test suite: tests/metric (1/1)."""

from regional_labels import main as _run_regional_labels
from runtime import main as _run_runtime


def main() raises:
    _run_regional_labels()
    _run_runtime()
