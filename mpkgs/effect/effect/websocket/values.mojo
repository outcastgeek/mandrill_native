"""Affine native payloads and immutable regional WebSocket message owners."""
from std.utils import Variant
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, FailureReason
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot, PoolLease
from ..memory.buffer import PreparedValues
from ..encoding.owned import EncodingBytes
from ..encoding.text import RegionalText
from ..time.schedule import Duration
from ..http.headers import HttpHeaders
from .metadata import WebSocketMetadataText, WebSocketProtocols
from .errors import WebSocketError, InvalidWebSocketMessage


struct WebSocketNativeBytes(Movable, Sized, UnsafeAuditedCapture):
    """Native adapter carrier; moving either stdlib owner copies no payload."""

    var _arm: Variant[List[UInt8], String]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Variant[List[UInt8], String]]()

    def __init__(out self, var arm: Variant[List[UInt8], String]):
        self._arm = arm^

    @staticmethod
    def from_list(var bytes: List[UInt8]) -> Self:
        return Self(Variant[List[UInt8], String](bytes^))

    @staticmethod
    def from_string(var text: String) -> Self:
        return Self(Variant[List[UInt8], String](text^))

    def __len__(self) -> Int:
        if self._arm.isa[String]():
            return self._arm[String].byte_length()
        return len(self._arm[List[UInt8]])

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        if self._arm.isa[String]():
            var bytes = self._arm[String].as_bytes()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        var bytes = Span(self._arm[List[UInt8]])
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def into_parts(deinit self) -> Variant[List[UInt8], String]:
        return self._arm^


