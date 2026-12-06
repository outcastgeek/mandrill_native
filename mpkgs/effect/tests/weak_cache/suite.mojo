"""Consolidated test suite: tests/weak_cache (1/1)."""

from associations import main as _run_associations
from constructors import main as _run_constructors
from lifecycle import main as _run_lifecycle
from prepared import main as _run_prepared
from runtime import main as _run_runtime
from storage import main as _run_storage
from values import main as _run_values


def main() raises:
    _run_associations()
    _run_constructors()
    _run_lifecycle()
    _run_prepared()
    _run_runtime()
    _run_storage()
    _run_values()
