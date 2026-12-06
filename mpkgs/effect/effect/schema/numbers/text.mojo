"""Immutable numeric text with ordinary R or prepared-byte custody."""
from std.utils import Variant
from ...encoding.bytes import SharedPreparedBytes
from ...encoding.owned import EncodingBytes
from ...memory.storage import SharedSlot, MemoryError
from ..issue import IssueSegment


struct NumericText(Movable):
    var _owner: Variant[SharedPreparedBytes, SharedSlot[EncodingBytes]]

    @implicit
    def __init__(out self, var bytes: SharedPreparedBytes):
        self._owner = Variant[SharedPreparedBytes, SharedSlot[EncodingBytes]](
            bytes^
        )

    @implicit
    def __init__(out self, var bytes: SharedSlot[EncodingBytes]):
        self._owner = Variant[SharedPreparedBytes, SharedSlot[EncodingBytes]](
            bytes^
        )

    def as_span(ref self) -> Span[mut=False, UInt8, origin_of(self)]:
        if self._owner.isa[SharedPreparedBytes]():
            var span = self._owner[SharedPreparedBytes].as_span()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(span.unsafe_ptr())
                ),
                length=len(span),
            )
        var span = self._owner[SharedSlot[EncodingBytes]].value().as_slice()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(span.unsafe_ptr())
            ),
            length=len(span),
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._owner.isa[SharedPreparedBytes]():
            return Self(self._owner[SharedPreparedBytes].try_clone())
        return Self(self._owner[SharedSlot[EncodingBytes]].try_clone())

    def segment(self) raises MemoryError -> IssueSegment:
        var segment = IssueSegment.field("")
        if self._owner.isa[SharedPreparedBytes]():
            segment._text = self._owner[SharedPreparedBytes].try_clone()
        else:
            segment._ordinary = self._owner[
                SharedSlot[EncodingBytes]
            ].try_clone()
        return segment^
