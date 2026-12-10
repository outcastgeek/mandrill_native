"""Ordinary growing encoding bytes funded by caller-selected memory."""
from ..memory.buffer import PreparedValues
from ..memory.storage import PreparedMemory, MemoryError, _checked_add
from std.collections.string import StringSpan
from .output import JsonOutput


struct EncodingBytes(JsonOutput, Movable, Sized, Writer):
    var _values: PreparedValues[UInt8]
    var _memory: PreparedMemory
    var _write_failure: Optional[MemoryError]

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        self._memory = memory.try_clone()
        self._values = PreparedValues[UInt8](memory, 0)
        self._write_failure = None

    def __init__(
        out self,
        *,
        var values: PreparedValues[UInt8],
        var memory: PreparedMemory,
    ):
        """Transfer the exact typed byte prefix and selected growth authority.
        """
        self._values = values^
        self._memory = memory^
        self._write_failure = None

    @staticmethod
    def from_values(
        var values: PreparedValues[UInt8], var memory: PreparedMemory
    ) -> Self:
        """Adopt existing owners without allocation, copying or new admission.
        """
        return Self(values=values^, memory=memory^)

    def write_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        if self._write_failure:
            return
        try:
            self.extend(bytes)
        except error:
            self._write_failure = error^

    def write_string(mut self, text: StringSpan):
        self.write_bytes(text.as_bytes())

    def check_write(self) raises MemoryError:
        if self._write_failure:
            raise self._write_failure.value().copy()

    def __len__(self) -> Int:
        return len(self._values)

    def capacity(self) -> Int:
        return self._values.capacity()

    def as_slice(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = self._values.as_span()
        # SAFETY: the outer owner retains the initialized typed UInt8 prefix.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def reserve(mut self, total: Int) raises MemoryError:
        if total > self._values.capacity():
            var previous = self._values.capacity()
            var grown = max(total, 4)
            if previous <= Int.max // 2:
                grown = max(grown, previous * 2)
            try:
                self._values.reserve_capacity(self._memory, grown)
            except error:
                if grown > total:
                    self._values.reserve_capacity(self._memory, total)
                else:
                    raise error^

    def reserve_exact(mut self, total: Int) raises MemoryError:
        """Admit an exact known-size payload before the first byte is copied."""
        if total < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        if total > self._values.capacity():
            self._values.reserve_capacity(self._memory, total)

    def append(mut self, byte: UInt8) raises MemoryError:
        self.reserve(_checked_add(len(self), 1))
        self._values._unsafe_append_reserved(byte)

    def extend(mut self, bytes: Span[mut=False, UInt8, _]) raises MemoryError:
        self.reserve(_checked_add(len(self), len(bytes)))
        for byte in bytes:
            self._values._unsafe_append_reserved(byte)

    def truncate(mut self, length: Int) raises MemoryError:
        if length < 0 or length > len(self):
            raise MemoryError(MemoryError.InvalidRange)
        self._values.truncate(length)

    def clear(mut self):
        while len(self._values):
            _ = self._values.pop()
