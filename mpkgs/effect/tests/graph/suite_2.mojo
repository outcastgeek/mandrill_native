"""Consolidated test suite: tests/graph (2/3)."""

from graph_authoring import main as _run_graph_authoring
from graph_construction import main as _run_graph_construction
from graph_driver_loss import main as _run_graph_driver_loss
from graph_masking import main as _run_graph_masking
from graph_native_future import main as _run_graph_native_future


def main() raises:
    _run_graph_authoring()
    _run_graph_construction()
    _run_graph_driver_loss()
    _run_graph_masking()
    _run_graph_native_future()
