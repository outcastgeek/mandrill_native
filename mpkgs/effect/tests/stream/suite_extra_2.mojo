"""Consolidated test suite: tests/stream (2/2)."""

from prepared_context_effect import main as _run_prepared_context_effect
from prepared_map_effect import main as _run_prepared_map_effect
from provision import main as _run_provision
from sink_effect import main as _run_sink_effect


def main() raises:
    _run_prepared_context_effect()
    _run_prepared_map_effect()
    _run_provision()
    _run_sink_effect()