@fieldwise_init
struct _RegionalBytes(Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[PreparedValues[UInt8]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[PreparedValues[UInt8]]]()

    def __deinit__(deinit self):
        if case .some(var last) = self.owner^.into_last():
            # UInt8 has no element destruction; reset the initialized prefix
            # before this same persistent cell returns to its pool.
            last.value()._unsafe_length = 0
            _ = last^


comptime _ByteOwner = Variant[
    NoneType,
    List[UInt8],
    SharedSlot[List[UInt8]],
    WebSocketNativeBytes,
    SharedSlot[WebSocketNativeBytes],
    _RegionalBytes,
    SharedSlot[EncodingBytes],
]


struct WebSocketBytes(Movable, Sized, UnsafeAuditedCapture):
    var _arm: _ByteOwner

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_ByteOwner]()

    def __init__(out self, var arm: _ByteOwner):
        self._arm = arm^

    @staticmethod
    def empty() -> Self:
        return Self(_ByteOwner(NoneType()))

    @staticmethod
    def from_owned(var bytes: List[UInt8]) -> Self:
        return Self(_ByteOwner(bytes^))

    @staticmethod
    def from_native(var bytes: SharedSlot[List[UInt8]]) -> Self:
        return Self(_ByteOwner(bytes^))

    @staticmethod
    def from_transport(var bytes: WebSocketNativeBytes) -> Self:
        return Self(_ByteOwner(bytes^))

    @staticmethod
    def from_regional(var bytes: PoolLease[PreparedValues[UInt8]]) -> Self:
        return Self(_ByteOwner(_RegionalBytes(bytes^.share())))

    def __len__(self) -> Int:
        if self._arm.isa[NoneType]():
            return 0
        if self._arm.isa[List[UInt8]]():
            return len(self._arm[List[UInt8]])
        if self._arm.isa[SharedSlot[List[UInt8]]]():
            return len(self._arm[SharedSlot[List[UInt8]]].value())
        if self._arm.isa[WebSocketNativeBytes]():
            return len(self._arm[WebSocketNativeBytes])
        if self._arm.isa[SharedSlot[WebSocketNativeBytes]]():
            return len(self._arm[SharedSlot[WebSocketNativeBytes]].value())
        if self._arm.isa[SharedSlot[EncodingBytes]]():
            return len(self._arm[SharedSlot[EncodingBytes]].value())
        return len(self._arm[_RegionalBytes].owner.value())

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        if self._arm.isa[NoneType]():
            return Span[mut=False, UInt8, origin_of(self)]()
        if self._arm.isa[List[UInt8]]():
            var bytes = Span(self._arm[List[UInt8]])
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        if self._arm.isa[SharedSlot[List[UInt8]]]():
            var bytes = Span(self._arm[SharedSlot[List[UInt8]]].value())
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        if self._arm.isa[WebSocketNativeBytes]():
            var bytes = self._arm[WebSocketNativeBytes].as_span()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        if self._arm.isa[SharedSlot[WebSocketNativeBytes]]():
            var bytes = (
                self._arm[SharedSlot[WebSocketNativeBytes]].value().as_span()
            )
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        if self._arm.isa[SharedSlot[EncodingBytes]]():
            var bytes = self._arm[SharedSlot[EncodingBytes]].value().as_slice()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        var bytes = self._arm[_RegionalBytes].owner.value().as_span()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[NoneType]():
            return Self.empty()
        if self._arm.isa[SharedSlot[List[UInt8]]]():
            return Self.from_native(
                self._arm[SharedSlot[List[UInt8]]].try_clone()
            )
        if self._arm.isa[SharedSlot[WebSocketNativeBytes]]():
            return Self(
                _ByteOwner(
                    self._arm[SharedSlot[WebSocketNativeBytes]].try_clone()
                )
            )
        if self._arm.isa[_RegionalBytes]():
            return Self(
                _ByteOwner(
                    _RegionalBytes(self._arm[_RegionalBytes].owner.try_clone())
                )
            )
        if self._arm.isa[SharedSlot[EncodingBytes]]():
            return Self(
                _ByteOwner(self._arm[SharedSlot[EncodingBytes]].try_clone())
            )
        raise MemoryError(MemoryError.MissingRuntimeStorage)

    def admit(deinit self, frames: PreparedMemory) raises MemoryError -> Self:
        """Snapshot unshared payloads into R; retain adopted shared owners."""
        if (
            self._arm.isa[List[UInt8]]()
            or self._arm.isa[WebSocketNativeBytes]()
        ):
            # Both the initialized byte prefix and its immutable shared control
            # are charged to the exact selected region, not just a native header.
            var reserved = frames.reserve[EncodingBytes]()
            var bytes = EncodingBytes(frames)
            bytes.reserve_exact(len(self))
            bytes.extend(self.as_span())
            return Self(_ByteOwner(reserved^.initialize(bytes^).share()))
        return self^

    def try_into_native_bytes(deinit self) raises Self -> WebSocketNativeBytes:
        if self._arm.isa[WebSocketNativeBytes]():
            return self._arm^.unwrap[WebSocketNativeBytes]()
        if self._arm.isa[List[UInt8]]():
            ref bytes = self._arm[List[UInt8]]
            if len(bytes) == bytes.capacity():
                return WebSocketNativeBytes.from_list(
                    self._arm^.unwrap[List[UInt8]]()
                )
        raise self^


