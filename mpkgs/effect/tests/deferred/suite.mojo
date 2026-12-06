"""Consolidated test suite: tests/deferred (1/1)."""

from `await` import main as _run_await
from core import main as _run_core
from effect_bridge import main as _run_effect_bridge
from pending import main as _run_pending
from refusal import main as _run_refusal
from structured import main as _run_structured
from threads import main as _run_threads


def main() raises:
    _run_await()
    _run_core()
    _run_effect_bridge()
    _run_pending()
    _run_refusal()
    _run_structured()
    _run_threads()
