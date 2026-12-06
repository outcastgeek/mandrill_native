"""Consolidated test suite: tests/reference (1/1)."""

from core import main as _run_core
from destructor import main as _run_destructor
from effect_bridge import main as _run_effect_bridge
from synchronized_native import main as _run_synchronized_native
from synchronized_updates import main as _run_synchronized_updates
from threads import main as _run_threads


def main() raises:
    _run_core()
    _run_destructor()
    _run_effect_bridge()
    _run_synchronized_native()
    _run_synchronized_updates()
    _run_threads()
