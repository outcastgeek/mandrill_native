"""Typed addressed RPC dispatch over the canonical envelope and Effect graph."""
from std.utils import Variant
from .typed import ClusterAddress
from .identity import ClusterEntityType
from .types import SavedReply, ReplyKind
from .executor import ClusterExecutor
from ..rpc.definition import OperationId, RpcVersion
from ..rpc.typed_handler import RpcHandler
from ..rpc.wire import (
    RpcEnvelope,
    RpcEnvelopePolicy,
    RpcEnvelopeKind,
    RpcWireError,
    _freeze,
    _policy,
)
from ..encoding.frame_decoder import FrameDecoder
from ..encoding.frame_parts import FrameParts
from ..core.encoded import EncodedBytes
from ..core.computation import Effect, EffectConstruction, Exit, HasMemory
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.buffer import PreparedValues
from ..encoding.owned import EncodingBytes
from ..memory.storage import PreparedMemory, MemoryError, SharedErasedLease
from ..cache.index import CacheList
from ..schema.json import JsonValue
from ..schema.issue import SchemaIssue
from ..schema.validation import check_json_limits


@fieldwise_init
struct _DispatchTag[code: Int](ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Wire(Movable):
    var error: RpcWireError


@fieldwise_init
struct _Schema[request: Bool](Movable):
    var issue: SchemaIssue


@fieldwise_init
struct _Identity(Movable):
    var entity_type: ClusterEntityType
    var operation: OperationId
    var version: RpcVersion

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.entity_type.try_clone(),
            self.operation.try_clone(),
            self.version,
        )


@fieldwise_init
struct _UnexpectedKind(Movable):
    var kind: RpcEnvelopeKind


struct EntityRegistrationError(Movable):
    var duplicate: _Identity

    def __init__(out self, var duplicate: _Identity):
        self.duplicate = duplicate^


struct EntityDispatchError(Movable, UnsafeAuditedCapture):
    comptime Wire = 1
    comptime RequestSchema = 2
    comptime ReplySchema = 3
    comptime UnknownOperation = 4
    comptime WrongOperation = 5
    comptime AddressMismatch = 6
    comptime UnexpectedKind = 7
    comptime UnexpectedExpectedError = 8
    comptime MissingFrame = 9
    comptime ExtraFrames = 10
    comptime InputConsumed = 11
    comptime Arm = Variant[
        _Wire,
        _Schema[True],
        _Schema[False],
        _Identity,
        _DispatchTag[5],
        _DispatchTag[6],
        _UnexpectedKind,
        _DispatchTag[8],
        _DispatchTag[9],
        _DispatchTag[10],
        _DispatchTag[11],
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcWireError]()
        require_owned_capture[SchemaIssue]()
        require_owned_capture[_Identity]()

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(_Wire(RpcWireError.memory(error)))

    @staticmethod
    def wire(var error: RpcWireError) -> Self:
        return Self(_Wire(error^))

    @staticmethod
    def request_schema(var issue: SchemaIssue) -> Self:
        return Self(_Schema[True](issue^))

    @staticmethod
    def reply_schema(var issue: SchemaIssue) -> Self:
        return Self(_Schema[False](issue^))

    @staticmethod
    def input_consumed() -> Self:
        return Self(_DispatchTag[11]())

    def kind(self) -> Int:
        if self._arm.isa[_Wire]():
            return 1
        if self._arm.isa[_Schema[True]]():
            return 2
        if self._arm.isa[_Schema[False]]():
            return 3
        if self._arm.isa[_Identity]():
            return 4
        if self._arm.isa[_UnexpectedKind]():
            return 7
        comptime for code in range(5, 12):
            comptime if code == 7:
                continue
            if self._arm.isa[_DispatchTag[code]]():
                return code
        return 0


@fieldwise_init
struct _Entry[R: HasMemory](Movable, UnsafeAuditedCapture):
    var identity: _Identity
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        ClusterAddress,
        var RpcEnvelope,
        RpcEnvelopePolicy,
        EffectConstruction[EntityDispatchError, Self.R],
    ) thin -> Effect[SavedReply[EncodedBytes], EntityDispatchError, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_Identity]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.identity.try_clone(), self.owner.try_clone(), self.invoke
        )


