"""Consolidated test suite: tests/watch (1/1)."""

from effect_bridge import main as _run_effect_bridge
from native import main as _run_native
from retained_receiver_compiles import main as _run_retained_receiver_compiles
from runtime import main as _run_runtime


def main() raises:
    _run_effect_bridge()
    _run_native()
    _run_retained_receiver_compiles()
    _run_runtime()