struct WebSocketText(Movable, Sized, UnsafeAuditedCapture, Writable):
    var _arm: Variant[String, SharedSlot[String], WebSocketBytes, RegionalText]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            Variant[String, SharedSlot[String], WebSocketBytes, RegionalText]
        ]()

    def __init__(
        out self,
        *,
        var unsafe_arm: Variant[
            String, SharedSlot[String], WebSocketBytes, RegionalText
        ],
    ):
        self._arm = unsafe_arm^

    @staticmethod
    def from_owned(var text: String) -> Self:
        return Self(
            unsafe_arm=Variant[
                String, SharedSlot[String], WebSocketBytes, RegionalText
            ](text^)
        )

    @staticmethod
    def from_native(var text: SharedSlot[String]) -> Self:
        return Self(
            unsafe_arm=Variant[
                String, SharedSlot[String], WebSocketBytes, RegionalText
            ](text^)
        )

    @staticmethod
    def regional(var bytes: WebSocketBytes) raises WebSocketError -> Self:
        try:
            _ = StringSpan(from_utf8=bytes.as_span())
        except:
            raise WebSocketError.invalid_message(
                InvalidWebSocketMessage.InvalidUtf8
            )
        return Self(
            unsafe_arm=Variant[
                String, SharedSlot[String], WebSocketBytes, RegionalText
            ](bytes^)
        )

    def __len__(self) -> Int:
        if self._arm.isa[String]():
            return self._arm[String].byte_length()
        if self._arm.isa[SharedSlot[String]]():
            return self._arm[SharedSlot[String]].value().byte_length()
        if self._arm.isa[RegionalText]():
            return len(self._arm[RegionalText])
        return len(self._arm[WebSocketBytes])

    def as_str(self) -> StringSpan[origin_of(self)]:
        if self._arm.isa[String]():
            var bytes = self._arm[String].as_bytes()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        if self._arm.isa[SharedSlot[String]]():
            var bytes = self._arm[SharedSlot[String]].value().as_bytes()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        if self._arm.isa[RegionalText]():
            var bytes = self._arm[RegionalText].as_span()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        var bytes = self._arm[WebSocketBytes].as_span()
        return StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[String]():
            raise MemoryError(MemoryError.MissingRuntimeStorage)
        if self._arm.isa[SharedSlot[String]]():
            return Self.from_native(self._arm[SharedSlot[String]].try_clone())
        if self._arm.isa[RegionalText]():
            return Self(
                unsafe_arm=Variant[
                    String, SharedSlot[String], WebSocketBytes, RegionalText
                ](self._arm[RegionalText].try_clone())
            )
        return Self(
            unsafe_arm=Variant[
                String, SharedSlot[String], WebSocketBytes, RegionalText
            ](self._arm[WebSocketBytes].try_clone())
        )

    def admit(deinit self, frames: PreparedMemory) raises MemoryError -> Self:
        if self._arm.isa[String]():
            var text = RegionalText.from_text(self.as_str(), frames)
            return Self(
                unsafe_arm=Variant[
                    String, SharedSlot[String], WebSocketBytes, RegionalText
                ](text^)
            )
        if self._arm.isa[WebSocketBytes]():
            return Self(
                unsafe_arm=Variant[
                    String, SharedSlot[String], WebSocketBytes, RegionalText
                ](self._arm^.unwrap[WebSocketBytes]().admit(frames))
            )
        return self^

    def try_into_native_bytes(deinit self) raises Self -> WebSocketNativeBytes:
        if self._arm.isa[String]():
            ref text = self._arm[String]
            if text.byte_length() == text.capacity_bytes():
                return WebSocketNativeBytes.from_string(
                    self._arm^.unwrap[String]()
                )
        raise self^

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct WebSocketMessage(Movable, Sized, UnsafeAuditedCapture):
    var _arm: Variant[WebSocketText, WebSocketBytes]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[WebSocketText]()
        require_owned_capture[WebSocketBytes]()

    def __init__(out self, var arm: Variant[WebSocketText, WebSocketBytes]):
        self._arm = arm^

    @staticmethod
    def text(var value: WebSocketText) -> Self:
        return Self(Variant[WebSocketText, WebSocketBytes](value^))

    @staticmethod
    def binary(var value: WebSocketBytes) -> Self:
        return Self(Variant[WebSocketText, WebSocketBytes](value^))

    def __len__(self) -> Int:
        if self._arm.isa[WebSocketText]():
            return len(self._arm[WebSocketText])
        return len(self._arm[WebSocketBytes])

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[WebSocketText]():
            return Self.text(self._arm[WebSocketText].try_clone())
        return Self.binary(self._arm[WebSocketBytes].try_clone())

    def admit(deinit self, frames: PreparedMemory) raises MemoryError -> Self:
        if self._arm.isa[WebSocketText]():
            return Self.text(self._arm^.unwrap[WebSocketText]().admit(frames))
        return Self.binary(self._arm^.unwrap[WebSocketBytes]().admit(frames))

    def into_parts(deinit self) -> Variant[WebSocketText, WebSocketBytes]:
        return self._arm^


