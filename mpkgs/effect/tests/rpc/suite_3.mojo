"""Consolidated test suite: tests/rpc (3/3)."""

from stream_client import main as _run_stream_client
from stream_handler import main as _run_stream_handler
from stream_server import main as _run_stream_server
from wire import main as _run_wire


def main() raises:
    _run_stream_client()
    _run_stream_handler()
    _run_stream_server()
    _run_wire()
