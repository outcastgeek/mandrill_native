"""Consolidated test suite: tests/cancellation (1/1)."""

from `await` import main as _run_await
from frames import main as _run_frames
from prepared import main as _run_prepared
from runtime import main as _run_runtime


def main() raises:
    _run_await()
    _run_frames()
    _run_prepared()
    _run_runtime()
