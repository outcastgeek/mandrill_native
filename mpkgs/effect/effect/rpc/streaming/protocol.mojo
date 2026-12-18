"""Checked heterogeneous stream dispatch through the canonical scoped server."""
from std.utils import Variant
from std.builtin.rebind import rebind, rebind_var
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...core.computation import Effect, EffectConstruction, Exit
from ...core.outcome import Outcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ...cache.index import CacheList
from ...encoding.owned import EncodingBytes
from ...encoding.frame import complete_frames
from ...scope.execution import PreparedScopedExecution
from ..definition import OperationId, RpcVersion, RpcOperationSpec
from ..registry import RpcRegistryError
from ..wire import RpcEnvelope, RpcEnvelopePolicy, RpcEnvelopeKind, RpcWireError
from .types import RpcStreamSession, RpcStreamEnvironment, retain_environment
from .handler import RpcStreamHandler
from .server import RpcStreamServer, RpcStreamServerError


@fieldwise_init
struct _Detail[T: Movable & Deinitable, tag: Int](Movable):
    var value: Self.T

    def take(deinit self) -> Self.T:
        return self.value^


@fieldwise_init
struct _Tag[tag: Int](ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Unknown(Movable):
    var id: OperationId
    var version: RpcVersion


@fieldwise_init
struct _Close[E: Movable & Deinitable, B: Movable & Deinitable](Movable):
    var primary: SharedSlot[_Primary[Self.E, Self.B]]
    var close: Self.B


struct RpcStreamProtocolError[E: Movable & Deinitable, B: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arms = Variant[
        _Detail[RpcWireError, 0],
        _Detail[Self.B, 1],
        _Detail[RpcStreamServerError[Self.E, Self.B], 2],
        _Tag[3],
        _Tag[4],
        _Tag[5],
        _Detail[RpcEnvelopeKind, 6],
        _Unknown,
        _Tag[8],
        _Close[Self.E, Self.B],
    ]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.B]()

    @staticmethod
    def wire(var error: RpcWireError) -> Self:
        return Self(_Detail[RpcWireError, 0](error^))

    @staticmethod
    def transport(var error: Self.B) -> Self:
        return Self(_Detail[Self.B, 1](error^))

    @staticmethod
    def server(var error: RpcStreamServerError[Self.E, Self.B]) -> Self:
        return Self(_Detail[RpcStreamServerError[Self.E, Self.B], 2](error^))

    @staticmethod
    def disconnected() -> Self:
        return Self(_Tag[3]())

    @staticmethod
    def missing_frame() -> Self:
        return Self(_Tag[4]())

    @staticmethod
    def extra_frames() -> Self:
        return Self(_Tag[5]())

    @staticmethod
    def unexpected_kind(var kind: RpcEnvelopeKind) -> Self:
        return Self(_Detail[RpcEnvelopeKind, 6](kind^))

    @staticmethod
    def unknown_operation(var id: OperationId, version: RpcVersion) -> Self:
        return Self(_Unknown(id^, version))

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Tag[8]())

    @staticmethod
    def close_after(
        var primary: Self, var close: Self.B, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(
            _Close[Self.E, Self.B](
                memory.reserve[_Primary[Self.E, Self.B]]()
                .initialize(
                    _Primary[Self.E, Self.B](
                        BlockingSpinLock(),
                        Optional(primary^),
                        memory.try_clone(),
                    )
                )
                .share(),
                close^,
            )
        )

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self.wire(RpcWireError.memory(error))

    def kind(self) -> Int:
        if self._arm.isa[_Detail[RpcWireError, 0]]():
            return 0
        if self._arm.isa[_Detail[Self.B, 1]]():
            return 1
        if self._arm.isa[_Detail[RpcStreamServerError[Self.E, Self.B], 2]]():
            return 2
        if self._arm.isa[_Tag[3]]():
            return 3
        if self._arm.isa[_Tag[4]]():
            return 4
        if self._arm.isa[_Tag[5]]():
            return 5
        if self._arm.isa[_Detail[RpcEnvelopeKind, 6]]():
            return 6
        if self._arm.isa[_Unknown]():
            return 7
        if self._arm.isa[_Tag[8]]():
            return 8
        return 9

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


def _memory[
    E: Movable & Deinitable, B: Movable & Deinitable
](error: MemoryError) -> RpcStreamProtocolError[E, B]:
    return .memory(error)


def _transport[
    E: Movable & Deinitable, B: Movable & Deinitable
](unused: NoneType, var error: B) -> RpcStreamProtocolError[E, B]:
    return .transport(error^)


def _server[
    E: Movable & Deinitable, B: Movable & Deinitable
](
    unused: NoneType, var error: RpcStreamServerError[E, B]
) -> RpcStreamProtocolError[E, B]:
    return .server(error^)


def _unit(unused: NoneType) -> NoneType:
    return None


@fieldwise_init
struct _Primary[E: Movable & Deinitable, B: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var gate: BlockingSpinLock
    var error: Optional[RpcStreamProtocolError[Self.E, Self.B]]
    var memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        RpcStreamProtocolError[Self.E, Self.B].audit_capture()

    def take(mut self) -> RpcStreamProtocolError[Self.E, Self.B]:
        with BlockingScopedLock(Pointer(to=self.gate)):
            if self.error:
                return self.error.take()
        return .input_consumed()


@fieldwise_init
struct _CloseCapture[E: Movable & Deinitable, B: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var gate: BlockingSpinLock
    var primary: Optional[SharedSlot[_Primary[Self.E, Self.B]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        RpcStreamProtocolError[Self.E, Self.B].audit_capture()


def _close_error[
    E: Movable & Deinitable, B: Movable & Deinitable
](
    owner: SharedSlot[_CloseCapture[E, B]], var error: B
) -> RpcStreamProtocolError[E, B]:
    # The primary owner was admitted before invoking close. Closing cannot
    # discard either original error merely because a wrapper allocation fails.
    var state = owner._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=state[].gate)):
        if state[].primary:
            return RpcStreamProtocolError[E, B](
                _Close[E, B](state[].primary.take(), error^)
            )
    return .input_consumed()


def _closed[
    E: Movable & Deinitable, B: Movable & Deinitable, R: HasMemory & Deinitable
](
    capture: Tuple[
        SharedSlot[_Primary[E, B]],
        EffectConstruction[RpcStreamProtocolError[E, B], R],
    ],
    var unused: NoneType,
    mut env: R,
) -> Effect[NoneType, RpcStreamProtocolError[E, B], R]:
    return .from_result_once_with_storage(
        capture[1], .failure(capture[0]._unsafe_mut_pointer()[].take())
    )


def _close_after[
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & Deinitable,
    S: RpcStreamSession,
](
    construction: EffectConstruction[RpcStreamProtocolError[E, B], R],
    session: SharedSlot[S],
    var error: RpcStreamProtocolError[E, B],
) -> Effect[NoneType, RpcStreamProtocolError[E, B], R]:
    comptime assert S.Error == B, "stream protocol session backend must match"
    try:
        var owner = (
            construction.memory()
            .reserve[_Primary[E, B]]()
            .initialize(
                _Primary[E, B](
                    BlockingSpinLock(),
                    Optional(error^),
                    construction.memory().try_clone(),
                )
            )
            .share()
        )
        var native = rebind_var[Effect[NoneType, B, RpcStreamEnvironment]](
            session.value().close()
        )
        var memory = construction.memory().try_clone()
        var close_capture = (
            memory.reserve[_CloseCapture[E, B]]()
            .initialize(
                _CloseCapture[E, B](
                    BlockingSpinLock(), Optional(owner.try_clone())
                )
            )
            .share()
        )
        var mapped = native^.map_error_with[
            SharedSlot[_CloseCapture[E, B]],
            RpcStreamProtocolError[E, B],
            _close_error[E, B],
            _memory[E, B],
        ](close_capture^, memory)
        var bound = mapped^.provide_unclassified[R, retain_environment](
            RpcStreamEnvironment(construction.memory().try_clone()), memory
        )
        comptime Capture = Tuple[
            SharedSlot[_Primary[E, B]],
            EffectConstruction[RpcStreamProtocolError[E, B], R],
        ]
        return bound^.flat_map_with_storage[
            Capture, NoneType, _closed[E, B, R]
        ](construction, (owner^, construction.try_clone()))
    except refusal:
        return .construction_refused(construction, refusal^)


@fieldwise_init
struct _Registered[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var server: RpcStreamServer[Self.Q, Self.C, Self.T, Self.E, Self.R]
    var construction: Optional[
        EffectConstruction[RpcStreamServerError[Self.E, Self.B], Self.R]
    ]
    var execution: Optional[
        PreparedScopedExecution[RpcStreamServerError[Self.E, Self.B]]
    ]
    var refusal: Optional[MemoryError]
    var on_memory: def(MemoryError) thin -> RpcStreamServerError[Self.E, Self.B]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            RpcStreamHandler[Self.Q, Self.C, Self.T, Self.E, Self.R]
        ]()
        require_owned_capture[Self.B]()


@fieldwise_init
struct _Entry[
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & Deinitable,
    S: RpcStreamSession,
](Movable, UnsafeAuditedCapture):
    var spec: RpcOperationSpec
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        EffectConstruction[RpcStreamProtocolError[Self.E, Self.B], Self.R],
        var SharedSlot[Self.S],
        var EncodingBytes,
    ) thin -> Effect[NoneType, RpcStreamProtocolError[Self.E, Self.B], Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcOperationSpec]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.S]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.spec.try_clone(), self.owner.try_clone(), self.invoke)


