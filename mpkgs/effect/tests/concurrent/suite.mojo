"""Consolidated test suite: tests/concurrent (1/1)."""

from lock_contract import main as _run_lock_contract
from prepared_concurrency_parity import main as _run_prepared_concurrency_parity


def main() raises:
    _run_lock_contract()
    _run_prepared_concurrency_parity()
