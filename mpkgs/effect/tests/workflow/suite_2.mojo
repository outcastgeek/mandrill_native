"""Consolidated test suite: tests/workflow (2/3)."""

from durable_queue import main as _run_durable_queue
from durable_race import main as _run_durable_race
from durable_retry import main as _run_durable_retry
from memory_engine import main as _run_memory_engine
from memory_replay import main as _run_memory_replay


def main() raises:
    _run_durable_queue()
    _run_durable_race()
    _run_durable_retry()
    _run_memory_engine()
    _run_memory_replay()
