"""Consolidated test suite: tests/schema (4/4)."""

from scalar import main as _run_scalar
from variants import main as _run_variants


def main() raises:
    _run_scalar()
    _run_variants()
