"""Bounded formatting over the existing application-owned encoding bytes."""
from std.collections.string.error import UTF8Error
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..encoding.bytes import PreparedBytes
from ..memory.storage import MemoryError


struct PreparedText(Movable, Sized, UnsafeAuditedCapture, Writer):
    var _bytes: PreparedBytes
    var _failure: Optional[MemoryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedBytes]()
        require_owned_capture[MemoryError]()

    def __init__(out self, var bytes: PreparedBytes):
        self._bytes = bytes^
        self._failure = None

    def clear(mut self):
        self._failure = None
        try:
            self._bytes.truncate(0)
        except error:
            self._failure = error^

    def write_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        if self._failure:
            return
        try:
            self._bytes.extend(bytes)
        except error:
            self._failure = error^

    def write_string(mut self, value: StringSpan):
        self.write_bytes(value.as_bytes())

    def bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return self._bytes.as_span()

    def as_str(self) raises UTF8Error -> StringSpan[origin_of(self)]:
        return StringSpan(from_utf8=self.bytes())

    def __len__(self) -> Int:
        return len(self._bytes)

    def capacity(self) -> Int:
        return self._bytes.capacity()

    def check(self) raises MemoryError:
        if self._failure:
            raise self._failure.value().copy()

    def into_bytes(deinit self) -> PreparedBytes:
        return self._bytes^
