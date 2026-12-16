"""Immutable UTF-8 payloads backed by the caller's actual byte allocation."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Reservation,
)
from .owned import EncodingBytes


struct RegionalText(Movable, Sized, UnsafeAuditedCapture, Writable):
    var _owner: SharedSlot[EncodingBytes]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[EncodingBytes]]()

    def __init__(out self, *, var unsafe_owner: SharedSlot[EncodingBytes]):
        """Unsafe: transfer immutable validated UTF-8, with no mutable alias."""
        self._owner = unsafe_owner^

    @staticmethod
    def from_text(
        text: StringSpan, memory: PreparedMemory
    ) raises MemoryError -> Self:
        var bytes = EncodingBytes(memory)
        bytes.reserve_exact(text.byte_length())
        bytes.extend(text.as_bytes())
        return Self.from_owned(bytes^, memory)

    @staticmethod
    def from_owned(
        var bytes: EncodingBytes, memory: PreparedMemory
    ) raises MemoryError -> Self:
        """Freeze a region-funded writer without copying its occupied payload.
        """
        return Self.from_reserved(bytes^, memory.reserve[EncodingBytes]())

    @staticmethod
    def from_reserved(
        var bytes: EncodingBytes, var record: Reservation[EncodingBytes]
    ) raises MemoryError -> Self:
        """Use metadata admitted before a fallible provider operation."""
        bytes.check_write()
        try:
            _ = StringSpan(from_utf8=bytes.as_slice())
        except:
            raise MemoryError(MemoryError.InvalidLayout)
        var owner = record^.initialize(bytes^).share()
        return Self(unsafe_owner=owner^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_owner=self._owner.try_clone())

    def __len__(self) -> Int:
        return len(self._owner.value())

    def byte_length(self) -> Int:
        return len(self)

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = self._owner.value().as_slice()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def as_str(self) -> StringSpan[origin_of(self)]:
        return StringSpan(unsafe_from_utf8=self.as_span())

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())
