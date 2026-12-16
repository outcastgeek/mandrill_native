"""Immutable schema metadata backed by selected ordinary or prepared byte owners."""
from ..encoding.bytes import SharedPreparedBytes
from ..encoding.owned import EncodingBytes
from ..memory.storage import PreparedMemory, SharedSlot, MemoryError
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from std.collections.string import StringSpan
from std.utils import Variant


struct SchemaText(Movable, Sized, UnsafeAuditedCapture):
    var _owner: Variant[SharedPreparedBytes, SharedSlot[EncodingBytes]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedPreparedBytes]()
        require_owned_capture[SharedSlot[EncodingBytes]]()

    @implicit
    def __init__(out self, var prepared: SharedPreparedBytes):
        self._owner = Variant[SharedPreparedBytes, SharedSlot[EncodingBytes]](
            prepared^
        )

    def __init__(out self, *, var ordinary: SharedSlot[EncodingBytes]):
        # The caller transfers an immutable byte owner, with no mutable aliases.
        self._owner = Variant[SharedPreparedBytes, SharedSlot[EncodingBytes]](
            ordinary^
        )

    @staticmethod
    def from_text(
        text: StringSpan, memory: PreparedMemory
    ) raises MemoryError -> Self:
        var bytes = EncodingBytes(memory)
        bytes.reserve_exact(len(text.as_bytes()))
        bytes.extend(text.as_bytes())
        return Self(
            ordinary=memory.reserve[EncodingBytes]().initialize(bytes^).share()
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._owner.isa[SharedPreparedBytes]():
            return Self(self._owner[SharedPreparedBytes].try_clone())
        return Self(ordinary=self._owner[SharedSlot[EncodingBytes]].try_clone())

    def into_owner(
        deinit self,
    ) -> Variant[SharedPreparedBytes, SharedSlot[EncodingBytes]]:
        """Transfer the exact immutable backing without another retain or copy.
        """
        return self._owner^

    def __len__(self) -> Int:
        if self._owner.isa[SharedPreparedBytes]():
            return len(self._owner[SharedPreparedBytes])
        return len(self._owner[SharedSlot[EncodingBytes]].value())

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        if self._owner.isa[SharedPreparedBytes]():
            var source = self._owner[SharedPreparedBytes].as_span()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(source.unsafe_ptr())
                ),
                length=len(source),
            )
        var source = self._owner[SharedSlot[EncodingBytes]].value().as_slice()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(source.unsafe_ptr())
            ),
            length=len(source),
        )
