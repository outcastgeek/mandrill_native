"""Consolidated test suite: tests/latch (1/1)."""

from effect_wait import main as _run_effect_wait
from runtime import main as _run_runtime


def main() raises:
    _run_effect_wait()
    _run_runtime()
