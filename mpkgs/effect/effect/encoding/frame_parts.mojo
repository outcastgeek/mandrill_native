"""Owned scatter/gather frame parts; contiguous storage grows through R."""
from .owned import EncodingBytes
from .frame import FrameError, FramePolicy, FRAME_HEADER_LENGTH
from ..memory.storage import MemoryError, _checked_add


struct FrameParts(Movable):
    var _header: Array[UInt8, FRAME_HEADER_LENGTH]
    var _payload: EncodingBytes

    def __init__(
        out self, var payload: EncodingBytes, policy: FramePolicy
    ) raises FrameError:
        if len(payload) > policy.maximum_payload:
            raise FrameError.protocol(
                FrameError.payload_too_large,
                len(payload),
                policy.maximum_payload,
            )
        self._header = Array[UInt8, FRAME_HEADER_LENGTH](fill=0)
        self._header[0] = UInt8(1)
        var length = UInt64(len(payload))
        for index in range(8):
            self._header[8 - index] = UInt8(
                (length >> UInt64(index * 8)) & UInt64(255)
            )
        self._payload = payload^

    @staticmethod
    def new(
        var payload: EncodingBytes, policy: FramePolicy
    ) raises FrameError -> Self:
        return Self(payload^, policy)

    def segments(
        self,
    ) -> Tuple[
        Span[mut=False, UInt8, origin_of(self)],
        Span[mut=False, UInt8, origin_of(self)],
    ]:
        var header = Span(self._header)
        var payload = self._payload.as_slice()
        # SAFETY: both ranges are retained by this outer scatter/gather owner.
        return (
            Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(header.unsafe_ptr())
                ),
                length=FRAME_HEADER_LENGTH,
            ),
            Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(payload.unsafe_ptr())
                ),
                length=len(payload),
            ),
        )

    def into_bytes(deinit self) raises FrameError -> EncodingBytes:
        var total: Int
        try:
            total = _checked_add(FRAME_HEADER_LENGTH, len(self._payload))
        except:
            raise FrameError.protocol(FrameError.length_overflow)
        try:
            var output = EncodingBytes(self._payload._memory)
            output.reserve(total)
            output.extend(Span(self._header))
            output.extend(self._payload.as_slice())
            return output^
        except error:
            raise FrameError.backing(error)
