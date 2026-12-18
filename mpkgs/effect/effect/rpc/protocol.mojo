"""Heterogeneous typed unary registrations behind one owned encoded boundary."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.computation import Effect, EffectConstruction
from ..core.outcome import Outcome
from ..core.encoded import EncodedBytes
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ..cache.index import CacheList
from ..encoding.frame import FrameError, complete_frames
from ..encoding.frame_parts import FrameParts
from .definition import OperationId, RpcVersion, RpcOperationSpec
from .registry import RpcRegistryError
from .typed_handler import RpcHandler
from .wire import RpcWireError, RpcEnvelope, RpcEnvelopePolicy, _freeze
from .server import RpcUnaryServer, RpcServerError


@fieldwise_init
struct _Wire(Movable):
    var error: RpcWireError


@fieldwise_init
struct _Server[E: Movable & Deinitable](Movable):
    var error: RpcServerError[Self.E]


@fieldwise_init
struct _Unknown(Movable):
    var id: OperationId
    var version: RpcVersion


@fieldwise_init
struct _Missing(Movable):
    pass


@fieldwise_init
struct _Extra(Movable):
    pass


@fieldwise_init
struct _Consumed(Movable):
    pass


struct RpcProtocolError[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    comptime Arms = Variant[
        _Wire, _Server[Self.E], _Unknown, _Missing, _Extra, _Consumed
    ]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    @staticmethod
    def wire(var error: RpcWireError) -> Self:
        return Self(Self.Arms(_Wire(error^)))

    @staticmethod
    def server(var error: RpcServerError[Self.E]) -> Self:
        return Self(Self.Arms(_Server[Self.E](error^)))

    @staticmethod
    def unknown_operation(var id: OperationId, version: RpcVersion) -> Self:
        return Self(Self.Arms(_Unknown(id^, version)))

    @staticmethod
    def missing_frame() -> Self:
        return Self(Self.Arms(_Missing()))

    @staticmethod
    def extra_frames() -> Self:
        return Self(Self.Arms(_Extra()))

    @staticmethod
    def input_consumed() -> Self:
        return Self(Self.Arms(_Consumed()))

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self.wire(RpcWireError.memory(error))

    def kind(self) -> Int:
        if self._arm.isa[_Wire]():
            return 0
        if self._arm.isa[_Server[Self.E]]():
            return 1
        if self._arm.isa[_Unknown]():
            return 2
        if self._arm.isa[_Missing]():
            return 3
        if self._arm.isa[_Extra]():
            return 4
        return 5

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


def _server_error[
    E: Movable & Deinitable
](unused: NoneType, var error: RpcServerError[E]) -> RpcProtocolError[E]:
    return .server(error^)


def _frame_bytes[
    E: Movable & Deinitable, R: HasMemory
](
    construction: EffectConstruction[RpcProtocolError[E], R],
    var frame: FrameParts,
    mut env: R,
) -> Effect[EncodedBytes, RpcProtocolError[E], R]:
    from ..encoding.owned import EncodingBytes

    var bytes: EncodingBytes
    try:
        bytes = frame^.into_bytes()
    except error:
        return .from_result_once_with_storage(
            construction,
            .failure(RpcProtocolError[E].wire(RpcWireError.frame(error^))),
        )
    try:
        return .from_result_once_with_storage(
            construction,
            .success(_freeze(bytes.as_slice(), construction.memory())),
        )
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _Entry[E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var spec: RpcOperationSpec
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        EffectConstruction[RpcProtocolError[Self.E], Self.R],
        var RpcEnvelope,
    ) thin -> Effect[EncodedBytes, RpcProtocolError[Self.E], Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcOperationSpec]()
        require_owned_capture[Self.E]()
        # Only register creates this checked server owner/thunk pair. Q/A are
        # erased here after the exact operation codecs and handler are paired.

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.spec.try_clone(), self.owner.try_clone(), self.invoke)


def _invoke[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
    construction: EffectConstruction[RpcProtocolError[E], R],
    var envelope: RpcEnvelope,
) -> Effect[EncodedBytes, RpcProtocolError[E], R]:
    try:
        var server_construction = EffectConstruction[RpcServerError[E], R](
            construction.memory().try_clone(), RpcServerError[E].memory
        )
        var program = pointer.unsafe_bitcast[
            RpcUnaryServer[Q, A, E, R]
        ]()[].handle_envelope(server_construction, envelope^)
        var mapped = program^.map_error_with_storage[
            NoneType, RpcProtocolError[E], _server_error[E]
        ](construction, None)
        return mapped^.flat_map_with_storage[
            EffectConstruction[RpcProtocolError[E], R],
            EncodedBytes,
            _frame_bytes[E, R],
        ](construction, construction.try_clone())
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _Input(Movable):
    var gate: BlockingSpinLock
    var bytes: Optional[EncodedBytes]


@fieldwise_init
struct _Invocation[E: Movable & Deinitable, R: HasMemory](Movable):
    var handlers: CacheList[_Entry[Self.E, Self.R]]
    var input: SharedSlot[_Input]
    var policy: RpcEnvelopePolicy
    var construction: EffectConstruction[RpcProtocolError[Self.E], Self.R]


def _handle[
    E: Movable & Deinitable, R: HasMemory
](capture: _Invocation[E, R], var unused: NoneType, mut env: R) -> Effect[
    EncodedBytes, RpcProtocolError[E], R
]:
    comptime ErrorType = RpcProtocolError[E]
    var bytes: Optional[EncodedBytes] = None
    var input = capture.input._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=input[].gate)):
        if input[].bytes:
            bytes = input[].bytes.take()
    if not bytes:
        return .from_result_once_with_storage(
            capture.construction, .failure(ErrorType.input_consumed())
        )
    var envelope: RpcEnvelope
    try:
        var frames = complete_frames(
            bytes.value().as_span(), capture.policy.frame
        )
        if frames.count == 0:
            return .from_result_once_with_storage(
                capture.construction, .failure(ErrorType.missing_frame())
            )
        if frames.count > 1:
            return .from_result_once_with_storage(
                capture.construction, .failure(ErrorType.extra_frames())
            )
        try:
            envelope = RpcEnvelope.decode(
                frames.payload, capture.policy, capture.construction.memory()
            )
        except error:
            return .from_result_once_with_storage(
                capture.construction, .failure(ErrorType.wire(error^))
            )
    except error:
        return .from_result_once_with_storage(
            capture.construction,
            .failure(ErrorType.wire(RpcWireError.frame(error^))),
        )
    for index in range(len(capture.handlers)):
        ref entry = capture.handlers.get(index)
        if (
            entry.spec.id == envelope.operation
            and entry.spec.version == envelope.version
        ):
            return entry.invoke(
                entry.owner._unsafe_data(), capture.construction, envelope^
            )
    var version = envelope.version
    try:
        return .from_result_once_with_storage(
            capture.construction,
            .failure(
                ErrorType.unknown_operation(
                    envelope.operation.try_clone(), version
                )
            ),
        )
    except error:
        return .construction_refused(capture.construction, error^)


def _unit(unused: NoneType) -> NoneType:
    return None


struct RpcProtocol[E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var _policy: RpcEnvelopePolicy
    var _handlers: CacheList[_Entry[Self.E, Self.R]]
    var _memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self, policy: RpcEnvelopePolicy, memory: PreparedMemory
    ) raises MemoryError:
        self._policy = policy.copy()
        self._handlers = CacheList[_Entry[Self.E, Self.R]](memory)
        self._memory = memory.try_clone()

    @staticmethod
    def new(
        policy: RpcEnvelopePolicy, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(policy, memory)

    @staticmethod
    def from_handler[
        Q: Movable & Deinitable, A: Movable & Deinitable
    ](
        policy: RpcEnvelopePolicy,
        var handler: RpcHandler[Q, A, Self.E, Self.R],
        memory: PreparedMemory,
    ) raises MemoryError -> Outcome[Self, RpcRegistryError]:
        var protocol = Self.new(policy, memory)
        var result = protocol.register(handler^)
        try:
            _ = result^.take()
        except error:
            return .failure(error^)
        return .success(protocol^)

    def register[
        Q: Movable & Deinitable, A: Movable & Deinitable
    ](
        mut self, var handler: RpcHandler[Q, A, Self.E, Self.R]
    ) raises MemoryError -> Outcome[NoneType, RpcRegistryError]:
        ref spec = handler.operation().spec()
        for index in range(len(self._handlers)):
            ref current = self._handlers.get(index).spec
            if current.id == spec.id and current.version == spec.version:
                return .failure(
                    RpcRegistryError(
                        RpcRegistryError.DuplicateOperation if current.kind
                        == spec.kind else RpcRegistryError.OperationKindConflict,
                        spec.id.try_clone(),
                        spec.version,
                    )
                )
        var metadata = spec.try_clone()
        var server = RpcUnaryServer[Q, A, Self.E, Self.R].new(
            handler^, self._policy.copy()
        )
        require_owned_capture[RpcUnaryServer[Q, A, Self.E, Self.R]]()
        var owner = (
            self._memory.reserve[RpcUnaryServer[Q, A, Self.E, Self.R]]()
            .initialize(server^)
            .erase()
            .share()
        )
        var entry = _Entry[Self.E, Self.R](
            metadata^, owner^, _invoke[Q, A, Self.E, Self.R]
        )
        self._handlers.try_reserve_additional(1)
        self._handlers.push_reserved(entry^)
        return .success(None)

    def try_clone(self, memory: PreparedMemory) raises MemoryError -> Self:
        var result = Self.new(self._policy, memory)
        result._handlers.try_reserve_additional(len(self._handlers))
        for index in range(len(self._handlers)):
            result._handlers.push_reserved(
                self._handlers.get(index).try_clone()
            )
        return result^

    def handle(
        self,
        construction: EffectConstruction[RpcProtocolError[Self.E], Self.R],
        var bytes: EncodedBytes,
    ) -> Effect[EncodedBytes, RpcProtocolError[Self.E], Self.R]:
        try:
            var handlers = CacheList[_Entry[Self.E, Self.R]](
                construction.memory()
            )
            handlers.try_reserve_additional(len(self._handlers))
            for index in range(len(self._handlers)):
                handlers.push_reserved(self._handlers.get(index).try_clone())
            var input = (
                construction.memory()
                .reserve[_Input]()
                .initialize(_Input(BlockingSpinLock(), Optional(bytes^)))
                .share()
            )
            var capture = _Invocation[Self.E, Self.R](
                handlers^, input^, self._policy.copy(), construction.try_clone()
            )
            var seed = Effect[
                NoneType, RpcProtocolError[Self.E], Self.R
            ].sync_with_storage[NoneType, _unit](construction, None)
            return seed^.flat_map_with_storage[
                _Invocation[Self.E, Self.R],
                EncodedBytes,
                _handle[Self.E, Self.R],
            ](construction, capture^)
        except error:
            return .construction_refused(construction, error^)
