"""Owned diagnostic selection; physical retention refusal never hides a cause."""
from .types import BinaryError
from ...schema.issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ...schema.issue_memory import PreparedIssueMemory
from ...memory.storage import PreparedMemory, MemoryError
from ..owned import EncodingBytes


@fieldwise_init
struct Diagnostics(Movable):
    var prepared: Bool
    var issues: Optional[PreparedIssueMemory]

    def _attach(
        self,
        var error: BinaryError,
        var segment: IssueSegment,
        memory: PreparedMemory,
    ) -> BinaryError:
        if error.code != BinaryError.schema_failed:
            return error^
        try:
            if self.prepared:
                if not self.issues:
                    raise MemoryError(MemoryError.UnsupportedRunContract)
                self.issues.value().at(error.issue.value(), segment^)
            else:
                error.issue.value().prepend_owned(segment^, memory)
        except refused:
            if not error.issue.value().memory:
                return BinaryError.backing(refused)
        return error^

    def index(
        self, var error: BinaryError, index: Int, memory: PreparedMemory
    ) -> BinaryError:
        return self._attach(error^, IssueSegment.index(index), memory)

    def field(
        self,
        var error: BinaryError,
        name: Span[mut=False, UInt8, _],
        memory: PreparedMemory,
    ) -> BinaryError:
        if error.code != BinaryError.schema_failed:
            return error^
        var segment: IssueSegment
        try:
            if self.prepared:
                if not self.issues:
                    raise MemoryError(MemoryError.UnsupportedRunContract)
                segment = self.issues.value().field(name)
            else:
                segment = IssueSegment.owned_field(name, memory)
        except refused:
            if not error.issue.value().memory:
                return BinaryError.backing(refused)
            return error^
        return self._attach(error^, segment^, memory)

    def unknown(
        self, name: Span[mut=False, UInt8, _], memory: PreparedMemory
    ) -> BinaryError:
        try:
            if self.prepared:
                if not self.issues:
                    raise MemoryError(MemoryError.UnsupportedRunContract)
                return BinaryError.schema(self.issues.value().unknown(name))
            var issue = SchemaIssue(SchemaIssueKind.unknown_field)
            issue.detail = IssueSegment.owned_field(name, memory)
            return BinaryError.schema(issue^)
        except error:
            return BinaryError.backing(error)

    def duplicate(
        self, name: Span[mut=False, UInt8, _], memory: PreparedMemory
    ) -> BinaryError:
        try:
            if self.prepared:
                if not self.issues:
                    raise MemoryError(MemoryError.UnsupportedRunContract)
                var error = BinaryError(
                    BinaryError.prepared_duplicate_key_error
                )
                error._prepared_duplicate = self.issues.value().field(name)
                return error^
            var copied = EncodingBytes(memory)
            copied.extend(name)
            return BinaryError.duplicate(copied^)
        except error:
            return BinaryError.backing(error)
