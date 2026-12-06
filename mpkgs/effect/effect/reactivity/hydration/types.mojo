"""Closed hydration failures and successful revision/publication outcomes."""
from std.utils import Variant
from ..atom_ref.errors import AtomRefError
from ...schema.issue import SchemaIssue, SchemaIssueKind
from ...memory.storage import MemoryError
from ...persistence.types import StoreRevision
from ...concurrent.pub_sub import PublishReport


trait HydrationRuntimeError(Deinitable, Movable):
    @staticmethod
    def from_hydration(var error: HydrationError) -> Self:
        ...

    @staticmethod
    def from_source(var error: AtomRefError) -> Self:
        ...

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        ...


struct HydrationConflictPolicy(ImplicitlyCopyable):
    var _force: Bool

    def __init__(out self, force: Bool):
        self._force = force

    @staticmethod
    def only_if_newer() -> Self:
        return Self(False)

    @staticmethod
    def force_monotonic() -> Self:
        return Self(True)

    def is_forced(self) -> Bool:
        return self._force


@fieldwise_init
struct _Source(Movable):
    var error: AtomRefError


@fieldwise_init
struct _Schema(Movable):
    var issue: SchemaIssue


@fieldwise_init
struct _Invalid(Movable):
    pass


@fieldwise_init
struct _Wrong(Movable):
    pass


@fieldwise_init
struct _Version(Movable):
    pass


@fieldwise_init
struct _Stale(Movable):
    var current: StoreRevision
    var incoming: StoreRevision


@fieldwise_init
struct _Exhausted(Movable):
    pass


@fieldwise_init
struct _Consumed(Movable):
    pass


@fieldwise_init
struct _Foreign(Movable):
    pass


@fieldwise_init
struct _DuplicateAtom(Movable):
    pass


@fieldwise_init
struct _DuplicateRecord(Movable):
    pass


@fieldwise_init
struct _Unknown(Movable):
    pass


struct HydrationError(HydrationRuntimeError):
    @staticmethod
    def from_hydration(var error: HydrationError) -> Self:
        return error^

    @staticmethod
    def from_source(var error: AtomRefError) -> Self:
        return Self.source(error^)

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        return Self.memory(error.copy())

    comptime Source = 1
    comptime Schema = 2
    comptime InvalidRecord = 3
    comptime WrongAtom = 4
    comptime VersionMismatch = 5
    comptime Stale = 6
    comptime RevisionExhausted = 7
    comptime InputConsumed = 8
    comptime ForeignRegistry = 9
    comptime DuplicateAtom = 10
    comptime DuplicateRecord = 11
    comptime UnknownAtom = 12
    comptime Arm = Variant[
        _Source,
        _Schema,
        _Invalid,
        _Wrong,
        _Version,
        _Stale,
        _Exhausted,
        _Consumed,
        _Foreign,
        _DuplicateAtom,
        _DuplicateRecord,
        _Unknown,
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    def source(var error: AtomRefError) -> Self:
        return Self(_Source(error^))

    @staticmethod
    def schema(var issue: SchemaIssue) -> Self:
        return Self(_Schema(issue^))

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self.source(AtomRefError.memory(error))

    @staticmethod
    def invalid_record() -> Self:
        return Self(_Invalid())

    @staticmethod
    def wrong_atom() -> Self:
        return Self(_Wrong())

    @staticmethod
    def version_mismatch() -> Self:
        return Self(_Version())

    @staticmethod
    def stale(current: StoreRevision, incoming: StoreRevision) -> Self:
        return Self(_Stale(current, incoming))

    @staticmethod
    def revision_exhausted() -> Self:
        return Self(_Exhausted())

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Consumed())

    @staticmethod
    def foreign_registry() -> Self:
        return Self(_Foreign())

    @staticmethod
    def duplicate_atom() -> Self:
        return Self(_DuplicateAtom())

    @staticmethod
    def duplicate_record() -> Self:
        return Self(_DuplicateRecord())

    @staticmethod
    def unknown_atom() -> Self:
        return Self(_Unknown())

    def kind(self) -> Int:
        comptime for index in range(12):
            comptime T = Self.Arm.Ts[index]
            if self._arm.isa[T]():
                return index + 1
        return Self.UnknownAtom

    def source_error(ref self) -> ref[self._arm[_Source].error] AtomRefError:
        return self._arm[_Source].error

    def schema_issue(ref self) -> ref[self._arm[_Schema].issue] SchemaIssue:
        return self._arm[_Schema].issue

    def stale_revisions(self) -> Tuple[StoreRevision, StoreRevision]:
        return self._arm[_Stale].current, self._arm[_Stale].incoming


@fieldwise_init
struct HydrationImportOutcome(Movable):
    var revision: StoreRevision
    var forced: Bool
    var publication: PublishReport


@fieldwise_init
struct _Hydration(Movable):
    var error: HydrationError


struct PreparedHydrationError(HydrationRuntimeError):
    @staticmethod
    def from_hydration(var error: HydrationError) -> Self:
        return Self.hydration(error^)

    @staticmethod
    def from_source(var error: AtomRefError) -> Self:
        return Self.hydration(HydrationError.source(error^))

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        return Self.memory(error.copy())

    comptime Memory = 1
    comptime Hydration = 2
    var _arm: Variant[MemoryError, _Hydration]

    def __init__(out self, var arm: Variant[MemoryError, _Hydration]):
        self._arm = arm^

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(error^)

    @staticmethod
    def hydration(var error: HydrationError) -> Self:
        return Self(_Hydration(error^))

    @staticmethod
    def schema(var issue: SchemaIssue) -> Self:
        if issue.kind == SchemaIssueKind.memory_refused and issue.memory:
            return Self.memory(issue.memory.take())
        return Self.hydration(HydrationError.schema(issue^))

    def kind(self) -> Int:
        return Self.Memory if self._arm.isa[MemoryError]() else Self.Hydration

    def memory_error(self) -> MemoryError:
        return self._arm[MemoryError].copy()

    def hydration_error(
        ref self,
    ) -> ref[self._arm[_Hydration].error] HydrationError:
        return self._arm[_Hydration].error
