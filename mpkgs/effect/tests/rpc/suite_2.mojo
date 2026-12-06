"""Consolidated test suite: tests/rpc (2/4)."""

from prepared_in_process import main as _run_prepared_in_process
from protocol import main as _run_protocol
from server import main as _run_server


def main() raises:
    _run_prepared_in_process()
    _run_protocol()
    _run_server()
