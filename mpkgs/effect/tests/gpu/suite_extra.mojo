"""Consolidated test suite: tests/gpu (1/1)."""

from binary_lifetime import main as _run_binary_lifetime
from completion_lifetime import main as _run_completion_lifetime
from completion_roles import main as _run_completion_roles
from concurrent_submissions import main as _run_concurrent_submissions
from provider_admission import main as _run_provider_admission


def main() raises:
    _run_binary_lifetime()
    _run_completion_lifetime()
    _run_completion_roles()
    _run_concurrent_submissions()
    _run_provider_admission()
