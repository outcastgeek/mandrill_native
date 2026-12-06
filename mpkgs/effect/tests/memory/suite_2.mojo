"""Consolidated test suite: tests/memory (2/2)."""

from return_listeners import main as _run_return_listeners
from typed_buffer import main as _run_typed_buffer


def main() raises:
    _run_return_listeners()
    _run_typed_buffer()
