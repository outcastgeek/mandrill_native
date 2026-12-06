"""Consolidated test suite: tests/queue (1/1)."""

from context_cancellation import main as _run_context_cancellation
from native_await import main as _run_native_await
from offer_recovery import main as _run_offer_recovery
from ordinary import main as _run_ordinary
from prepared_capacity import main as _run_prepared_capacity
from shutdown_lifecycle import main as _run_shutdown_lifecycle


def main() raises:
    _run_context_cancellation()
    _run_native_await()
    _run_offer_recovery()
    _run_ordinary()
    _run_prepared_capacity()
    _run_shutdown_lifecycle()
