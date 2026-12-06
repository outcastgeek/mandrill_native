"""Consolidated test suite: tests/schema (regex patterns)."""

from pattern_objects import main as _run_pattern_objects
from patterns import main as _run_patterns


def main() raises:
    _run_pattern_objects()
    _run_patterns()
