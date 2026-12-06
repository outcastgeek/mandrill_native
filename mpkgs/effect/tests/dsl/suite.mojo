"""Consolidated test suite: tests/dsl (1/1)."""

from authoring_roles import main as _run_authoring_roles
from concurrent_authoring import main as _run_concurrent_authoring
from effect_loop import main as _run_effect_loop
from execution_authoring import main as _run_execution_authoring
from leaf_author import main as _run_leaf_author
from resource_authoring import main as _run_resource_authoring
from scheduled_authoring import main as _run_scheduled_authoring


def main() raises:
    _run_authoring_roles()
    _run_concurrent_authoring()
    _run_effect_loop()
    _run_execution_authoring()
    _run_leaf_author()
    _run_resource_authoring()
    _run_scheduled_authoring()
