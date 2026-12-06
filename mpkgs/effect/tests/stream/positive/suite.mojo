"""Consolidated test suite: tests/stream/positive (1/1)."""

from borrow_mapped import main as _run_borrow_mapped
from borrow_value import main as _run_borrow_value
from consuming_filter import main as _run_consuming_filter


def main() raises:
    _run_borrow_mapped()
    _run_borrow_value()
    _run_consuming_filter()
