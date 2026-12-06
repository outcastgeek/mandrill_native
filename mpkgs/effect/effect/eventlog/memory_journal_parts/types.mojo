"""Logical ordinary capacity and the source journal's closed domain failures."""
from std.utils import Variant
from ...memory.storage import MemoryError
from .retention import RetentionError


struct MemoryJournalCapacity(ImplicitlyCopyable):
    var streams: Int
    var entries_per_stream: Int
    var tombstones_per_stream: Int

    def __init__(
        out self,
        streams: Int,
        entries_per_stream: Int,
        tombstones_per_stream: Int,
    ) raises MemoryError:
        if min(streams, entries_per_stream, tombstones_per_stream) <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        self.streams = streams
        self.entries_per_stream = entries_per_stream
        self.tombstones_per_stream = tombstones_per_stream


@fieldwise_init
struct _Tag[code: Int](ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Retention(ImplicitlyCopyable):
    var error: RetentionError


struct MemoryJournalError(Equatable, ImplicitlyCopyable):
    comptime StreamCapacity = 1
    comptime EntryCapacity = 2
    comptime SequenceExhausted = 3
    comptime InputConsumed = 4
    comptime Retention = 5
    comptime WrongRetentionAuthority = 6
    comptime TombstoneCapacity = 7
    comptime CompactionBeyondHead = 8
    comptime CompactionBoundaryExhausted = 9
    comptime CorruptIndex = 10
    comptime Arm = Variant[
        _Tag[1],
        _Tag[2],
        _Tag[3],
        _Tag[4],
        _Retention,
        _Tag[6],
        _Tag[7],
        _Tag[8],
        _Tag[9],
        _Tag[10],
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    def stream_capacity() -> Self:
        return Self(_Tag[1]())

    @staticmethod
    def entry_capacity() -> Self:
        return Self(_Tag[2]())

    @staticmethod
    def sequence_exhausted() -> Self:
        return Self(_Tag[3]())

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Tag[4]())

    @staticmethod
    def retention(error: RetentionError) -> Self:
        return Self(_Retention(error))

    @staticmethod
    def wrong_retention_authority() -> Self:
        return Self(_Tag[6]())

    @staticmethod
    def tombstone_capacity() -> Self:
        return Self(_Tag[7]())

    @staticmethod
    def compaction_beyond_head() -> Self:
        return Self(_Tag[8]())

    @staticmethod
    def compaction_boundary_exhausted() -> Self:
        return Self(_Tag[9]())

    @staticmethod
    def corrupt_index() -> Self:
        return Self(_Tag[10]())

    def kind(self) -> Int:
        if self._arm.isa[_Retention]():
            return Self.Retention
        comptime for code in range(1, 11):
            comptime if code == 5:
                continue
            if self._arm.isa[_Tag[code]]():
                return code
        return 0

    def retention_error(self) -> Optional[RetentionError]:
        if self._arm.isa[_Retention]():
            return self._arm[_Retention].error
        return None

    def __eq__(self, other: Self) -> Bool:
        if self.kind() != other.kind():
            return False
        if self.kind() == Self.Retention:
            return self._arm[_Retention].error == other._arm[_Retention].error
        return True


from ..types import JournalReadLimit, InvalidJournalReadLimit
