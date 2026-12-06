"""Consolidated test suite: tests/graph (3/3)."""

from graph_prepared import main as _run_graph_prepared
from graph_reasons import main as _run_graph_reasons
from graph_sequential import main as _run_graph_sequential
from projected_environment import main as _run_projected_environment


def main() raises:
    _run_graph_prepared()
    _run_graph_reasons()
    _run_graph_sequential()
    _run_projected_environment()
