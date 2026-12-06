"""Logical runtime record limits and the memory queue's original six failures."""
from std.utils import Variant
from .queue_types import QueueError
from ..time.duration import TimeError


@fieldwise_init
struct _Unbounded(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Bounded(ImplicitlyCopyable):
    var maximum: Int


struct QueueStoreCapacity(Copyable, Movable):
    var _arm: Variant[_Unbounded, _Bounded]

    def __init__(out self, var arm: Variant[_Unbounded, _Bounded]):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def unbounded() -> Self:
        return Self(_Unbounded())

    @staticmethod
    def bounded(maximum: Int) raises QueueError -> Self:
        if maximum <= 0:
            raise QueueError(QueueError.InvalidPolicy)
        return Self(_Bounded(maximum))

    def maximum(self) -> Optional[Int]:
        if self._arm.isa[_Bounded]():
            return self._arm[_Bounded].maximum
        return None


@fieldwise_init
struct _Failure[tag: Int](ImplicitlyCopyable):
    pass


struct MemoryQueueStoreError(Copyable, Movable, Writable):
    var _arm: Variant[
        _Failure[0],
        _Failure[1],
        _Failure[2],
        _Failure[3],
        _Failure[4],
        TimeError,
    ]

    def __init__(
        out self,
        var arm: Variant[
            _Failure[0],
            _Failure[1],
            _Failure[2],
            _Failure[3],
            _Failure[4],
            TimeError,
        ],
    ):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def capacity_exceeded() -> Self:
        return Self(_Failure[0]())

    @staticmethod
    def sequence_overflow() -> Self:
        return Self(_Failure[1]())

    @staticmethod
    def generation_overflow() -> Self:
        return Self(_Failure[2]())

    @staticmethod
    def attempt_overflow() -> Self:
        return Self(_Failure[3]())

    @staticmethod
    def inconsistent_state() -> Self:
        return Self(_Failure[4]())

    @staticmethod
    def time(error: TimeError) -> Self:
        return Self(error)

    def is_capacity_exceeded(self) -> Bool:
        return self._arm.isa[_Failure[0]]()

    def is_sequence_overflow(self) -> Bool:
        return self._arm.isa[_Failure[1]]()

    def is_generation_overflow(self) -> Bool:
        return self._arm.isa[_Failure[2]]()

    def is_attempt_overflow(self) -> Bool:
        return self._arm.isa[_Failure[3]]()

    def is_inconsistent_state(self) -> Bool:
        return self._arm.isa[_Failure[4]]()

    def is_time(self) -> Bool:
        return self._arm.isa[TimeError]()

    def time_error(self) -> Optional[TimeError]:
        if self.is_time():
            return self._arm[TimeError]
        return None

    def write_to(self, mut writer: Some[Writer]):
        if self.is_capacity_exceeded():
            writer.write("queue capacity exceeded")
        elif self.is_sequence_overflow():
            writer.write("queue sequence overflow")
        elif self.is_generation_overflow():
            writer.write("queue generation overflow")
        elif self.is_attempt_overflow():
            writer.write("queue attempt overflow")
        elif self.is_time():
            writer.write(self._arm[TimeError])
        else:
            writer.write("queue inconsistent state")
