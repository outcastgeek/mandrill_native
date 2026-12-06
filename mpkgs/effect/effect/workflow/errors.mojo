"""Closed public Workflow failures and checked legacy-provider projection."""
from std.utils import Variant
from ..memory.storage import MemoryError
from ..core.computation import Exit
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from .types import WorkflowError as _Legacy


@fieldwise_init
struct _DefinitionConflict(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _RunConflict(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _MissingRun(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _DefinitionMismatch(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _TerminalRun(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _ActivityConflict(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _ActivityAttemptConflict(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _SignalConflict(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _CompensationConflict(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _RaceConflict(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _RaceWinnerMissing(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _ChildConflict(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _ExecutionExhausted(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _StateConflict(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _InputConsumed(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _InvalidTransition(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _EngineShutdown(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _MigrationConflict(ImplicitlyCopyable, Movable):
    pass


comptime _Domain = Variant[
    _DefinitionConflict,
    _RunConflict,
    _MissingRun,
    _DefinitionMismatch,
    _TerminalRun,
    _ActivityConflict,
    _ActivityAttemptConflict,
    _SignalConflict,
    _CompensationConflict,
    _RaceConflict,
    _RaceWinnerMissing,
    _ChildConflict,
    _ExecutionExhausted,
    _StateConflict,
    _InputConsumed,
    _InvalidTransition,
    _EngineShutdown,
    _MigrationConflict,
]


@fieldwise_init
struct WorkflowEngineError(Equatable, ImplicitlyCopyable, Movable):
    var _arm: _Domain
    comptime DefinitionConflict = Self(_Domain(_DefinitionConflict()))
    comptime RunConflict = Self(_Domain(_RunConflict()))
    comptime MissingRun = Self(_Domain(_MissingRun()))
    comptime DefinitionMismatch = Self(_Domain(_DefinitionMismatch()))
    comptime TerminalRun = Self(_Domain(_TerminalRun()))
    comptime ActivityConflict = Self(_Domain(_ActivityConflict()))
    comptime ActivityAttemptConflict = Self(_Domain(_ActivityAttemptConflict()))
    comptime SignalConflict = Self(_Domain(_SignalConflict()))
    comptime CompensationConflict = Self(_Domain(_CompensationConflict()))
    comptime RaceConflict = Self(_Domain(_RaceConflict()))
    comptime RaceWinnerMissing = Self(_Domain(_RaceWinnerMissing()))
    comptime ChildConflict = Self(_Domain(_ChildConflict()))
    comptime ExecutionExhausted = Self(_Domain(_ExecutionExhausted()))
    comptime StateConflict = Self(_Domain(_StateConflict()))
    comptime InputConsumed = Self(_Domain(_InputConsumed()))
    comptime InvalidTransition = Self(_Domain(_InvalidTransition()))
    comptime EngineShutdown = Self(_Domain(_EngineShutdown()))
    comptime MigrationConflict = Self(_Domain(_MigrationConflict()))

    def code(self) -> Int:
        if self._arm.isa[_DefinitionConflict]():
            return 1
        if self._arm.isa[_RunConflict]():
            return 2
        if self._arm.isa[_MissingRun]():
            return 3
        if self._arm.isa[_DefinitionMismatch]():
            return 4
        if self._arm.isa[_TerminalRun]():
            return 5
        if self._arm.isa[_ActivityConflict]():
            return 6
        if self._arm.isa[_ActivityAttemptConflict]():
            return 7
        if self._arm.isa[_SignalConflict]():
            return 8
        if self._arm.isa[_CompensationConflict]():
            return 9
        if self._arm.isa[_RaceConflict]():
            return 10
        if self._arm.isa[_RaceWinnerMissing]():
            return 11
        if self._arm.isa[_ChildConflict]():
            return 12
        if self._arm.isa[_ExecutionExhausted]():
            return 13
        if self._arm.isa[_StateConflict]():
            return 14
        if self._arm.isa[_InputConsumed]():
            return 15
        if self._arm.isa[_InvalidTransition]():
            return 16
        if self._arm.isa[_EngineShutdown]():
            return 17
        return 18

    def __eq__(self, other: Self) -> Bool:
        return self.code() == other.code()

    @staticmethod
    def from_legacy(error: _Legacy) raises Defect -> Self:
        if error.code == _Legacy.DefinitionConflict:
            return Self.DefinitionConflict
        if error.code == _Legacy.RunConflict:
            return Self.RunConflict
        if error.code == _Legacy.MissingRun:
            return Self.MissingRun
        if error.code == _Legacy.DefinitionMismatch:
            return Self.DefinitionMismatch
        if error.code == _Legacy.TerminalRun:
            return Self.TerminalRun
        if error.code == _Legacy.ActivityConflict:
            return Self.ActivityConflict
        if error.code == _Legacy.ActivityAttemptConflict:
            return Self.ActivityAttemptConflict
        if error.code == _Legacy.SignalConflict:
            return Self.SignalConflict
        if error.code == _Legacy.CompensationConflict:
            return Self.CompensationConflict
        if error.code == _Legacy.RaceConflict:
            return Self.RaceConflict
        if error.code == _Legacy.RaceWinnerMissing:
            return Self.RaceWinnerMissing
        if error.code == _Legacy.ChildConflict:
            return Self.ChildConflict
        if error.code == _Legacy.ExecutionExhausted:
            return Self.ExecutionExhausted
        if error.code == _Legacy.StateConflict:
            return Self.StateConflict
        if error.code == _Legacy.InputConsumed:
            return Self.InputConsumed
        if error.code == _Legacy.InvalidTransition:
            return Self.InvalidTransition
        if error.code == _Legacy.EngineShutdown:
            return Self.EngineShutdown
        if error.code == _Legacy.MigrationConflict:
            return Self.MigrationConflict
        raise Defect.library(
            LibraryDefect.MissingInterpreterOutcome, code=error.code
        )


struct PreparedWorkflowError(Equatable, Movable):
    var _arm: Variant[WorkflowEngineError, MemoryError]

    def __init__(
        out self, *, var arm: Variant[WorkflowEngineError, MemoryError]
    ):
        self._arm = arm^

    @staticmethod
    def engine(error: WorkflowEngineError) -> Self:
        return Self(arm=error)

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(arm=error^)

    def is_engine(self) -> Bool:
        return self._arm.isa[WorkflowEngineError]()

    def is_memory(self) -> Bool:
        return self._arm.isa[MemoryError]()

    def engine_error(self) -> Optional[WorkflowEngineError]:
        if self.is_engine():
            return self._arm[WorkflowEngineError]
        return None

    def memory_error(self) -> Optional[MemoryError]:
        if self.is_memory():
            return self._arm[MemoryError].copy()
        return None

    def try_clone(self) -> Self:
        if self.is_engine():
            return Self.engine(self._arm[WorkflowEngineError])
        return Self.memory(self._arm[MemoryError].copy())

    def into_engine(deinit self) raises Self -> WorkflowEngineError:
        if not self.is_engine():
            raise self^
        return self._arm^.unwrap[WorkflowEngineError]()

    def into_memory(deinit self) raises Self -> MemoryError:
        if not self.is_memory():
            raise self^
        return self._arm^.unwrap[MemoryError]()

    def __eq__(self, other: Self) -> Bool:
        if self.is_engine() != other.is_engine():
            return False
        if self.is_engine():
            return (
                self._arm[WorkflowEngineError]
                == other._arm[WorkflowEngineError]
            )
        ref left = self._arm[MemoryError]
        ref right = other._arm[MemoryError]
        return (
            left.code == right.code
            and left.requested == right.requested
            and left.available == right.available
            and left.resource == right.resource
            and left.control == right.control
            and left.key == right.key
            and left.region == right.region
        )

    @staticmethod
    def from_legacy(error: _Legacy) raises Defect -> Self:
        if error.code == _Legacy.Storage:
            var memory = error.memory_error()
            if memory:
                return Self.memory(memory.take())
            raise Defect.library(
                LibraryDefect.MissingInterpreterOutcome, code=error.code
            )
        return Self.engine(WorkflowEngineError.from_legacy(error))


def prepared_exit[
    A: Movable & Deinitable
](var result: Outcome[A, _Legacy]) -> Exit[A, PreparedWorkflowError]:
    """Project one real provider result; conversion invariants stay full defects.
    """
    var error: _Legacy
    try:
        return .success(result^.take())
    except failure:
        error = failure
    try:
        return .failure(
            FailureReason[PreparedWorkflowError].expected(
                PreparedWorkflowError.from_legacy(error)
            )
        )
    except defect:
        return .failure(FailureReason[PreparedWorkflowError].defected(defect^))
