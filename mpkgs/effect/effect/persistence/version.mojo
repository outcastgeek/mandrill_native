"""Application-selected compatibility identity, independent of storage revision."""
from std.utils import Variant
from ..schema.strings import SchemaString
from ..memory.storage import PreparedMemory, MemoryError


@fieldwise_init
struct _Empty(Movable):
    pass


struct RecordVersionError(Movable):
    comptime Empty = 1
    comptime Memory = 2
    var _arm: Variant[_Empty, MemoryError]

    def __init__(out self, var arm: Variant[_Empty, MemoryError]):
        self._arm = arm^

    @staticmethod
    def empty() -> Self:
        return Self(_Empty())

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(error^)

    def kind(self) -> Int:
        return Self.Empty if self._arm.isa[_Empty]() else Self.Memory

    def memory_error(self) -> MemoryError:
        return self._arm[MemoryError].copy()


def _blank(text: StringSpan) -> Bool:
    # Rust str::trim uses Unicode White_Space, not ASCII-only whitespace.
    for point in text.codepoints():
        var value = Int(point)
        if not (
            (value >= 9 and value <= 13)
            or value == 32
            or value == 133
            or value == 160
            or value == 5760
            or (value >= 8192 and value <= 8202)
            or value == 8232
            or value == 8233
            or value == 8239
            or value == 8287
            or value == 12288
        ):
            return False
    return True


@fieldwise_init
struct RecordVersion(Movable):
    var _text: SchemaString

    @staticmethod
    def new(
        value: StringSpan, memory: PreparedMemory
    ) raises RecordVersionError -> Self:
        if _blank(value):
            raise RecordVersionError.empty()
        try:
            return Self(SchemaString.from_text(value, memory))
        except error:
            raise RecordVersionError.memory(error^)

    @staticmethod
    def from_owned(var value: SchemaString) raises RecordVersionError -> Self:
        if _blank(value.as_str()):
            raise RecordVersionError.empty()
        return Self(value^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._text.try_clone())

    def as_str(self) -> StringSpan[origin_of(self)]:
        return self._text.as_str()
