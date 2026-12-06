from effect.workflow.typed import WorkflowHandle, WorkflowVersion
from effect.workflow.identity import WorkflowRunId, WorkflowDefinitionId


def accepted(
    var run: WorkflowRunId,
    var definition: WorkflowDefinitionId,
    version: WorkflowVersion,
):
    _ = WorkflowHandle(run^, definition^, version)


def main():
    pass
