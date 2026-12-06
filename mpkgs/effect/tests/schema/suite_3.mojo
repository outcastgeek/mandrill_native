"""Consolidated test suite: tests/schema (3/4)."""

from object_constraints import main as _run_object_constraints
from protocols import main as _run_protocols
from records import main as _run_records
from recursive_effect import main as _run_recursive_effect
from regional_effect_schema import main as _run_regional_effect_schema


def main() raises:
    _run_object_constraints()
    _run_protocols()
    _run_records()
    _run_recursive_effect()
    _run_regional_effect_schema()
