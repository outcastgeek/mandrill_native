"""Consolidated test suite: tests/reactivity (2/3)."""

from invalidation import main as _run_invalidation
from pub_sub_replay import main as _run_pub_sub_replay
from query import main as _run_query
from registry import main as _run_registry
from rpc import main as _run_rpc


def main() raises:
    _run_invalidation()
    _run_pub_sub_replay()
    _run_query()
    _run_registry()
    _run_rpc()
