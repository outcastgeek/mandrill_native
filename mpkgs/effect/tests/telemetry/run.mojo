"""Canonical packaged Telemetry consumer."""
from context import main as context_main
from diagnostics import main as diagnostics_main
from prepared_trace import main as prepared_trace_main
from backends import main as backends_main
from context_effects import main as context_effects_main


def main() raises:
    context_main()
    diagnostics_main()
    prepared_trace_main()
    backends_main()
    context_effects_main()