@fieldwise_init
struct _Addressed[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def(ClusterAddress, Q) -> Bool,
](Movable, UnsafeAuditedCapture):
    var handler: RpcHandler[Self.Q, Self.A, Self.E, Self.R]
    var accepts: Self.F

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcHandler[Self.Q, Self.A, Self.E, Self.R]]()
        require_owned_capture[Self.F]()

    @staticmethod
    def either(
        capture: NoneType, var source: Exit[Self.A, Self.E]
    ) -> Exit[Outcome[Self.A, Self.E], Self.E]:
        return Effect[Self.A, Self.E, Self.R]._either(source^)

    @staticmethod
    def unexpected(capture: NoneType, var error: Self.E) -> EntityDispatchError:
        return EntityDispatchError(_DispatchTag[8]())

    @staticmethod
    def invoke(
        owner: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        address: ClusterAddress,
        var envelope: RpcEnvelope,
        policy: RpcEnvelopePolicy,
        construction: EffectConstruction[EntityDispatchError, Self.R],
    ) -> Effect[SavedReply[EncodedBytes], EntityDispatchError, Self.R]:
        ref source = owner.unsafe_bitcast[Self]()[]
        comptime Result = Effect[
            SavedReply[EncodedBytes], EntityDispatchError, Self.R
        ]
        try:
            if (
                envelope.operation != source.handler.operation().spec().id
                or envelope.version != source.handler.operation().spec().version
            ):
                return Result.from_exit_once_with_storage(
                    construction,
                    .failure(.expected(EntityDispatchError(_DispatchTag[5]()))),
                )
            if not envelope.kind.is_request():
                return Result.from_exit_once_with_storage(
                    construction,
                    .failure(
                        .expected(
                            EntityDispatchError(
                                _UnexpectedKind(envelope.kind.copy())
                            )
                        )
                    ),
                )
            var request: Self.Q
            try:
                check_json_limits(
                    envelope.payload,
                    _policy(source.handler.operation().limits()),
                )
                request = (
                    source.handler.operation()
                    .request_codec()
                    .decode_ref(envelope.payload)
                )
            except issue:
                return Result.from_exit_once_with_storage(
                    construction,
                    .failure(
                        .expected(EntityDispatchError.request_schema(issue^))
                    ),
                )
            if not source.accepts(address, request):
                return Result.from_exit_once_with_storage(
                    construction,
                    .failure(.expected(EntityDispatchError(_DispatchTag[6]()))),
                )
            var memory = construction.memory().try_clone()
            var reply = _Reply[Self.Q, Self.A, Self.E, Self.R](
                source.handler.try_clone(),
                envelope^,
                policy.copy(),
                memory.try_clone(),
                construction._on_memory,
            )
            var call = source.handler.call(
                request^
            ).fold_exit_with_unclassified[
                NoneType, Outcome[Self.A, Self.E], Self.either
            ](
                None, memory
            )
            var classified = call^.map_error_with_storage[
                NoneType, EntityDispatchError, Self.unexpected
            ](construction, None)
            return classified^.fold_exit_with_storage[
                type_of(reply),
                SavedReply[EncodedBytes],
                EntityDispatchError,
                _Reply[Self.Q, Self.A, Self.E, Self.R].finish,
            ](construction, reply^)
        except error:
            return Result.construction_refused(construction, error^)


@fieldwise_init
struct _Reply[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var handler: RpcHandler[Self.Q, Self.A, Self.E, Self.R]
    var envelope: RpcEnvelope
    var policy: RpcEnvelopePolicy
    var memory: PreparedMemory
    var on_memory: def(MemoryError) thin -> EntityDispatchError

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcHandler[Self.Q, Self.A, Self.E, Self.R]]()
        require_owned_capture[RpcEnvelope]()

    @staticmethod
    def finish(
        capture: Self,
        var source: Exit[Outcome[Self.A, Self.E], EntityDispatchError],
    ) -> Exit[SavedReply[EncodedBytes], EntityDispatchError]:
        var result: Outcome[Self.A, Self.E]
        try:
            result = source^.take()
        except reason:
            return .failure(reason^)
        try:
            var envelope = capture.envelope.try_clone()
            var succeeded = result.is_success()
            try:
                var payload: JsonValue
                var value: Optional[Self.A] = None
                var domain: Optional[Self.E] = None
                try:
                    value = Optional[Self.A](value=result^.take())
                except error:
                    domain = Optional[Self.E](value=error^)
                if succeeded:
                    payload = (
                        capture.handler.operation()
                        .success_codec()
                        .encode_ref(value.value())
                    )
                else:
                    payload = (
                        capture.handler.operation()
                        .error_codec()
                        .encode_ref(domain.value())
                    )
                envelope.payload = payload^
                envelope.kind = (
                    RpcEnvelopeKind.success() if succeeded else RpcEnvelopeKind.domain_error()
                )
                check_json_limits(
                    envelope.payload,
                    _policy(capture.handler.operation().limits()),
                )
            except issue:
                return .failure(
                    .expected(EntityDispatchError.reply_schema(issue^))
                )
            envelope.sequence = None
            var kind = (
                ReplyKind.Success.code() if succeeded else ReplyKind.DomainError.code()
            )
            var frame: FrameParts
            try:
                frame = envelope.encode(capture.policy, capture.memory)
            except error:
                return .failure(.expected(EntityDispatchError.wire(error^)))
            var bytes: EncodingBytes
            try:
                bytes = frame^.into_bytes()
            except error:
                return .failure(
                    .expected(
                        EntityDispatchError.wire(RpcWireError.frame(error^))
                    )
                )
            return .success(
                SavedReply(kind, _freeze(bytes.as_slice(), capture.memory))
            )
        except error:
            return .failure(.expected(capture.on_memory(error)))


