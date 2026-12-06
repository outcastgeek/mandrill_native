"""Consolidated test suite: tests/eventlog (1/2)."""

from event_builder import main as _run_event_builder
from execution import main as _run_execution
from journal import main as _run_journal
from ordinary_journal import main as _run_ordinary_journal
from prepared_event_log import main as _run_prepared_event_log


def main() raises:
    _run_event_builder()
    _run_execution()
    _run_journal()
    _run_ordinary_journal()
    _run_prepared_event_log()
