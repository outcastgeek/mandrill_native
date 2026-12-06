"""Consolidated test suite: tests/workflow (3/3)."""

from proxy import main as _run_proxy
from public_api import main as _run_public_api
from rpc_typed import main as _run_rpc_typed
from typed import main as _run_typed
from typed_activity import main as _run_typed_activity


def main() raises:
    _run_proxy()
    _run_public_api()
    _run_rpc_typed()
    _run_typed()
    _run_typed_activity()
