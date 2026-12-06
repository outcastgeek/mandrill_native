"""Consolidated test suite: tests/reactivity (4/4)."""

from atom_program_native import main as _run_atom_program_native
from hydration import main as _run_hydration


def main() raises:
    _run_atom_program_native()
    _run_hydration()
