"""Consolidated test suite: tests/eventlog (2/2)."""

from prepared_projection_advance import main as _run_prepared_projection_advance
from projection_runtime import main as _run_projection_runtime
from replica import main as _run_replica
from replica_protection import main as _run_replica_protection
from replica_transfer import main as _run_replica_transfer


def main() raises:
    _run_prepared_projection_advance()
    _run_projection_runtime()
    _run_replica()
    _run_replica_protection()
    _run_replica_transfer()
