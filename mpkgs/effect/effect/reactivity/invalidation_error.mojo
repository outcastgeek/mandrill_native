"""The ordinary registry's exact publication, ordering, and affine failures."""
from std.utils import Variant
from .prepared_invalidation import PreparedInvalidationError
from ..concurrent.pub_sub import PubSubError
from ..concurrent.semaphore import SemaphoreError
from ..memory.storage import MemoryError


@fieldwise_init
struct _RevisionExhausted(Movable):
    pass


@fieldwise_init
struct _InputConsumed(Movable):
    pass


struct InvalidationError(Movable, Writable):
    var _cause: Variant[
        PubSubError, SemaphoreError, _RevisionExhausted, _InputConsumed
    ]
    comptime PubSub = 1
    comptime Admission = 2
    comptime RevisionExhausted = 3
    comptime InputConsumed = 4
    # Compatibility spelling; physical refusals are carried by PubSub::Memory.
    comptime Memory = Self.PubSub

    def __init__(
        out self,
        *,
        var arm: Variant[
            PubSubError, SemaphoreError, _RevisionExhausted, _InputConsumed
        ],
    ):
        self._cause = arm^

    def __init__(out self, var cause: PreparedInvalidationError):
        var code = cause.code()
        if code == PreparedInvalidationError.Memory:
            self._cause = Variant[
                PubSubError, SemaphoreError, _RevisionExhausted, _InputConsumed
            ](PubSubError(PubSubError.memory_refused, cause^.take_memory()))
        elif code == PreparedInvalidationError.Delivery:
            var delivery = cause^.take_delivery()
            self._cause = Variant[
                PubSubError, SemaphoreError, _RevisionExhausted, _InputConsumed
            ](delivery.take())
        else:
            self._cause = Variant[
                PubSubError, SemaphoreError, _RevisionExhausted, _InputConsumed
            ](_RevisionExhausted())

    @staticmethod
    def input_consumed() -> Self:
        return Self(
            arm=Variant[
                PubSubError, SemaphoreError, _RevisionExhausted, _InputConsumed
            ](_InputConsumed())
        )

    @staticmethod
    def revision_exhausted() -> Self:
        return Self(
            arm=Variant[
                PubSubError, SemaphoreError, _RevisionExhausted, _InputConsumed
            ](_RevisionExhausted())
        )

    @staticmethod
    def from_memory(var error: MemoryError) -> Self:
        return Self.from_delivery(
            PubSubError(PubSubError.memory_refused, error^)
        )

    @staticmethod
    def from_delivery(var error: PubSubError) -> Self:
        return Self(
            arm=Variant[
                PubSubError, SemaphoreError, _RevisionExhausted, _InputConsumed
            ](error^)
        )

    @staticmethod
    def from_admission(var error: SemaphoreError) -> Self:
        return Self(
            arm=Variant[
                PubSubError, SemaphoreError, _RevisionExhausted, _InputConsumed
            ](error^)
        )

    def code(self) -> Int:
        if self._cause.isa[PubSubError]():
            return Self.PubSub
        if self._cause.isa[SemaphoreError]():
            return Self.Admission
        if self._cause.isa[_RevisionExhausted]():
            return Self.RevisionExhausted
        return Self.InputConsumed

    def take_memory(deinit self) -> Optional[MemoryError]:
        if self._cause.isa[PubSubError]():
            return self._cause[PubSubError].memory.copy()
        return None

    def take_delivery(deinit self) -> Optional[PubSubError]:
        if self._cause.isa[PubSubError]():
            return self._cause^.unwrap[PubSubError]()
        return None

    def take_admission(deinit self) -> Optional[SemaphoreError]:
        if self._cause.isa[SemaphoreError]():
            return self._cause^.unwrap[SemaphoreError]()
        return None

    def write_to(self, mut writer: Some[Writer]):
        writer.write("invalidation error ", self.code())
