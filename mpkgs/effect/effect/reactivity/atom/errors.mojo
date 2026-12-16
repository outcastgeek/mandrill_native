"""Closed typed atom failures, including retained noncopyable evaluator errors."""
from std.utils import Variant
from ...memory.storage import MemoryError
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...cache.shared import SharedValue
from ...concurrent.pub_sub import PubSubError
from ...concurrent.semaphore import SemaphoreError
from ..registry.error import AtomRegistryError


@fieldwise_init
struct _Memory(Movable):
    var error: MemoryError


@fieldwise_init
struct _Evaluation[E: Movable & Deinitable](Movable):
    var error: Self.E

    def into_error(deinit self) -> Self.E:
        return self.error^


@fieldwise_init
struct _Registry(Movable):
    var error: AtomRegistryError


@fieldwise_init
struct _Publication(Movable):
    var error: PubSubError


@fieldwise_init
struct _Admission(Movable):
    var error: SemaphoreError


@fieldwise_init
struct _Committed(Movable):
    var error: AtomRegistryError


@fieldwise_init
struct _Retained[E: Movable & Deinitable](Movable):
    var error: SharedValue[AtomError[Self.E]]


@fieldwise_init
struct _Consumed(Movable):
    pass


struct AtomError[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    comptime Cases = Variant[
        _Memory,
        _Evaluation[Self.E],
        _Registry,
        _Publication,
        _Admission,
        _Committed,
        _Retained[Self.E],
        _Consumed,
    ]
    var _arm: Self.Cases
    comptime Memory = 1
    comptime Evaluation = 2
    comptime Registry = 3
    comptime Publication = 4
    comptime Admission = 5
    comptime CommittedWithoutInvalidation = 6
    comptime RetainedFailure = 7
    comptime InputConsumed = 8

    def __init__(out self, *, var unsafe_arm: Self.Cases):
        self._arm = unsafe_arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Every case owns its payload; retained failures own a checked shared
        # indirection rather than borrowing the original evaluator's error.
        require_owned_capture[Self.E]()
        require_owned_capture[AtomRegistryError]()

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(unsafe_arm=Self.Cases(_Memory(error.copy())))

    @staticmethod
    def evaluation(var error: Self.E) -> Self:
        return Self(unsafe_arm=Self.Cases(_Evaluation[Self.E](error^)))

    @staticmethod
    def registry(var error: AtomRegistryError) -> Self:
        return Self(unsafe_arm=Self.Cases(_Registry(error^)))

    @staticmethod
    def publication(error: PubSubError) -> Self:
        return Self(unsafe_arm=Self.Cases(_Publication(error.copy())))

    @staticmethod
    def admission(error: SemaphoreError) -> Self:
        return Self(unsafe_arm=Self.Cases(_Admission(error.copy())))

    @staticmethod
    def committed_without_invalidation(var error: AtomRegistryError) -> Self:
        return Self(unsafe_arm=Self.Cases(_Committed(error^)))

    @staticmethod
    def retained_failure(var error: SharedValue[Self]) -> Self:
        return Self(unsafe_arm=Self.Cases(_Retained[Self.E](error^)))

    @staticmethod
    def input_consumed() -> Self:
        return Self(unsafe_arm=Self.Cases(_Consumed()))

    def kind(self) -> Int:
        if self._arm.isa[_Memory]():
            return Self.Memory
        if self._arm.isa[_Evaluation[Self.E]]():
            return Self.Evaluation
        if self._arm.isa[_Registry]():
            return Self.Registry
        if self._arm.isa[_Publication]():
            return Self.Publication
        if self._arm.isa[_Admission]():
            return Self.Admission
        if self._arm.isa[_Committed]():
            return Self.CommittedWithoutInvalidation
        if self._arm.isa[_Retained[Self.E]]():
            return Self.RetainedFailure
        return Self.InputConsumed

    def memory_error(self) -> Optional[MemoryError]:
        if self._arm.isa[_Memory]():
            return self._arm[_Memory].error.copy()
        return None

    def with_evaluation[
        B: Movable & Deinitable, F: def(Self.E) -> B
    ](self, inspect: F) -> Optional[B]:
        if self._arm.isa[_Evaluation[Self.E]]():
            return inspect(self._arm[_Evaluation[Self.E]].error)
        return None

    def with_registry[
        B: Movable & Deinitable, F: def(AtomRegistryError) -> B
    ](self, inspect: F) -> Optional[B]:
        if self._arm.isa[_Registry]():
            return inspect(self._arm[_Registry].error)
        if self._arm.isa[_Committed]():
            return inspect(self._arm[_Committed].error)
        return None

    def with_retained[
        B: Movable & Deinitable, F: def(SharedValue[Self]) -> B
    ](self, inspect: F) -> Optional[B]:
        if self._arm.isa[_Retained[Self.E]]():
            return inspect(self._arm[_Retained[Self.E]].error)
        return None

    def into_evaluation(deinit self) raises Self -> Self.E:
        if self._arm.isa[_Evaluation[Self.E]]():
            var selected = self._arm^.unwrap[_Evaluation[Self.E]]()
            return selected^.into_error()
        raise self^
