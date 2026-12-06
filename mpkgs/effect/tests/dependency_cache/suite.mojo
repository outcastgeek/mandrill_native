"""Consolidated test suite: tests/dependency_cache (1/1)."""

from constructors import main as _run_constructors
from invalidation import main as _run_invalidation
from ordinary import main as _run_ordinary
from prepared import main as _run_prepared
from storage import main as _run_storage


def main() raises:
    _run_constructors()
    _run_invalidation()
    _run_ordinary()
    _run_prepared()
    _run_storage()