@fieldwise_init
struct _Request(Movable):
    var address: ClusterAddress
    var bytes: EncodedBytes


@fieldwise_init
struct _Dispatch[R: HasMemory](Movable):
    var dispatcher: EntityDispatcher[Self.R]
    var address: ClusterAddress

    @staticmethod
    def invoke(
        capture: Self, var envelope: RpcEnvelope, mut env: Self.R
    ) -> Effect[SavedReply[EncodedBytes], EntityDispatchError, Self.R]:
        for index in range(len(capture.dispatcher.entries)):
            ref entry = capture.dispatcher.entries.get(index)
            if (
                entry.identity.entity_type.equals(capture.address.entity_type)
                and entry.identity.operation == envelope.operation
                and entry.identity.version == envelope.version
            ):
                return entry.invoke(
                    entry.owner._unsafe_data(),
                    capture.address,
                    envelope^,
                    capture.dispatcher.policy,
                    capture.dispatcher.construction,
                )
        try:
            var missing = _Identity(
                capture.address.entity_type.try_clone(),
                envelope.operation.try_clone(),
                envelope.version,
            )
            return .from_exit_once_with_storage(
                capture.dispatcher.construction,
                .failure(.expected(EntityDispatchError(missing^))),
            )
        except error:
            return .construction_refused(
                capture.dispatcher.construction, error^
            )


