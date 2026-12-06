"""Consolidated test suite: tests/cluster (2/3)."""

from entity_dispatcher import main as _run_entity_dispatcher
from entity_resource import main as _run_entity_resource
from entity_resource_open import main as _run_entity_resource_open
from inspection import main as _run_inspection
from prepared_client import main as _run_prepared_client


def main() raises:
    _run_entity_dispatcher()
    _run_entity_resource()
    _run_entity_resource_open()
    _run_inspection()
    _run_prepared_client()
