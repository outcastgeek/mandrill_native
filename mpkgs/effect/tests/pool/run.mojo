"""Run the prepared pool lifecycle and settlement consumers as one task."""

from concurrent_return import main as concurrent_return
from lifecycle import main as lifecycle
from masking import main as masking
from preflight import main as preflight
from prepared import main as prepared
from shutdown import main as shutdown


def main() raises:
    preflight()
    prepared()
    shutdown()
    masking()
    concurrent_return()
    lifecycle()
