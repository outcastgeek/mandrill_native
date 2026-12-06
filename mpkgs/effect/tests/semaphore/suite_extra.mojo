"""Consolidated test suite: tests/semaphore (1/1)."""

from concurrent import main as _run_concurrent
from effect_acquire import main as _run_effect_acquire
from native import main as _run_native
from ordinary import main as _run_ordinary
from partitioned_keys import main as _run_partitioned_keys
from partitioned_retirement import main as _run_partitioned_retirement


def main() raises:
    _run_concurrent()
    _run_effect_acquire()
    _run_native()
    _run_ordinary()
    _run_partitioned_keys()
    _run_partitioned_retirement()
