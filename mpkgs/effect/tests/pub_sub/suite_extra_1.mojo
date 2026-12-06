"""Consolidated test suite: tests/pub_sub (1/2)."""

from buffer import main as _run_buffer
from callback import main as _run_callback
from ordinary import main as _run_ordinary
from payload_owner import main as _run_payload_owner
from prepared_capacity import main as _run_prepared_capacity
from publication_admission import main as _run_publication_admission
from reconciliation import main as _run_reconciliation


def main() raises:
    _run_buffer()
    _run_callback()
    _run_ordinary()
    _run_payload_owner()
    _run_prepared_capacity()
    _run_publication_admission()
    _run_reconciliation()