@fieldwise_init
struct WebSocketCloseInfo(Movable, UnsafeAuditedCapture):
    var status: Optional[UInt16]
    var description: Optional[WebSocketMetadataText]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def try_clone(self) raises MemoryError -> Self:
        var description: Optional[WebSocketMetadataText] = None
        if self.description:
            description = self.description.value().try_clone()
        return Self(self.status, description^)


struct WebSocketReceive(Movable, UnsafeAuditedCapture):
    var _arm: Variant[WebSocketMessage, WebSocketCloseInfo]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, var arm: Variant[WebSocketMessage, WebSocketCloseInfo]
    ):
        self._arm = arm^

    @staticmethod
    def message(var value: WebSocketMessage) -> Self:
        return Self(Variant[WebSocketMessage, WebSocketCloseInfo](value^))

    @staticmethod
    def closed(var info: WebSocketCloseInfo) -> Self:
        return Self(Variant[WebSocketMessage, WebSocketCloseInfo](info^))

    def into_parts(
        deinit self,
    ) -> Variant[WebSocketMessage, WebSocketCloseInfo]:
        return self._arm^


@fieldwise_init
struct _Text(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Binary(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Continuation(ImplicitlyCopyable, Movable):
    pass


comptime _Fragment = Variant[_Text, _Binary, _Continuation]


@fieldwise_init
struct WebSocketFragmentKind(Equatable, ImplicitlyCopyable, Movable):
    var _arm: _Fragment
    comptime Text = Self(_Fragment(_Text()))
    comptime Binary = Self(_Fragment(_Binary()))
    comptime Continuation = Self(_Fragment(_Continuation()))

    def code(self) -> Int:
        if self._arm.isa[_Text]():
            return 0
        if self._arm.isa[_Binary]():
            return 1
        return 2

    def __eq__(self, other: Self) -> Bool:
        return self.code() == other.code()


@fieldwise_init
struct WebSocketDataFrame(Movable, UnsafeAuditedCapture):
    var kind: WebSocketFragmentKind
    var bytes: WebSocketBytes
    var end: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def into_parts(
        deinit self,
    ) -> Tuple[WebSocketFragmentKind, WebSocketBytes, Bool]:
        return self.kind, self.bytes^, self.end


struct WebSocketFrame(Movable, UnsafeAuditedCapture):
    var _arm: Variant[WebSocketDataFrame, WebSocketCloseInfo]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, var arm: Variant[WebSocketDataFrame, WebSocketCloseInfo]
    ):
        self._arm = arm^

    @staticmethod
    def data(
        kind: WebSocketFragmentKind, var bytes: WebSocketBytes, end: Bool
    ) -> Self:
        return Self(
            Variant[WebSocketDataFrame, WebSocketCloseInfo](
                WebSocketDataFrame(kind, bytes^, end)
            )
        )

    @staticmethod
    def close(var info: WebSocketCloseInfo) -> Self:
        return Self(Variant[WebSocketDataFrame, WebSocketCloseInfo](info^))

    def into_parts(
        deinit self,
    ) -> Variant[WebSocketDataFrame, WebSocketCloseInfo]:
        return self._arm^


struct WebSocketLimits(ImplicitlyCopyable, Movable):
    var max_message_bytes: Int
    var receive_buffer_bytes: Int
    var close_timeout: Duration

    def __init__(
        out self,
        max_message_bytes: Int,
        receive_buffer_bytes: Int,
        close_timeout: Duration,
    ) raises MemoryError:
        if max_message_bytes <= 0 or receive_buffer_bytes <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        self.max_message_bytes = max_message_bytes
        self.receive_buffer_bytes = receive_buffer_bytes
        self.close_timeout = close_timeout


@fieldwise_init
struct WebSocketConnectOptions(Movable, UnsafeAuditedCapture):
    var uri: WebSocketMetadataText
    var headers: HttpHeaders
    var subprotocols: WebSocketProtocols
    var limits: WebSocketLimits

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.uri.try_clone(),
            self.headers.try_clone(),
            self.subprotocols.try_clone(),
            self.limits,
        )


