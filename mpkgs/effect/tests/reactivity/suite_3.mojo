"""Consolidated test suite: tests/reactivity (3/3)."""

from source import main as _run_source
from subscription_ref import main as _run_subscription_ref
from tx_source import main as _run_tx_source


def main() raises:
    _run_source()
    _run_subscription_ref()
    _run_tx_source()
