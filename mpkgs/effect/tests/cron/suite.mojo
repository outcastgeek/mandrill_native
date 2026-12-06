"""Consolidated test suite: tests/cron (1/1)."""

from calendar import main as _run_calendar
from expression import main as _run_expression
from pool import main as _run_pool
from search import main as _run_search


def main() raises:
    _run_calendar()
    _run_expression()
    _run_pool()
    _run_search()
