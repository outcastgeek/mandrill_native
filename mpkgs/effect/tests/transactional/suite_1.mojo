"""Consolidated test suite: tests/transactional (1/3)."""

from atomic import main as _run_atomic
from collections import main as _run_collections
from composition import main as _run_composition
from journal import main as _run_journal
from keyed import main as _run_keyed


def main() raises:
    _run_atomic()
    _run_collections()
    _run_composition()
    _run_journal()
    _run_keyed()
