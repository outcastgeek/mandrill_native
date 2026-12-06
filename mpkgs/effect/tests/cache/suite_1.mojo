"""Consolidated test suite: tests/cache (1/2)."""

from abandonment import main as _run_abandonment
from cache import main as _run_cache
from constructors import main as _run_constructors
from context import main as _run_context
from independent import main as _run_independent
from invalidation_capture import main as _run_invalidation_capture
from maintenance import main as _run_maintenance


def main() raises:
    _run_abandonment()
    _run_cache()
    _run_constructors()
    _run_context()
    _run_independent()
    _run_invalidation_capture()
    _run_maintenance()
