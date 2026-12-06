"""Source reference and dependency failures retain their exact typed causes."""
from std.utils import Variant
from ..registry.error import AtomRegistryError
from ..atom.errors import AtomError
from ...concurrent.pub_sub import PubSubError
from ...concurrent.semaphore import SemaphoreError
from ...cache.shared import SharedValue
from ...core.outcome import Finalization
from ...core.defect import Defect as RuntimeDefect
from ...memory.storage import MemoryError


@fieldwise_init
struct _Registry(Movable):
    var error: AtomRegistryError


@fieldwise_init
struct _Publication(Movable):
    var error: PubSubError


@fieldwise_init
struct _Committed(Movable):
    var error: AtomRegistryError


@fieldwise_init
struct _Admission(Movable):
    var error: SemaphoreError


@fieldwise_init
struct _Foreign(Movable):
    pass


@fieldwise_init
struct _RevisionExhausted(Movable):
    pass


@fieldwise_init
struct _Consumed(Movable):
    pass


struct AtomRefError(Movable):
    comptime Registry = 1
    comptime Publication = 2
    comptime CommittedWithoutInvalidation = 3
    comptime ForeignRegistry = 4
    comptime Admission = 5
    comptime RevisionExhausted = 6
    comptime InputConsumed = 7
    var _arm: Variant[
        _Registry,
        _Publication,
        _Committed,
        _Foreign,
        _Admission,
        _RevisionExhausted,
        _Consumed,
    ]

    def __init__(
        out self,
        var arm: Variant[
            _Registry,
            _Publication,
            _Committed,
            _Foreign,
            _Admission,
            _RevisionExhausted,
            _Consumed,
        ],
    ):
        self._arm = arm^

    @staticmethod
    def registry(var error: AtomRegistryError) -> Self:
        return Self(_Registry(error^))

    @staticmethod
    def publication(var error: PubSubError) -> Self:
        return Self(_Publication(error^))

    @staticmethod
    def committed_without_invalidation(var error: AtomRegistryError) -> Self:
        return Self(_Committed(error^))

    @staticmethod
    def foreign_registry() -> Self:
        return Self(_Foreign())

    @staticmethod
    def admission(var error: SemaphoreError) -> Self:
        return Self(_Admission(error^))

    @staticmethod
    def revision_exhausted() -> Self:
        return Self(_RevisionExhausted())

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Consumed())

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self.publication(
            PubSubError(PubSubError.memory_refused, error.copy())
        )

    def kind(self) -> Int:
        if self._arm.isa[_Registry]():
            return Self.Registry
        if self._arm.isa[_Publication]():
            return Self.Publication
        if self._arm.isa[_Committed]():
            return Self.CommittedWithoutInvalidation
        if self._arm.isa[_Foreign]():
            return Self.ForeignRegistry
        if self._arm.isa[_Admission]():
            return Self.Admission
        if self._arm.isa[_RevisionExhausted]():
            return Self.RevisionExhausted
        return Self.InputConsumed

    def with_registry[
        B: Movable & Deinitable, F: def(AtomRegistryError) -> B
    ](self, inspect: F) -> Optional[B]:
        if self._arm.isa[_Registry]():
            return Optional[B](value=inspect(self._arm[_Registry].error))
        if self._arm.isa[_Committed]():
            return Optional[B](value=inspect(self._arm[_Committed].error))
        return None

    def publication_error(self) -> PubSubError:
        return self._arm[_Publication].error.copy()

    def admission_error(self) -> SemaphoreError:
        return self._arm[_Admission].error.copy()


@fieldwise_init
struct _Read[E: Movable & Deinitable](Movable):
    var error: AtomError[Self.E]


@fieldwise_init
struct _Failed[E: Movable & Deinitable](Movable):
    var error: SharedValue[AtomError[Self.E]]


@fieldwise_init
struct _Defect(Movable):
    var error: RuntimeDefect


@fieldwise_init
struct _Finalization[E: Movable & Deinitable](Movable):
    var error: Finalization[SharedValue[AtomError[Self.E]]]


@fieldwise_init
struct _Unavailable(Movable):
    pass


@fieldwise_init
struct _Interrupted(Movable):
    pass


struct AtomDependencyError[E: Movable & Deinitable](Movable):
    comptime Read = 1
    comptime ForeignRegistry = 2
    comptime Unavailable = 3
    comptime Failed = 4
    comptime Defect = 5
    comptime Interrupted = 6
    comptime FinalizationFailed = 7
    comptime Arm = Variant[
        _Read[Self.E],
        _Foreign,
        _Unavailable,
        _Failed[Self.E],
        _Defect,
        _Interrupted,
        _Finalization[Self.E],
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    def read(var error: AtomError[Self.E]) -> Self:
        return Self(_Read[Self.E](error^))

    @staticmethod
    def foreign_registry() -> Self:
        return Self(_Foreign())

    @staticmethod
    def unavailable() -> Self:
        return Self(_Unavailable())

    @staticmethod
    def failed(var error: SharedValue[AtomError[Self.E]]) -> Self:
        return Self(_Failed[Self.E](error^))

    @staticmethod
    def defect(var error: RuntimeDefect) -> Self:
        return Self(_Defect(error^))

    @staticmethod
    def interrupted() -> Self:
        return Self(_Interrupted())

    @staticmethod
    def finalization_failed(
        var error: Finalization[SharedValue[AtomError[Self.E]]],
    ) -> Self:
        return Self(_Finalization[Self.E](error^))

    def kind(self) -> Int:
        if self._arm.isa[_Read[Self.E]]():
            return Self.Read
        if self._arm.isa[_Foreign]():
            return Self.ForeignRegistry
        if self._arm.isa[_Unavailable]():
            return Self.Unavailable
        if self._arm.isa[_Failed[Self.E]]():
            return Self.Failed
        if self._arm.isa[_Defect]():
            return Self.Defect
        if self._arm.isa[_Interrupted]():
            return Self.Interrupted
        return Self.FinalizationFailed

    def with_read[
        B: Movable & Deinitable, F: def(AtomError[Self.E]) -> B
    ](self, inspect: F) -> Optional[B]:
        if self._arm.isa[_Read[Self.E]]():
            return Optional[B](value=inspect(self._arm[_Read[Self.E]].error))
        return None

    def with_failed[
        B: Movable & Deinitable, F: def(SharedValue[AtomError[Self.E]]) -> B
    ](self, inspect: F) -> Optional[B]:
        if self._arm.isa[_Failed[Self.E]]():
            return Optional[B](value=inspect(self._arm[_Failed[Self.E]].error))
        return None

    def with_defect[
        B: Movable & Deinitable, F: def(RuntimeDefect) -> B
    ](self, inspect: F) -> Optional[B]:
        if self._arm.isa[_Defect]():
            return Optional[B](value=inspect(self._arm[_Defect].error))
        return None

    def with_finalization[
        B: Movable & Deinitable,
        F: def(Finalization[SharedValue[AtomError[Self.E]]]) -> B,
    ](self, inspect: F) -> Optional[B]:
        if self._arm.isa[_Finalization[Self.E]]():
            return Optional[B](
                value=inspect(self._arm[_Finalization[Self.E]].error)
            )
        return None
