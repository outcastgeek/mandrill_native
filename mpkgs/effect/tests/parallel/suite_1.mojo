"""Consolidated test suite: tests/parallel (1/3)."""

from async_driver import main as _run_async_driver
from dynamic_traversal import main as _run_dynamic_traversal
from effect_fork import main as _run_effect_fork
from fiber import main as _run_fiber
from max_contracts import main as _run_max_contracts


def main() raises:
    _run_async_driver()
    _run_dynamic_traversal()
    _run_effect_fork()
    _run_fiber()
    _run_max_contracts()
