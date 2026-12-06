"""Consolidated test suite: tests/clock (1/1)."""

from monotonic import main as _run_monotonic
from sleep_cancellation import main as _run_sleep_cancellation
from sleep_selected import main as _run_sleep_selected
from system_time_conversion import main as _run_system_time_conversion
from system_time_refusal import main as _run_system_time_refusal
from wall_deadline import main as _run_wall_deadline
from wall_provider import main as _run_wall_provider


def main() raises:
    _run_monotonic()
    _run_sleep_cancellation()
    _run_sleep_selected()
    _run_system_time_conversion()
    _run_system_time_refusal()
    _run_wall_deadline()
    _run_wall_provider()
