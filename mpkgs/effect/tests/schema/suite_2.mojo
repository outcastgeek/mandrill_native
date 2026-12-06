"""Consolidated test suite: tests/schema (2/4)."""

from effect_collections import main as _run_effect_collections
from effect_objects import main as _run_effect_objects
from json import main as _run_json
from json_schema import main as _run_json_schema
from numbers import main as _run_numbers


def main() raises:
    _run_effect_collections()
    _run_effect_objects()
    _run_json()
    _run_json_schema()
    _run_numbers()
