"""Consolidated test suite: tests/pool (1/1)."""

from managed import main as _run_managed
from native import main as _run_native
from native_lifecycle import main as _run_native_lifecycle
from population import main as _run_population
from service_shutdown_native import main as _run_service_shutdown_native
from wait_protocol import main as _run_wait_protocol


def main() raises:
    _run_managed()
    _run_native()
    _run_native_lifecycle()
    _run_population()
    _run_service_shutdown_native()
    _run_wait_protocol()
