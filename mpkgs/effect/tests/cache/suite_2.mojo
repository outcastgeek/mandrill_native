"""Consolidated test suite: tests/cache (2/2)."""

from prepared import main as _run_prepared
from raw_effect import main as _run_raw_effect
from regional import main as _run_regional
from typed_errors import main as _run_typed_errors
from wait_protocol import main as _run_wait_protocol


def main() raises:
    _run_prepared()
    _run_raw_effect()
    _run_regional()
    _run_typed_errors()
    _run_wait_protocol()
