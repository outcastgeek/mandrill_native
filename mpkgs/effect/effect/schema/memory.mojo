"""Composition of the actual prepared schema pools in one selected plan.

Execution frames and optional diagnostic banks are caller-owned authorities;
their backing is separate from the four-pool capacity demand.
"""
from ..memory.storage import (
    MemoryPlan,
    PreparedMemory,
    MemoryError,
    _checked_add,
)
from ..encoding.bytes import PreparedBytePool
from .writer import PreparedJsonWriterPool, PreparedJsonWriterCapacity
from .validation_pool import (
    PreparedJsonValidationPool,
    PreparedJsonValidationCapacity,
)
from .json import PreparedJsonParserPool, PreparedJsonParserCapacity
from .context_pool import PreparedParseContextPool, PreparedParseContextCapacity
from .issue_memory import PreparedIssueMemory


@fieldwise_init
struct PreparedSchemaMemoryDemand(ImplicitlyCopyable):
    var region_bytes: Int
    var startup_arc_controls: Int
    var startup_arc_payload_bytes: Int


@fieldwise_init
struct PreparedSchemaMemoryCapacity(ImplicitlyCopyable):
    var writers: PreparedJsonWriterCapacity
    var validation: PreparedJsonValidationCapacity
    var parser: PreparedJsonParserCapacity
    var contexts: PreparedParseContextCapacity

    def demand(self) raises MemoryError -> PreparedSchemaMemoryDemand:
        var region = _checked_add(
            self.writers.storage_bytes(), self.validation.storage_bytes()
        )
        region = _checked_add(region, self.parser.storage_bytes())
        region = _checked_add(region, self.contexts.demand().region_bytes)
        # Pool owner/control metadata is already in each region demand. Native
        # Arc controls are not allocated by these Mojo pool descriptors.
        return PreparedSchemaMemoryDemand(region, 0, 0)


@fieldwise_init
struct PreparedSchemaMemory(Movable):
    var _writers: PreparedJsonWriterPool
    var _validation: PreparedJsonValidationPool
    var _parser: PreparedJsonParserPool
    var _contexts: PreparedParseContextPool

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedSchemaMemoryCapacity,
        frames: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self._prepare(plan, capacity, frames, None, None)

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedSchemaMemoryCapacity,
        frames: PreparedMemory,
        diagnostics: PreparedBytePool,
    ) raises MemoryError -> Self:
        return Self._prepare(
            plan, capacity, frames, diagnostics.try_clone(), None
        )

    @staticmethod
    def prepare_with_issues(
        plan: MemoryPlan,
        capacity: PreparedSchemaMemoryCapacity,
        frames: PreparedMemory,
        var issues: PreparedIssueMemory,
    ) raises MemoryError -> Self:
        return Self._prepare(plan, capacity, frames, None, issues^)

    @staticmethod
    def prepare_with_issues(
        plan: MemoryPlan,
        capacity: PreparedSchemaMemoryCapacity,
        frames: PreparedMemory,
        diagnostics: PreparedBytePool,
        var issues: PreparedIssueMemory,
    ) raises MemoryError -> Self:
        return Self._prepare(
            plan, capacity, frames, diagnostics.try_clone(), issues^
        )

    @staticmethod
    def _prepare(
        plan: MemoryPlan,
        capacity: PreparedSchemaMemoryCapacity,
        frames: PreparedMemory,
        var diagnostics: Optional[PreparedBytePool],
        var issues: Optional[PreparedIssueMemory],
    ) raises MemoryError -> Self:
        _ = capacity.demand()
        var writers = PreparedJsonWriterPool.prepare(
            plan, capacity.writers, frames
        )
        if issues:
            writers = writers^.with_issue_memory(issues.value().try_clone())
        var validation = PreparedJsonValidationPool.prepare(
            plan, capacity.validation, writers
        )
        var parser = PreparedJsonParserPool.prepare(
            plan, capacity.parser, frames
        )
        parser = parser^.with_writers(writers.try_clone())
        var contexts: PreparedParseContextPool
        if diagnostics:
            contexts = PreparedParseContextPool.prepare(
                plan, capacity.contexts, diagnostics.value()
            )
        else:
            contexts = PreparedParseContextPool.prepare(
                plan, capacity.contexts, frames
            )
        contexts = contexts^.with_json_validation(validation.try_clone())
        if issues:
            contexts = contexts^.with_issue_memory(issues.take())
        return Self(writers^, validation^, parser^, contexts^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._writers.try_clone(),
            self._validation.try_clone(),
            self._parser.try_clone(),
            self._contexts.try_clone(),
        )

    def writers(ref self) -> ref[self] PreparedJsonWriterPool:
        return self._writers

    def validation(ref self) -> ref[self] PreparedJsonValidationPool:
        return self._validation

    def parser(ref self) -> ref[self] PreparedJsonParserPool:
        return self._parser

    def contexts(ref self) -> ref[self] PreparedParseContextPool:
        return self._contexts

    def shared_writers(self) raises MemoryError -> PreparedJsonWriterPool:
        return self._writers.try_clone()

    def shared_validation(
        self,
    ) raises MemoryError -> PreparedJsonValidationPool:
        return self._validation.try_clone()

    def shared_parser(self) raises MemoryError -> PreparedJsonParserPool:
        return self._parser.try_clone()

    def shared_contexts(self) raises MemoryError -> PreparedParseContextPool:
        return self._contexts.try_clone()
