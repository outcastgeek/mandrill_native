"""Consolidated test suite: tests/scope (1/3)."""

from acquisition import main as _run_acquisition
from acquisition_loss import main as _run_acquisition_loss
from cancellation import main as _run_cancellation
from close_settlement_native import main as _run_close_settlement_native
from ensuring_with import main as _run_ensuring_with


def main() raises:
    _run_acquisition()
    _run_acquisition_loss()
    _run_cancellation()
    _run_close_settlement_native()
    _run_ensuring_with()
