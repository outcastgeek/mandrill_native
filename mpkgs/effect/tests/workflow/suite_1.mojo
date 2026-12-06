"""Consolidated test suite: tests/workflow (1/3)."""

from compensation import main as _run_compensation
from durable import main as _run_durable
from durable_clock import main as _run_durable_clock
from durable_deferred import main as _run_durable_deferred
from durable_dsl_parallel import main as _run_durable_dsl_parallel


def main() raises:
    _run_compensation()
    _run_durable()
    _run_durable_clock()
    _run_durable_deferred()
    _run_durable_dsl_parallel()
