"""Consolidated test suite: tests/cluster (1/3)."""

from acceptance_policy import main as _run_acceptance_policy
from activation import main as _run_activation
from cluster_workflow_engine import main as _run_cluster_workflow_engine
from dsl import main as _run_dsl
from entity_definition import main as _run_entity_definition


def main() raises:
    _run_acceptance_policy()
    _run_activation()
    _run_cluster_workflow_engine()
    _run_dsl()
    _run_entity_definition()