struct EntityDispatcher[R: HasMemory](ClusterExecutor, UnsafeAuditedCapture):
    comptime Environment = Self.R
    comptime Error = EntityDispatchError
    comptime Bytes = EncodedBytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_Entry[Self.R]]()

    var policy: RpcEnvelopePolicy
    var construction: EffectConstruction[EntityDispatchError, Self.R]
    var entries: CacheList[_Entry[Self.R]]

    @staticmethod
    def new(
        policy: RpcEnvelopePolicy,
        construction: EffectConstruction[EntityDispatchError, Self.R],
    ) raises MemoryError -> Self:
        return Self(
            policy.copy(),
            EffectConstruction[EntityDispatchError, Self.R](
                construction.memory().try_clone(), construction._on_memory
            ),
            CacheList[_Entry[Self.R]](construction.memory()),
        )

    def __init__(
        out self,
        policy: RpcEnvelopePolicy,
        var construction: EffectConstruction[EntityDispatchError, Self.R],
        var entries: CacheList[_Entry[Self.R]],
    ):
        self.policy = policy.copy()
        self.construction = construction^
        self.entries = entries^

    @staticmethod
    def from_handler[
        Q: Movable & Deinitable,
        A: Movable & Deinitable,
        E: Movable & Deinitable,
    ](
        policy: RpcEnvelopePolicy,
        entity_type: ClusterEntityType,
        handler: RpcHandler[Q, A, E, Self.R],
        construction: EffectConstruction[EntityDispatchError, Self.R],
    ) raises MemoryError -> Outcome[Self, EntityRegistrationError]:
        var result = Self.new(policy, construction)
        var registered = result.register(entity_type, handler)
        try:
            _ = registered^.take()
        except error:
            return .failure(error^)
        return .success(result^)

    @staticmethod
    def from_addressed_handler[
        Q: Movable & Deinitable,
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        F: def(ClusterAddress, Q) -> Bool,
    ](
        policy: RpcEnvelopePolicy,
        entity_type: ClusterEntityType,
        handler: RpcHandler[Q, A, E, Self.R],
        var accepts: F,
        construction: EffectConstruction[EntityDispatchError, Self.R],
    ) raises MemoryError -> Outcome[Self, EntityRegistrationError]:
        var result = Self.new(policy, construction)
        var registered = result.register_addressed(
            entity_type, handler, accepts^
        )
        try:
            _ = registered^.take()
        except error:
            return .failure(error^)
        return .success(result^)

    def register[
        Q: Movable & Deinitable,
        A: Movable & Deinitable,
        E: Movable & Deinitable,
    ](
        mut self,
        entity_type: ClusterEntityType,
        handler: RpcHandler[Q, A, E, Self.R],
    ) raises MemoryError -> Outcome[NoneType, EntityRegistrationError]:
        return self.register_addressed(entity_type, handler, _AcceptAll[Q]())

    def try_clone(self) raises MemoryError -> Self:
        var result = Self.new(self.policy, self.construction)
        for index in range(len(self.entries)):
            result.entries.append(self.entries.get(index).try_clone())
        return result^

    def register_addressed[
        Q: Movable & Deinitable,
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        F: def(ClusterAddress, Q) -> Bool,
    ](
        mut self,
        entity_type: ClusterEntityType,
        handler: RpcHandler[Q, A, E, Self.R],
        var accepts: F,
    ) raises MemoryError -> Outcome[NoneType, EntityRegistrationError]:
        var identity = _Identity(
            entity_type.try_clone(),
            handler.operation().spec().id.try_clone(),
            handler.operation().spec().version,
        )
        for index in range(len(self.entries)):
            ref previous = self.entries.get(index).identity
            if (
                previous.entity_type.equals(entity_type)
                and previous.operation == identity.operation
                and previous.version == identity.version
            ):
                return .failure(EntityRegistrationError(identity^))
        comptime Captured = _Addressed[Q, A, E, Self.R, F]
        require_owned_capture[Captured]()
        var owner = (
            self.construction.memory()
            .reserve[Captured]()
            .initialize(Captured(handler.try_clone(), accepts^))
            .erase()
            .share()
        )
        self.entries.append(_Entry[Self.R](identity^, owner^, Captured.invoke))
        return .success(None)

    def execute(
        self, var address: ClusterAddress, var encoded_request: EncodedBytes
    ) -> Effect[SavedReply[EncodedBytes], EntityDispatchError, Self.R]:
        comptime Result = Effect[
            SavedReply[EncodedBytes], EntityDispatchError, Self.R
        ]
        try:
            var capture = _Input[Self.R](
                encoded_request^,
                self.policy.copy(),
                self.construction._on_memory,
            )
            var dispatch = _Dispatch[Self.R](self.try_clone(), address^)
            return (
                Effect[RpcEnvelope, EntityDispatchError, Self.R]
                .once_reason_with_storage[
                    type_of(capture),
                    _Input[Self.R].decode,
                    EntityDispatchError.input_consumed,
                ](self.construction, capture^)
                .flat_map_with_storage[
                    type_of(dispatch),
                    SavedReply[EncodedBytes],
                    _Dispatch[Self.R].invoke,
                ](self.construction, dispatch^)
            )
        except error:
            return Result.construction_refused(self.construction, error^)


@fieldwise_init
struct _Input[R: HasMemory](Movable, UnsafeAuditedCapture):
    var bytes: EncodedBytes
    var policy: RpcEnvelopePolicy
    var on_memory: def(MemoryError) thin -> EntityDispatchError

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[EncodedBytes]()

    @staticmethod
    def decode(
        var input: Self, mut env: Self.R
    ) -> Exit[RpcEnvelope, EntityDispatchError]:
        try:
            var decoder = FrameDecoder.new(input.policy.frame, env.memory())
            var frames = decoder.push(input.bytes.as_span())
            var complete: PreparedValues[EncodingBytes]
            try:
                complete = frames^.take()
            except failed:
                var error = failed.error.copy()
                return .failure(
                    .expected(
                        EntityDispatchError.wire(RpcWireError.frame(error^))
                    )
                )
            try:
                decoder.finish()
            except error:
                return .failure(
                    .expected(
                        EntityDispatchError.wire(RpcWireError.frame(error^))
                    )
                )
            if len(complete) == 0:
                return .failure(
                    .expected(EntityDispatchError(_DispatchTag[9]()))
                )
            if len(complete) != 1:
                return .failure(
                    .expected(EntityDispatchError(_DispatchTag[10]()))
                )
            try:
                return .success(
                    RpcEnvelope.decode(
                        complete.as_span()[0].as_slice(),
                        input.policy,
                        env.memory(),
                    )
                )
            except error:
                return .failure(.expected(EntityDispatchError.wire(error^)))
        except error:
            return .failure(.expected(input.on_memory(error)))


@fieldwise_init
struct _AcceptAll[Q: Movable & Deinitable](
    Movable, def(ClusterAddress, Q) -> Bool
):
    def __call__(self, address: ClusterAddress, request: Self.Q) -> Bool:
        return True
