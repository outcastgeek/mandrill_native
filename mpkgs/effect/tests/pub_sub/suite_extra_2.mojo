"""Consolidated test suite: tests/pub_sub (2/2)."""

from subscription import main as _run_subscription
from subscription_native import main as _run_subscription_native


def main() raises:
    _run_subscription()
    _run_subscription_native()
