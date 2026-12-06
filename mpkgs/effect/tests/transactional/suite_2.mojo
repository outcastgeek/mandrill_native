"""Consolidated test suite: tests/transactional (2/3)."""

from ordinary_domain import main as _run_ordinary_domain
from prepared_ref import main as _run_prepared_ref
from pub_sub import main as _run_pub_sub
from queue_chunk import main as _run_queue_chunk
from retry import main as _run_retry


def main() raises:
    _run_ordinary_domain()
    _run_prepared_ref()
    _run_pub_sub()
    _run_queue_chunk()
    _run_retry()
