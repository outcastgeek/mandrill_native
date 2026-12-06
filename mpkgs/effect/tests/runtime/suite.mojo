"""Consolidated test suite: tests/runtime (1/1)."""

from provider_admission import main as _run_provider_admission
from provider_admission_ordinary import main as _run_provider_admission_ordinary
from provider_admission_tasks import main as _run_provider_admission_tasks
from provider_drain_native import main as _run_provider_drain_native
from step5_facade_parity import main as _run_step5_facade_parity


def main() raises:
    _run_provider_admission()
    _run_provider_admission_ordinary()
    _run_provider_admission_tasks()
    _run_provider_drain_native()
    _run_step5_facade_parity()
