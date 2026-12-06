"""Consolidated test suite: tests/outcome (1/1)."""

from captured_mapping import main as _run_captured_mapping
from defect_custody import main as _run_defect_custody
from map_reasons import main as _run_map_reasons
from reasons import main as _run_reasons
from runtime import main as _run_runtime
from static_diagnostic import main as _run_static_diagnostic
from zero_payload import main as _run_zero_payload


def main() raises:
    _run_captured_mapping()
    _run_defect_custody()
    _run_map_reasons()
    _run_reasons()
    _run_runtime()
    _run_static_diagnostic()
    _run_zero_payload()
