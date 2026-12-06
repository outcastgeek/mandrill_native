"""Consolidated test suite: tests/scope (2/3)."""

from layer_diamond import main as _run_layer_diamond
from layer_scoped import main as _run_layer_scoped
from layers import main as _run_layers
from owned_fiber import main as _run_owned_fiber
from owned_fiber_error import main as _run_owned_fiber_error


def main() raises:
    _run_layer_diamond()
    _run_layer_scoped()
    _run_layers()
    _run_owned_fiber()
    _run_owned_fiber_error()
