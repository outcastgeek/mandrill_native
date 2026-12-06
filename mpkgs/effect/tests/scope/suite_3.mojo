"""Consolidated test suite: tests/scope (3/3)."""

from resource_binding import main as _run_resource_binding
from scoped import main as _run_scoped
from shared import main as _run_shared
from shared_wait import main as _run_shared_wait


def main() raises:
    _run_resource_binding()
    _run_scoped()
    _run_shared()
    _run_shared_wait()
