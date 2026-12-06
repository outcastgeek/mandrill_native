"""Consolidated test suite: tests/request (1/2)."""

from batch import main as _run_batch
from index import main as _run_index
from loader import main as _run_loader
from resolver import main as _run_resolver
from resolver_cancellation import main as _run_resolver_cancellation
from resolver_prepared import main as _run_resolver_prepared
from roles import main as _run_roles


def main() raises:
    _run_batch()
    _run_index()
    _run_loader()
    _run_resolver()
    _run_resolver_cancellation()
    _run_resolver_prepared()
    _run_roles()
