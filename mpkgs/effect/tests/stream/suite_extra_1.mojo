"""Consolidated test suite: tests/stream (1/2)."""

from close_integration import main as _run_close_integration
from concurrency_and_combinators import main as _run_concurrency_and_combinators
from effectful import main as _run_effectful
from error_mapping import main as _run_error_mapping
from prepared_chunk_flow import main as _run_prepared_chunk_flow


def main() raises:
    _run_close_integration()
    _run_concurrency_and_combinators()
    _run_effectful()
    _run_error_mapping()
    _run_prepared_chunk_flow()