def _invoke[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & Deinitable,
    S: RpcStreamSession,
](
    pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
    construction: EffectConstruction[RpcStreamProtocolError[E, B], R],
    var session: SharedSlot[S],
    var first: EncodingBytes,
) -> Effect[NoneType, RpcStreamProtocolError[E, B], R]:
    comptime assert S.Error == B, "stream protocol session backend must match"
    ref held = pointer.unsafe_bitcast[_Registered[Q, C, T, E, B, R]]()[]
    var program: Effect[NoneType, RpcStreamServerError[E, B], R]
    if held.refusal:
        program = Effect[NoneType, RpcStreamServerError[E, B], R].refused(
            held.refusal.value().copy(), held.on_memory
        )
    else:
        program = rebind_var[Effect[NoneType, RpcStreamServerError[E, B], R]](
            held.server.serve_prefetched[S](
                rebind[EffectConstruction[RpcStreamServerError[E, S.Error], R]](
                    held.construction.value()
                ),
                rebind[
                    PreparedScopedExecution[RpcStreamServerError[E, S.Error]]
                ](held.execution.value()),
                session,
                first^,
            )
        )
    return program^.map_error_with_storage[
        NoneType, RpcStreamProtocolError[E, B], _server[E, B]
    ](construction, None)


struct RpcStreamProtocol[
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & Deinitable,
    S: RpcStreamSession,
](Movable, UnsafeAuditedCapture):
    var _policy: RpcEnvelopePolicy
    var _handlers: CacheList[_Entry[Self.E, Self.B, Self.R, Self.S]]
    var _memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.S]()

    def __init__(
        out self, policy: RpcEnvelopePolicy, memory: PreparedMemory
    ) raises MemoryError:
        comptime assert (
            Self.S.Error == Self.B
        ), "stream protocol session backend must match"
        self._policy = policy.copy()
        self._handlers = CacheList[_Entry[Self.E, Self.B, Self.R, Self.S]](
            memory
        )
        self._memory = memory.try_clone()

    @staticmethod
    def new(
        policy: RpcEnvelopePolicy, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(policy, memory)

    @staticmethod
    def from_handler[
        Q: Movable & Deinitable,
        C: Movable & Deinitable,
        T: Movable & Deinitable,
    ](
        storage: EffectConstruction[
            RpcStreamServerError[Self.E, Self.B], Self.R
        ],
        execution: PreparedScopedExecution[
            RpcStreamServerError[Self.E, Self.B]
        ],
        policy: RpcEnvelopePolicy,
        var handler: RpcStreamHandler[Q, C, T, Self.E, Self.R],
        memory: PreparedMemory,
    ) raises MemoryError -> Outcome[Self, RpcRegistryError]:
        var protocol = Self.new(policy, memory)
        var registered = protocol.register(storage, execution, handler^)
        try:
            _ = registered^.take()
        except error:
            return .failure(error^)
        return .success(protocol^)

    def register[
        Q: Movable & Deinitable,
        C: Movable & Deinitable,
        T: Movable & Deinitable,
    ](
        mut self,
        storage: EffectConstruction[
            RpcStreamServerError[Self.E, Self.B], Self.R
        ],
        execution: PreparedScopedExecution[
            RpcStreamServerError[Self.E, Self.B]
        ],
        var handler: RpcStreamHandler[Q, C, T, Self.E, Self.R],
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
        var held = _Registered[Q, C, T, Self.E, Self.B, Self.R](
            RpcStreamServer[Q, C, T, Self.E, Self.R].new(
                handler^, self._policy.copy()
            ),
            None,
            None,
            None,
            storage._on_memory,
        )
        try:
            held.construction = storage.try_clone()
            held.execution = execution.try_clone()
        except error:
            held.refusal = error^
        require_owned_capture[_Registered[Q, C, T, Self.E, Self.B, Self.R]]()
        var owner = (
            self._memory.reserve[_Registered[Q, C, T, Self.E, Self.B, Self.R]]()
            .initialize(held^)
            .erase()
            .share()
        )
        var entry = _Entry[Self.E, Self.B, Self.R, Self.S](
            metadata^, owner^, _invoke[Q, C, T, Self.E, Self.B, Self.R, Self.S]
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

    def dispatch_first(
        self,
        construction: EffectConstruction[
            RpcStreamProtocolError[Self.E, Self.B], Self.R
        ],
        session: SharedSlot[Self.S],
        var first: EncodingBytes,
    ) -> Effect[NoneType, RpcStreamProtocolError[Self.E, Self.B], Self.R]:
        var envelope: RpcEnvelope
        try:
            var frames = complete_frames(first.as_slice(), self._policy.frame)
            if frames.count == 0:
                return _close_after(
                    construction,
                    session,
                    RpcStreamProtocolError[Self.E, Self.B].missing_frame(),
                )
            if frames.count > 1:
                return _close_after(
                    construction,
                    session,
                    RpcStreamProtocolError[Self.E, Self.B].extra_frames(),
                )
            try:
                envelope = RpcEnvelope.decode(
                    frames.payload, self._policy, construction.memory()
                )
            except error:
                return _close_after(
                    construction,
                    session,
                    RpcStreamProtocolError[Self.E, Self.B].wire(error^),
                )
        except error:
            return _close_after(
                construction,
                session,
                RpcStreamProtocolError[Self.E, Self.B].wire(
                    RpcWireError.frame(error^)
                ),
            )
        if not envelope.kind.is_request():
            var _, _, _, kind, _, _, _ = envelope^.into_parts()
            return _close_after(
                construction,
                session,
                RpcStreamProtocolError[Self.E, Self.B].unexpected_kind(kind^),
            )
        for index in range(len(self._handlers)):
            ref entry = self._handlers.get(index)
            if (
                entry.spec.id == envelope.operation
                and entry.spec.version == envelope.version
            ):
                try:
                    return entry.invoke(
                        entry.owner._unsafe_data(),
                        construction,
                        session.try_clone(),
                        first^,
                    )
                except error:
                    return .construction_refused(construction, error^)
        var operation, version, _, _, _, _, _ = envelope^.into_parts()
        return _close_after(
            construction,
            session,
            RpcStreamProtocolError[Self.E, Self.B].unknown_operation(
                operation^, version
            ),
        )

    def serve(
        self,
        construction: EffectConstruction[
            RpcStreamProtocolError[Self.E, Self.B], Self.R
        ],
        session: SharedSlot[Self.S],
    ) -> Effect[NoneType, RpcStreamProtocolError[Self.E, Self.B], Self.R]:
        try:
            var capture = _Serve[Self.E, Self.B, Self.R, Self.S](
                self.try_clone(construction.memory()),
                session.try_clone(),
                construction.try_clone(),
            )
            var seed = Effect[
                NoneType, RpcStreamProtocolError[Self.E, Self.B], Self.R
            ].sync_with_storage[NoneType, _unit](construction, None)
            return seed^.flat_map_with_storage[
                _Serve[Self.E, Self.B, Self.R, Self.S],
                NoneType,
                _receive[Self.E, Self.B, Self.R, Self.S],
            ](construction, capture^)
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _Serve[
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & Deinitable,
    S: RpcStreamSession,
](Movable, UnsafeAuditedCapture):
    var protocol: RpcStreamProtocol[Self.E, Self.B, Self.R, Self.S]
    var session: SharedSlot[Self.S]
    var construction: EffectConstruction[
        RpcStreamProtocolError[Self.E, Self.B], Self.R
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        RpcStreamProtocol[Self.E, Self.B, Self.R, Self.S].audit_capture()


def _received[
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & Deinitable,
    S: RpcStreamSession,
](
    capture: _Serve[E, B, R, S],
    var outcome: Outcome[Optional[EncodingBytes], RpcStreamProtocolError[E, B]],
    mut env: R,
) -> Effect[NoneType, RpcStreamProtocolError[E, B], R]:
    var first: Optional[EncodingBytes]
    try:
        first = outcome^.take()
    except error:
        return _close_after(capture.construction, capture.session, error^)
    if not first:
        return _close_after(
            capture.construction,
            capture.session,
            RpcStreamProtocolError[E, B].disconnected(),
        )
    return capture.protocol.dispatch_first(
        capture.construction, capture.session, first.take()
    )


def _receive[
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & Deinitable,
    S: RpcStreamSession,
](capture: _Serve[E, B, R, S], var unused: NoneType, mut env: R) -> Effect[
    NoneType, RpcStreamProtocolError[E, B], R
]:
    comptime assert S.Error == B, "stream protocol session backend must match"
    try:
        var native = rebind_var[
            Effect[Optional[EncodingBytes], B, RpcStreamEnvironment]
        ](capture.session.value().receive_frame())
        var memory = capture.construction.memory().try_clone()
        var mapped = native^.map_error_with[
            NoneType,
            RpcStreamProtocolError[E, B],
            _transport[E, B],
            _memory[E, B],
        ](None, memory)
        var boxed = mapped^.fold_exit_with[
            NoneType,
            Outcome[Optional[EncodingBytes], RpcStreamProtocolError[E, B]],
            RpcStreamProtocolError[E, B],
            _receive_outcome[E, B],
            _memory[E, B],
        ](None, memory)
        var bound = boxed^.provide_unclassified[R, retain_environment](
            RpcStreamEnvironment(env.memory().try_clone()), memory
        )
        var next = _Serve[E, B, R, S](
            capture.protocol.try_clone(capture.construction.memory()),
            capture.session.try_clone(),
            capture.construction.try_clone(),
        )
        return bound^.flat_map_with_storage[
            _Serve[E, B, R, S], NoneType, _received[E, B, R, S]
        ](capture.construction, next^)
    except error:
        return .construction_refused(capture.construction, error^)


def _receive_outcome[
    E: Movable & Deinitable, B: Movable & Deinitable
](
    unused: NoneType,
    var exit: Exit[Optional[EncodingBytes], RpcStreamProtocolError[E, B]],
) -> Exit[
    Outcome[Optional[EncodingBytes], RpcStreamProtocolError[E, B]],
    RpcStreamProtocolError[E, B],
]:
    try:
        return .success(.success(exit^.take()))
    except reason:
        try:
            return .success(.failure(reason^.take_expected()))
        except full:
            return .failure(full^)
