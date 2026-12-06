"""Consolidated test suite: tests/websocket (1/1)."""

from capabilities import main as _run_capabilities
from lifecycle import main as _run_lifecycle
from messages import main as _run_messages
from regional_values import main as _run_regional_values
from release_settlement_native import main as _run_release_settlement_native
from runtime import main as _run_runtime
from scoped import main as _run_scoped


def main() raises:
    _run_capabilities()
    _run_lifecycle()
    _run_messages()
    _run_regional_values()
    _run_release_settlement_native()
    _run_runtime()
    _run_scoped()
