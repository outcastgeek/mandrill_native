"""Consolidated test suite: tests/scheduled (1/1)."""

from jittered import main as _run_jittered
from prepared import main as _run_prepared
from runtime import main as _run_runtime
from timeout import main as _run_timeout
from timeout_refusal import main as _run_timeout_refusal
from typed import main as _run_typed


def main() raises:
    _run_jittered()
    _run_prepared()
    _run_runtime()
    _run_timeout()
    _run_timeout_refusal()
    _run_typed()
