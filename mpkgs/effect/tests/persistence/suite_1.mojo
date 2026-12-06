"""Consolidated test suite: tests/persistence (1/2)."""

from durable_result_store import main as _run_durable_result_store
from ordinary_store import main as _run_ordinary_store
from persistable import main as _run_persistable
from persisted_cache_runtime import main as _run_persisted_cache_runtime
from prepared_store import main as _run_prepared_store


def main() raises:
    _run_durable_result_store()
    _run_ordinary_store()
    _run_persistable()
    _run_persisted_cache_runtime()
    _run_prepared_store()
