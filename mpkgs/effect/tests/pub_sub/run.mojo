"""Packaged acceptance for bounded publication and subscriber ownership."""

from backpressure import main as backpressure
from memory_plan import main as memory_plan
from ownership import main as ownership
from preflight import main as preflight
from publishers import main as publishers
from records import main as records
from retirement import main as retirement
from runtime import main as runtime
from shutdown import main as shutdown
from overflow import main as overflow


def main() raises:
    runtime()
    records()
    ownership()
    preflight()
    backpressure()
    publishers()
    shutdown()
    retirement()
    memory_plan()
    overflow()
