"""Consolidated test suite: tests/reactivity (1/4)."""

from atom import main as _run_atom
from atom_error import main as _run_atom_error
from atom_ref import main as _run_atom_ref


def main() raises:
    _run_atom()
    _run_atom_error()
    _run_atom_ref()
