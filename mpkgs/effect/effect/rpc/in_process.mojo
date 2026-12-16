"""In-process channels dispatch through an explicit retained server environment."""
from .client import RpcChannel
from ..core.shared_environment import SharedEnvironment
from ..core.outcome import Outcome
from ..runtime.poll import RunContext
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..memory.storage import SharedSlot
from .protocol import RpcProtocol, RpcProtocolError
from .server import RpcUnaryServer, RpcServerError
from .wire import RpcWireError, _freeze
from ..core.computation import Effect, EffectConstruction
from ..core.encoded import EncodedBytes
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..encoding.frame_parts import FrameParts
from ..encoding.frame import FrameError
from ..encoding.owned import EncodingBytes
from ..memory.storage import HasMemory, PreparedMemory, MemoryError
from ..memory.cleanup import PreparedCleanupConfig
from ..scope.child import AdmittedProgram


def _response[
    E: Movable & Deinitable, R: HasMemory
](
    construction: EffectConstruction[RpcServerError[E], R],
    var frame: FrameParts,
    mut env: R,
) -> Effect[EncodedBytes, RpcServerError[E], R]:
    var bytes: EncodingBytes
    try:
        bytes = frame^.into_bytes()
    except error:
        return .from_result_once_with_storage(
            construction,
            .failure(RpcServerError[E].wire(RpcWireError.frame(error^))),
        )
    try:
        return .from_result_once_with_storage(
            construction,
            .success(_freeze(bytes.as_slice(), construction.memory())),
        )
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _Selected[E: Movable & Deinitable, R: HasMemory](Movable):
    var channel: EffectConstruction[RpcServerError[Self.E], Self.R]
    var construction: EffectConstruction[RpcServerError[Self.E], Self.R]
    var cleanup: PreparedCleanupConfig[RpcServerError[Self.E]]


