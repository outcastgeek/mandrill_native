"""Consolidated test suite: tests/persistence (2/2)."""

from queue import main as _run_queue
from queue_descriptor import main as _run_queue_descriptor
from rate_limiter import main as _run_rate_limiter
from result_store import main as _run_result_store
from store_layer import main as _run_store_layer


def main() raises:
    _run_queue()
    _run_queue_descriptor()
    _run_rate_limiter()
    _run_result_store()
    _run_store_layer()
