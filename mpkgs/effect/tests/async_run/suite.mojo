"""Consolidated test suite: tests/async_run (1/1)."""

from context_trace import main as _run_context_trace
from effect_bridge import main as _run_effect_bridge
from external_cancellation import main as _run_external_cancellation
from native_asyncrt import main as _run_native_asyncrt
from runtime import main as _run_runtime
from wake_regressions import main as _run_wake_regressions
from return_waker_and_raw import main as _run_return_waker_and_raw


def main() raises:
    _run_context_trace()
    _run_effect_bridge()
    _run_external_cancellation()
    _run_native_asyncrt()
    _run_runtime()
    _run_wake_regressions()
    _run_return_waker_and_raw()