struct InProcessRpcChannel[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    HandlerR: HasMemory & Deinitable,
](RpcChannel, UnsafeAuditedCapture):
    comptime Error = RpcServerError[Self.E]
    var _server: RpcUnaryServer[Self.Q, Self.A, Self.E, Self.HandlerR]
    var _selected: Optional[_Selected[Self.E, Self.HandlerR]]
    var _environment: Optional[SharedEnvironment[Self.HandlerR]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            RpcUnaryServer[Self.Q, Self.A, Self.E, Self.HandlerR]
        ]()
        require_owned_capture[SharedEnvironment[Self.HandlerR]]()

    def __init__(
        out self,
        var server: RpcUnaryServer[Self.Q, Self.A, Self.E, Self.HandlerR],
    ):
        self._server = server^
        self._selected = None
        self._environment = None

    @staticmethod
    def new(
        var server: RpcUnaryServer[Self.Q, Self.A, Self.E, Self.HandlerR]
    ) -> Self:
        return Self(server^)

    @staticmethod
    def new(
        var server: RpcUnaryServer[Self.Q, Self.A, Self.E, Self.HandlerR],
        var environment: SharedEnvironment[Self.HandlerR],
    ) -> Self:
        var result = Self(server^)
        result._environment = environment^
        return result^

    @staticmethod
    def new_with_storage(
        var server: RpcUnaryServer[Self.Q, Self.A, Self.E, Self.HandlerR],
        channel: EffectConstruction[Self.Error, Self.HandlerR],
        construction: EffectConstruction[Self.Error, Self.HandlerR],
        cleanup: PreparedCleanupConfig[Self.Error],
    ) raises MemoryError -> Self:
        var selected = _Selected[Self.E, Self.HandlerR](
            channel.try_clone(), construction.try_clone(), cleanup.try_clone()
        )
        var result = Self(server^)
        result._selected = selected^
        return result^

    @staticmethod
    def new_with_storage(
        var server: RpcUnaryServer[Self.Q, Self.A, Self.E, Self.HandlerR],
        var environment: SharedEnvironment[Self.HandlerR],
        channel: EffectConstruction[Self.Error, Self.HandlerR],
        construction: EffectConstruction[Self.Error, Self.HandlerR],
        cleanup: PreparedCleanupConfig[Self.Error],
    ) raises MemoryError -> Self:
        var result = Self.new_with_storage(
            server^, channel, construction, cleanup
        )
        result._environment = environment^
        return result^

    def exchange[
        R: HasMemory
    ](self, var request: FrameParts, controls: PreparedMemory) -> Effect[
        EncodedBytes, Self.Error, R
    ]:
        if self._environment:
            return self._provided[R](request^, controls)
        comptime if R == Self.HandlerR:
            return rebind_var[Effect[EncodedBytes, Self.Error, R]](
                self._exchange(request^, controls)
            )
        else:
            return .refused(
                MemoryError(MemoryError.MissingRuntimeStorage),
                Self.Error.memory,
            )

    def _provided[
        R: HasMemory
    ](self, var request: FrameParts, controls: PreparedMemory) -> Effect[
        EncodedBytes, Self.Error, R
    ]:
        var on_memory: def(MemoryError) thin -> Self.Error = Self.Error.memory
        if self._selected:
            on_memory = self._selected.value().channel._on_memory
        var target: EffectConstruction[Self.Error, R]
        try:
            if self._selected:
                target = EffectConstruction[Self.Error, R](
                    self._selected.value().channel.memory().try_clone(),
                    on_memory,
                )
            else:
                target = EffectConstruction[Self.Error, R](
                    controls.try_clone(), on_memory
                )
        except error:
            return .refused(error^, on_memory)
        var bytes: EncodingBytes
        try:
            bytes = request^.into_bytes()
        except error:
            return .from_result_once_with_storage(
                target, .failure(Self.Error.wire(RpcWireError.frame(error^)))
            )
        try:
            var source: EffectConstruction[Self.Error, Self.HandlerR]
            var cleanup: Optional[PreparedCleanupConfig[Self.Error]] = None
            if self._selected:
                source = self._selected.value().construction.try_clone()
                cleanup = self._selected.value().cleanup.try_clone()
            else:
                source = EffectConstruction[Self.Error, Self.HandlerR](
                    controls.try_clone(), Self.Error.memory
                )
            var pending = (
                target.memory()
                .reserve[_PendingBytes]()
                .initialize(_PendingBytes(BlockingSpinLock(), Optional(bytes^)))
                .share()
            )
            var capture = _ServerFactory[Self.Q, Self.A, Self.E, Self.HandlerR](
                self._server.try_clone(), source^, cleanup^, pending^
            )
            var provided = self._environment.value().provide_with[
                FrameParts,
                Self.Error,
                R,
                _ServerFactory[Self.Q, Self.A, Self.E, Self.HandlerR],
                _ServerFactory[Self.Q, Self.A, Self.E, Self.HandlerR].make,
            ](target, capture^)
            var result = provided^.flat_map_with_storage[
                EffectConstruction[Self.Error, R],
                EncodedBytes,
                _response[Self.E, R],
            ](target, target.try_clone())
            if self._selected:
                result._unsafe_cleanup_bound = (
                    self._selected.value().cleanup.retained_entries()
                )
            else:
                result._unsafe_cleanup_bound = 0
            return result^
        except error:
            return .construction_refused(target, error^)

    def _exchange(
        self, var request: FrameParts, controls: PreparedMemory
    ) -> Effect[EncodedBytes, Self.Error, Self.HandlerR]:
        var construction: EffectConstruction[Self.Error, Self.HandlerR]
        var on_memory: def(MemoryError) thin -> Self.Error = Self.Error.memory
        if self._selected:
            on_memory = self._selected.value().channel._on_memory
        try:
            if self._selected:
                construction = self._selected.value().channel.try_clone()
            else:
                construction = EffectConstruction[Self.Error, Self.HandlerR](
                    controls.try_clone(), Self.Error.memory
                )
        except error:
            return .refused(error^, on_memory)
        var bytes: EncodingBytes
        try:
            bytes = request^.into_bytes()
        except error:
            return .from_result_once_with_storage(
                construction,
                .failure(Self.Error.wire(RpcWireError.frame(error^))),
            )
        try:
            var program: Effect[FrameParts, Self.Error, Self.HandlerR]
            if self._selected:
                var pending = (
                    construction.memory()
                    .reserve[_PendingBytes]()
                    .initialize(
                        _PendingBytes(BlockingSpinLock(), Optional(bytes^))
                    )
                    .share()
                )
                var factory = _ServerFactory[
                    Self.Q, Self.A, Self.E, Self.HandlerR
                ](
                    self._server.try_clone(),
                    self._selected.value().construction.try_clone(),
                    Optional(self._selected.value().cleanup.try_clone()),
                    pending^,
                )
                comptime Capture = _SameCapture[
                    Self.Q, Self.A, Self.E, Self.HandlerR
                ]
                var capture = (
                    construction.memory()
                    .reserve[Capture]()
                    .initialize(Capture(factory^, construction.try_clone()))
                    .share()
                )
                program = Effect[
                    FrameParts, Self.Error, Self.HandlerR
                ].unsafe_pending_reason_with_storage[
                    SharedSlot[Capture],
                    Capture.Controls.Operation,
                    Capture.start,
                ](
                    construction, capture^
                )
            else:
                program = self._server.handle(
                    construction,
                    _freeze(bytes.as_slice(), construction.memory()),
                )
            var result = program^.flat_map_with_storage[
                EffectConstruction[Self.Error, Self.HandlerR],
                EncodedBytes,
                _response[Self.E, Self.HandlerR],
            ](construction, construction.try_clone())
            if self._selected:
                result._unsafe_cleanup_bound = (
                    self._selected.value().cleanup.retained_entries()
                )
            else:
                result._unsafe_cleanup_bound = 0
            return result^
        except error:
            return .construction_refused(construction, error^)


