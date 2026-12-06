"""Consolidated test suite: tests/rpc (1/3)."""

from client import main as _run_client
from decoder import main as _run_decoder
from in_process import main as _run_in_process
from middleware import main as _run_middleware
from prepared_client import main as _run_prepared_client


def main() raises:
    _run_client()
    _run_decoder()
    _run_in_process()
    _run_middleware()
    _run_prepared_client()
