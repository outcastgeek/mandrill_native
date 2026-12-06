"""Cluster delivery over the existing independent WorkflowEngine journal.

The canonical adapter lives with the owned Workflow command/reply codecs.
Re-exporting that same type preserves its caller-R handler, addressed run-ID
validation, reply-frame admission and complete command dispatch implementation.
"""
from ..workflow.proxy import ClusterWorkflowEngine, ClusterWorkflowError