struct InProcessRpcProtocolChannel[
    E: Movable & Deinitable, HandlerR: HasMemory & Deinitable
](RpcChannel, UnsafeAuditedCapture):
    comptime Error = RpcProtocolError[Self.E]
    var _protocol: RpcProtocol[Self.E, Self.HandlerR]
    var _environment: Optional[SharedEnvironment[Self.HandlerR]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcProtocol[Self.E, Self.HandlerR]]()
        require_owned_capture[SharedEnvironment[Self.HandlerR]]()

    def __init__(out self, var protocol: RpcProtocol[Self.E, Self.HandlerR]):
        self._protocol = protocol^
        self._environment = None

    @staticmethod
    def new(var protocol: RpcProtocol[Self.E, Self.HandlerR]) -> Self:
        return Self(protocol^)

    @staticmethod
    def new(
        var protocol: RpcProtocol[Self.E, Self.HandlerR],
        var environment: SharedEnvironment[Self.HandlerR],
    ) -> Self:
        var result = Self(protocol^)
        result._environment = environment^
        return result^

    def exchange[
        R: HasMemory
    ](self, var request: FrameParts, controls: PreparedMemory) -> Effect[
        EncodedBytes, Self.Error, R
    ]:
        if self._environment:
            return self._provided[R](request^, controls)
        comptime if R == Self.HandlerR:
            return rebind_var[Effect[EncodedBytes, Self.Error, R]](
                self._exchange(request^, controls)
            )
        else:
            return .refused(
                MemoryError(MemoryError.MissingRuntimeStorage),
                Self.Error.memory,
            )

    def _provided[
        R: HasMemory
    ](self, var request: FrameParts, controls: PreparedMemory) -> Effect[
        EncodedBytes, Self.Error, R
    ]:
        var target: EffectConstruction[Self.Error, R]
        try:
            target = EffectConstruction[Self.Error, R](
                controls.try_clone(), Self.Error.memory
            )
        except error:
            return .refused(error^, Self.Error.memory)
        var bytes: EncodingBytes
        try:
            bytes = request^.into_bytes()
        except error:
            return .from_result_once_with_storage(
                target, .failure(Self.Error.wire(RpcWireError.frame(error^)))
            )
        try:
            var source = EffectConstruction[Self.Error, Self.HandlerR](
                controls.try_clone(), Self.Error.memory
            )
            var pending = (
                target.memory()
                .reserve[_PendingBytes]()
                .initialize(_PendingBytes(BlockingSpinLock(), Optional(bytes^)))
                .share()
            )
            var capture = _ProtocolFactory[Self.E, Self.HandlerR](
                self._protocol.try_clone(controls), source^, pending^
            )
            return self._environment.value().provide_with[
                EncodedBytes,
                Self.Error,
                R,
                _ProtocolFactory[Self.E, Self.HandlerR],
                _ProtocolFactory[Self.E, Self.HandlerR].make,
            ](target, capture^)
        except error:
            return .construction_refused(target, error^)

    def _exchange(
        self, var request: FrameParts, controls: PreparedMemory
    ) -> Effect[EncodedBytes, Self.Error, Self.HandlerR]:
        var construction: EffectConstruction[Self.Error, Self.HandlerR]
        try:
            construction = EffectConstruction[Self.Error, Self.HandlerR](
                controls.try_clone(), Self.Error.memory
            )
        except error:
            return .refused(error^, Self.Error.memory)
        var bytes: EncodingBytes
        try:
            bytes = request^.into_bytes()
        except error:
            return .from_result_once_with_storage(
                construction,
                .failure(Self.Error.wire(RpcWireError.frame(error^))),
            )
        try:
            return self._protocol.handle(
                construction, _freeze(bytes.as_slice(), controls)
            )
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _PendingBytes(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var bytes: Optional[EncodingBytes]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[EncodingBytes]()

    def take(mut self) -> Optional[EncodingBytes]:
        with BlockingScopedLock(Pointer(to=self.gate)):
            if self.bytes:
                return self.bytes.take()
        return None


@fieldwise_init
struct _ServerFactory[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var server: RpcUnaryServer[Self.Q, Self.A, Self.E, Self.R]
    var construction: EffectConstruction[RpcServerError[Self.E], Self.R]
    var cleanup: Optional[PreparedCleanupConfig[RpcServerError[Self.E]]]
    var bytes: SharedSlot[_PendingBytes]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcUnaryServer[Self.Q, Self.A, Self.E, Self.R]]()

    @staticmethod
    def make(
        capture: Self, mut env: Self.R, context: RunContext
    ) raises MemoryError -> Effect[FrameParts, RpcServerError[Self.E], Self.R]:
        # SharedEnvironment has admitted the actual FrameParts/ServerError
        # terminal and captured context before this affine request is claimed.
        var bytes = capture.bytes._unsafe_mut_pointer()[].take()
        if not bytes:
            return .from_result_once_with_storage(
                capture.construction,
                .failure(RpcServerError[Self.E].input_consumed()),
            )
        var encoded = _freeze(
            bytes.value().as_slice(), capture.construction.memory()
        )
        if capture.cleanup:
            return capture.server.handle_with_storage(
                capture.construction, capture.cleanup.value(), encoded^
            )
        return capture.server.handle(capture.construction, encoded^)


@fieldwise_init
struct _ProtocolFactory[E: Movable & Deinitable, R: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var protocol: RpcProtocol[Self.E, Self.R]
    var construction: EffectConstruction[RpcProtocolError[Self.E], Self.R]
    var bytes: SharedSlot[_PendingBytes]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcProtocol[Self.E, Self.R]]()

    @staticmethod
    def make(
        capture: Self, mut env: Self.R, context: RunContext
    ) raises MemoryError -> Effect[
        EncodedBytes, RpcProtocolError[Self.E], Self.R
    ]:
        var bytes = capture.bytes._unsafe_mut_pointer()[].take()
        if not bytes:
            return .from_result_once_with_storage(
                capture.construction,
                .failure(RpcProtocolError[Self.E].input_consumed()),
            )
        return capture.protocol.handle(
            capture.construction,
            _freeze(bytes.value().as_slice(), capture.construction.memory()),
        )


@fieldwise_init
struct _Identity[E: Movable & Deinitable](Movable, def(var E) -> E):
    def __call__(self, var error: Self.E) -> Self.E:
        return error^


@fieldwise_init
struct _SameCapture[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    comptime Error = RpcServerError[Self.E]
    comptime Controls = AdmittedProgram[
        FrameParts, Self.Error, Self.Error, Self.R, _Identity[Self.Error]
    ]
    var factory: _ServerFactory[Self.Q, Self.A, Self.E, Self.R]
    var channel: EffectConstruction[Self.Error, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_ServerFactory[Self.Q, Self.A, Self.E, Self.R]]()

    @staticmethod
    def start(
        owner: SharedSlot[Self], mut env: Self.R, context: RunContext
    ) raises MemoryError -> Self.Controls.Operation:
        var controls = Self.Controls.admit(
            owner.value().channel,
            owner.value().factory.cleanup.value(),
            _Identity[Self.Error](),
            context,
            env.memory(),
        )
        var program = _ServerFactory[Self.Q, Self.A, Self.E, Self.R].make(
            owner.value().factory, env, context
        )
        return controls^._unsafe_attach(program^, env)
