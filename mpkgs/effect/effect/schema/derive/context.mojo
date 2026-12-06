"""Declaration diagnostics decorate factory failure, never value traversal."""
from ..issue import SchemaIssue
from ...core.defect import Defect
from ...encoding.owned import EncodingBytes
from ...memory.storage import PreparedMemory


def factory_defect(
    var issue: SchemaIssue, error_context: StaticString, memory: PreparedMemory
) -> Defect:
    try:
        var text = EncodingBytes(memory)
        text.write(error_context, ": ", issue)
        text.check_write()
        return Defect.from_owned(text^, memory)
    except refused:
        return Defect.from_memory(refused)
