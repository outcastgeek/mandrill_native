"""Consolidated test suite: tests/schema (1/4)."""

from ast import main as _run_ast
from codec_effect import main as _run_codec_effect
from collections import main as _run_collections
from decimal import main as _run_decimal
from derive import main as _run_derive


def main() raises:
    _run_ast()
    _run_codec_effect()
    _run_collections()
    _run_decimal()
    _run_derive()
