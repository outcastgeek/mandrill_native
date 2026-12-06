"""Consolidated test suite: tests/graph (1/3)."""

from core_ownership_algebra import main as _run_core_ownership_algebra
from core_recovery_algebra import main as _run_core_recovery_algebra
from core_sync_algebra import main as _run_core_sync_algebra
from effect_race import main as _run_effect_race
from graph import main as _run_graph


def main() raises:
    _run_core_ownership_algebra()
    _run_core_recovery_algebra()
    _run_core_sync_algebra()
    _run_effect_race()
    _run_graph()