@fieldwise_init
struct MessageBuffer(Movable, UnsafeAuditedCapture):
    var _cell: Optional[PoolLease[PreparedValues[UInt8]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __deinit__(deinit self):
        if self._cell:
            self._cell.value().value()._unsafe_length = 0

    def values(mut self) raises MemoryError -> ref[self] PreparedValues[UInt8]:
        if self._cell:
            return Pointer[PreparedValues[UInt8], origin_of(self)](
                unsafe_from_address=Int(Pointer(to=self._cell.value().value()))
            )[]
        raise MemoryError(MemoryError.UnsupportedRunContract)

    def finish(deinit self) raises MemoryError -> WebSocketBytes:
        if self._cell:
            return WebSocketBytes.from_regional(self._cell.take())
        raise MemoryError(MemoryError.UnsupportedRunContract)


def append_message_fragment(
    mut kind: Optional[WebSocketFragmentKind],
    fragment: WebSocketFragmentKind,
    mut bytes: MessageBuffer,
    data: WebSocketBytes,
    limit: Int,
) raises WebSocketError:
    if not kind:
        if fragment == WebSocketFragmentKind.Continuation:
            raise WebSocketError.invalid_message(
                InvalidWebSocketMessage.UnexpectedContinuation
            )
        kind = fragment
    elif fragment != WebSocketFragmentKind.Continuation:
        raise WebSocketError.invalid_message(
            InvalidWebSocketMessage.UnexpectedMessageStart
        )
    if not bytes._cell:
        raise WebSocketError.memory(
            MemoryError(MemoryError.UnsupportedRunContract)
        )
    ref target = bytes._cell.value().value()
    if len(data) > max(0, limit - len(target)):
        raise WebSocketError.message_too_large(limit)
    if len(data) > target.capacity() - len(target):
        raise WebSocketError.memory(
            MemoryError(
                MemoryError.ValueTooLarge,
                len(data),
                target.capacity() - len(target),
            )
        )
    for value in data.as_span():
        target._unsafe_append_reserved(value)


def finish_message(
    var bytes: MessageBuffer, kind: Optional[WebSocketFragmentKind]
) -> Outcome[WebSocketReceive, FailureReason[WebSocketError]]:
    var value: WebSocketBytes
    try:
        value = bytes^.finish()
    except error:
        return Outcome[WebSocketReceive, FailureReason[WebSocketError]].failure(
            FailureReason[WebSocketError].expected(
                WebSocketError.memory(error^)
            )
        )
    if kind and kind.value() == WebSocketFragmentKind.Text:
        try:
            return Outcome[
                WebSocketReceive, FailureReason[WebSocketError]
            ].success(
                WebSocketReceive.message(
                    WebSocketMessage.text(WebSocketText.regional(value^))
                )
            )
        except error:
            return Outcome[
                WebSocketReceive, FailureReason[WebSocketError]
            ].failure(FailureReason[WebSocketError].expected(error^))
    if kind and kind.value() == WebSocketFragmentKind.Binary:
        return Outcome[WebSocketReceive, FailureReason[WebSocketError]].success(
            WebSocketReceive.message(WebSocketMessage.binary(value^))
        )
    return Outcome[WebSocketReceive, FailureReason[WebSocketError]].failure(
        FailureReason[WebSocketError].expected(
            WebSocketError.invalid_message(
                InvalidWebSocketMessage.UnexpectedContinuation
            )
        )
    )
