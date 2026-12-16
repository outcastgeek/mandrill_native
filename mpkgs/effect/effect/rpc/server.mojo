"""Cold unary request execution in the caller's original environment."""
from std.atomic import Atomic
from std.utils import Variant
from .typed_handler import RpcHandler
from .typed_operation import RpcOperation
from .definition import RpcCallId, OperationId, RpcVersion
from .wire import (
    RpcEnvelope,
    RpcEnvelopePolicy,
    RpcEnvelopeKind,
    RpcWireError,
    RpcMetadata,
    decode_envelope,
)
from ..core.computation import Effect, EffectConstruction, Exit, _capacity_exit
from ..runtime.poll import RunContext, PendingOperation
from ..core.outcome import FailureReason, Defect
from ..core.defect import LibraryDefect
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.encoded import EncodedBytes
from ..encoding.frame import complete_frames
from ..encoding.frame_parts import FrameParts
from ..schema.json import JsonValue
from ..schema.issue import SchemaIssue
from ..schema.validation import check_json_limits
from ..schema.context import (
    ParsePolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from ..memory.storage import HasMemory, PreparedMemory, MemoryError, SharedSlot
from ..memory.cleanup import PreparedCleanupConfig, PreparedExitMapper
from ..scope.child import AdmittedProgram


@fieldwise_init
struct _Detail[T: Movable & Deinitable, tag: Int](Movable):
    var value: Self.T

    def take(deinit self) -> Self.T:
        return self.value^


@fieldwise_init
struct _Tag[tag: Int](ImplicitlyCopyable):
    pass


struct RpcServerError[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    comptime Arm = Variant[
        _Detail[MemoryError, 0],
        _Detail[RpcWireError, 1],
        _Tag[2],
        _Detail[RpcEnvelopeKind, 3],
        _Detail[SchemaIssue, 4],
        _Detail[SchemaIssue, 5],
        _Detail[Self.E, 6],
        _Tag[7],
        _Tag[8],
        _Tag[9],
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[SchemaIssue]()

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(_Detail[MemoryError, 0](error.copy()))

    @staticmethod
    def wire(var error: RpcWireError) -> Self:
        return Self(_Detail[RpcWireError, 1](error^))

    @staticmethod
    def operation_mismatch() -> Self:
        return Self(_Tag[2]())

    @staticmethod
    def unexpected_request_kind(var kind: RpcEnvelopeKind) -> Self:
        return Self(_Detail[RpcEnvelopeKind, 3](kind^))

    @staticmethod
    def request_schema(var error: SchemaIssue) -> Self:
        return Self(_Detail[SchemaIssue, 4](error^))

    @staticmethod
    def response_schema(var error: SchemaIssue) -> Self:
        return Self(_Detail[SchemaIssue, 5](error^))

    @staticmethod
    def handler(var error: Self.E) -> Self:
        return Self(_Detail[Self.E, 6](error^))

    @staticmethod
    def missing_request() -> Self:
        return Self(_Tag[7]())

    @staticmethod
    def extra_requests() -> Self:
        return Self(_Tag[8]())

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Tag[9]())

    def is_handler(self) -> Bool:
        return self._arm.isa[_Detail[Self.E, 6]]()

    def is_memory(self) -> Bool:
        return self._arm.isa[_Detail[MemoryError, 0]]()

    def is_input_consumed(self) -> Bool:
        return self._arm.isa[_Tag[9]]()

    def is_missing_request(self) -> Bool:
        return self._arm.isa[_Tag[7]]()

    def is_extra_requests(self) -> Bool:
        return self._arm.isa[_Tag[8]]()

    def is_operation_mismatch(self) -> Bool:
        return self._arm.isa[_Tag[2]]()

    def is_request_schema(self) -> Bool:
        return self._arm.isa[_Detail[SchemaIssue, 4]]()

    def is_response_schema(self) -> Bool:
        return self._arm.isa[_Detail[SchemaIssue, 5]]()

    def take_handler(deinit self) -> Self.E:
        return self._arm^.unwrap[_Detail[Self.E, 6]]().take()


@fieldwise_init
struct _Decoded[Q: Movable & Deinitable, Target: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var request: Self.Q
    var call: RpcCallId
    var metadata: RpcMetadata
    var mapper: Optional[PreparedExitMapper[Self.Target]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.Target]()

    def into_parts(
        deinit self,
    ) -> Tuple[
        Self.Q,
        RpcCallId,
        RpcMetadata,
        Optional[PreparedExitMapper[Self.Target]],
    ]:
        return self.request^, self.call^, self.metadata^, self.mapper^


@fieldwise_init
struct _Reply[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var operation: RpcOperation[Self.Q, Self.A, Self.E]
    var call: RpcCallId
    var metadata: Optional[RpcMetadata]
    var policy: RpcEnvelopePolicy
    var memory: PreparedMemory
    var on_memory: Optional[def(MemoryError) thin -> RpcServerError[Self.E]]
    var mapper: Optional[PreparedExitMapper[RpcServerError[Self.E]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcOperation[Self.Q, Self.A, Self.E]]()


@fieldwise_init
struct _Wrap[E: Movable & Deinitable](Movable, def(var E) -> RpcServerError[E]):
    def __call__(self, var error: Self.E) -> RpcServerError[Self.E]:
        return RpcServerError[Self.E].handler(error^)


struct _Run[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var server: RpcUnaryServer[Self.Q, Self.A, Self.E, Self.R]
    var construction: EffectConstruction[RpcServerError[Self.E], Self.R]
    var cleanup: Optional[PreparedCleanupConfig[RpcServerError[Self.E]]]
    var pending: Optional[Variant[EncodedBytes, RpcEnvelope]]
    var claimed: Atomic[Int64]

    def __init__(
        out self,
        var server: RpcUnaryServer[Self.Q, Self.A, Self.E, Self.R],
        var construction: EffectConstruction[RpcServerError[Self.E], Self.R],
        var cleanup: Optional[PreparedCleanupConfig[RpcServerError[Self.E]]],
        var input: Variant[EncodedBytes, RpcEnvelope],
    ):
        self.server = server^
        self.construction = construction^
        self.cleanup = cleanup^
        self.pending = input^
        self.claimed = Atomic(Int64(0))

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcHandler[Self.Q, Self.A, Self.E, Self.R]]()


struct _PreparedRun[
    Q: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory,
](PendingOperation):
    comptime A = FrameParts
    comptime Error = RpcServerError[Self.Domain]
    comptime E = FailureReason[Self.Error]
    comptime Server = RpcUnaryServer[Self.Q, Self.Value, Self.Domain, Self.R]
    comptime Controls = AdmittedProgram[
        Self.Value, Self.Domain, Self.Error, Self.R, _Wrap[Self.Domain]
    ]
    comptime Child = Self.Controls.Operation
    var child: Optional[Self.Child]
    var reply: Optional[SharedSlot[Self.Server.Reply]]
    var initial: Optional[Exit[FrameParts, Self.Error]]

    def __init__(
        out self,
        var child: Optional[Self.Child],
        var reply: Optional[SharedSlot[Self.Server.Reply]],
        var initial: Optional[Exit[FrameParts, Self.Error]],
    ):
        self.child = child^
        self.reply = reply^
        self.initial = initial^

    def __deinit__(deinit self):
        # The child graph borrows the paired parent R and retires first.
        _ = self.child^
        _ = self.reply^
        _ = self.initial^

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if case .some(ref child) = self.child:
            child.request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Error]]:
        if self.initial:
            return self.initial.take()
        if not self.child or not self.reply:
            return None
        var outcome = self.child.value().poll(context)
        if not outcome:
            return None
        return Self.Server._encoded(self.reply.take(), outcome.take())

    def settle_driver_loss_outcome(mut self) -> Exit[Self.A, Self.Error]:
        if self.initial:
            return self.initial.take()
        if not self.child or not self.reply:
            return .failure(self.driver_lost())
        var outcome = self.child.value().settle_driver_loss_outcome()
        return Self.Server._encoded(self.reply.take(), outcome^)


@fieldwise_init
struct RpcUnaryServer[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    comptime Error = RpcServerError[Self.E]
    comptime Run = _Run[Self.Q, Self.A, Self.E, Self.R]
    comptime Reply = _Reply[Self.Q, Self.A, Self.E]
    var handler: RpcHandler[Self.Q, Self.A, Self.E, Self.R]
    var policy: RpcEnvelopePolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcHandler[Self.Q, Self.A, Self.E, Self.R]]()

    @staticmethod
    def new(
        var handler: RpcHandler[Self.Q, Self.A, Self.E, Self.R],
        var policy: RpcEnvelopePolicy,
    ) -> Self:
        return Self(handler^, policy^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.handler.try_clone(), self.policy.copy())

    @staticmethod
    def _decoded(
        handler: RpcHandler[Self.Q, Self.A, Self.E, Self.R],
        var envelope: RpcEnvelope,
        var mapper: Optional[PreparedExitMapper[Self.Error]],
    ) raises Self.Error -> _Decoded[Self.Q, Self.Error]:
        var operation, version, call, kind, _, payload, metadata = (
            envelope^.into_parts()
        )
        if (
            operation != handler.operation().spec().id
            or version != handler.operation().spec().version
        ):
            raise Self.Error.operation_mismatch()
        if not kind.is_request():
            raise Self.Error.unexpected_request_kind(kind^)
        var request: Self.Q
        try:
            check_json_limits(
                payload,
                ParsePolicy(
                    handler.operation().limits(),
                    SchemaErrorMode.first(),
                    UnknownFields.reject(),
                    DuplicateFields.reject(),
                ),
            )
            request = handler.operation().request_codec().decode_ref(payload)
        except issue:
            raise Self.Error.request_schema(issue^)
        return _Decoded[Self.Q, Self.Error](request^, call^, metadata^, mapper^)

    @staticmethod
    def _decode(
        owner: SharedSlot[Self.Run], mut env: Self.R
    ) -> Exit[_Decoded[Self.Q, Self.Error], Self.Error]:
        var state = owner._unsafe_mut_pointer()
        var mapper = Optional[PreparedExitMapper[Self.Error]]()
        var expected = Int64(0)
        if (
            not state[].claimed.compare_exchange(expected, 1)
            or not state[].pending
        ):
            return .failure(
                FailureReason[Self.Error].expected(Self.Error.input_consumed())
            )
        var input = state[].pending.take()
        var envelope: RpcEnvelope
        if input.isa[RpcEnvelope]():
            envelope = input^.unwrap[RpcEnvelope]()
        else:
            var bytes = input^.unwrap[EncodedBytes]()
            var frames: type_of(
                complete_frames(bytes.as_span(), state[].server.policy.frame)
            )
            try:
                frames = complete_frames(
                    bytes.as_span(), state[].server.policy.frame
                )
            except error:
                return .failure(
                    FailureReason[Self.Error].expected(
                        Self.Error.wire(RpcWireError.frame(error^))
                    )
                )
            if frames.count == 0:
                return .failure(
                    FailureReason[Self.Error].expected(
                        Self.Error.missing_request()
                    )
                )
            if frames.count > 1:
                return .failure(
                    FailureReason[Self.Error].expected(
                        Self.Error.extra_requests()
                    )
                )
            try:
                envelope = decode_envelope(
                    frames.payload,
                    state[].server.policy,
                    state[].construction.memory(),
                )
            except error:
                return .failure(
                    FailureReason[Self.Error].expected(Self.Error.wire(error^))
                )
        try:
            return .success(
                Self._decoded(state[].server.handler, envelope^, mapper^)
            )
        except error:
            return .failure(FailureReason[Self.Error].expected(error^))

    @staticmethod
    def _wrap(capture: NoneType, var error: Self.E) -> Self.Error:
        return Self.Error.handler(error^)

    @staticmethod
    def _encoded(
        owner: SharedSlot[Self.Reply], var outcome: Exit[Self.A, Self.Error]
    ) -> Exit[FrameParts, Self.Error]:
        var reply = owner._unsafe_mut_pointer()
        var payload: JsonValue
        var kind: RpcEnvelopeKind
        var value = Optional[Self.A]()
        var error = Optional[Self.Error]()
        try:
            value = outcome^.take()
        except reason:
            try:
                error = reason^.take_expected()
            except full:
                return .failure(full^)
        if value:
            try:
                payload = (
                    reply[].operation.success_codec().encode_ref(value.value())
                )
            except issue:
                return .failure(
                    FailureReason[Self.Error].expected(
                        Self.Error.response_schema(issue^)
                    )
                )
            kind = RpcEnvelopeKind.success()
        else:
            var expected = error.take()
            if not expected.is_handler():
                return .failure(FailureReason[Self.Error].expected(expected^))
            var domain = expected^.take_handler()
            try:
                payload = reply[].operation.error_codec().encode_ref(domain)
            except issue:
                return .failure(
                    FailureReason[Self.Error].expected(
                        Self.Error.response_schema(issue^)
                    )
                )
            kind = RpcEnvelopeKind.domain_error()
        try:
            check_json_limits(
                payload,
                ParsePolicy(
                    reply[].operation.limits(),
                    SchemaErrorMode.first(),
                    UnknownFields.reject(),
                    DuplicateFields.reject(),
                ),
            )
        except issue:
            return .failure(
                FailureReason[Self.Error].expected(
                    Self.Error.response_schema(issue^)
                )
            )
        if not reply[].metadata:
            return .failure(
                FailureReason[Self.Error].expected(Self.Error.input_consumed())
            )
        var call: RpcCallId
        var operation: type_of(reply[].operation.spec().id.try_clone())
        try:
            call = reply[].call.try_clone()
            operation = reply[].operation.spec().id.try_clone()
        except memory:
            return _capacity_exit[FrameParts, Self.Error](
                reply[].on_memory, memory
            )
        var envelope = RpcEnvelope(
            operation^,
            reply[].operation.spec().version,
            call^,
            kind^,
            None,
            payload^,
            reply[].metadata.take(),
        )
        try:
            return .success(envelope.encode(reply[].policy, reply[].memory))
        except wire:
            return .failure(
                FailureReason[Self.Error].expected(Self.Error.wire(wire^))
            )

    @staticmethod
    def _start_prepared(
        owner: SharedSlot[Self.Run], mut env: Self.R, context: RunContext
    ) raises MemoryError -> _PreparedRun[Self.Q, Self.A, Self.E, Self.R]:
        comptime Op = _PreparedRun[Self.Q, Self.A, Self.E, Self.R]
        ref data = owner.value()
        # Every actual child terminal, mapping target and reply control is
        # admitted before _decode performs the affine input claim.
        var prepared = PreparedExitMapper[Self.Error].admit(
            data.cleanup.value(), context.cleanup_memory(env.memory())
        )
        var controls = Op.Controls.admit_with_mapper(
            data.construction, prepared^, _Wrap[Self.E](), context, env.memory()
        )
        var reply_slot = data.construction.memory().reserve[Self.Reply]()
        var operation = data.server.handler.operation().try_clone()
        var memory = data.construction.memory().try_clone()
        var decoded = Self._decode(owner, env)
        var value: _Decoded[Self.Q, Self.Error]
        try:
            value = decoded^.take()
        except reason:
            return Op(
                None,
                None,
                Optional(Exit[FrameParts, Self.Error].failure(reason^)),
            )
        var request, call, metadata, _ = value^.into_parts()
        var reply = (
            reply_slot
            ^.initialize(
                Self.Reply(
                    operation^,
                    call^,
                    metadata^,
                    data.server.policy.copy(),
                    memory^,
                    data.construction._on_memory,
                    None,
                )
            ).share()
        )
        var program = data.server.handler.call(request^)
        if program._unsafe_cleanup_bound < 0:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        PreparedExitMapper[Self.Error].validate_bound(
            data.cleanup.value(), program._unsafe_cleanup_bound
        )
        # The canonical pending factory pins this exact R until child graph
        # retirement; neither R nor its mutable borrow enters application data.
        return Op(
            Optional(controls^._unsafe_attach(program^, env)),
            Optional(reply^),
            None,
        )

    @staticmethod
    def _execute(
        owner: SharedSlot[Self.Run],
        var decoded: _Decoded[Self.Q, Self.Error],
        mut env: Self.R,
    ) -> Effect[FrameParts, Self.Error, Self.R]:
        ref data = owner.value()
        var request, call, metadata, mapper = decoded^.into_parts()
        var reply: SharedSlot[Self.Reply]
        try:
            var state = Self.Reply(
                data.server.handler.operation().try_clone(),
                call^,
                metadata^,
                data.server.policy.copy(),
                data.construction.memory().try_clone(),
                data.construction._on_memory,
                mapper^,
            )
            reply = (
                data.construction.memory()
                .reserve[Self.Reply]()
                .initialize(state^)
                .share()
            )
        except memory:
            return .refused(memory^, data.construction._on_memory)
        var program = data.server.handler.call(request^)
        var mapped = program^.map_error_with_storage[
            NoneType, Self.Error, Self._wrap
        ](data.construction, None)
        return mapped^.fold_exit_with_storage[
            SharedSlot[Self.Reply], FrameParts, Self.Error, Self._encoded
        ](data.construction, reply^)

    def _handle(
        self,
        construction: EffectConstruction[Self.Error, Self.R],
        var input: Variant[EncodedBytes, RpcEnvelope],
        var cleanup: Optional[PreparedCleanupConfig[Self.Error]],
    ) -> Effect[FrameParts, Self.Error, Self.R]:
        var owner: SharedSlot[Self.Run]
        var decoding: SharedSlot[Self.Run]
        try:
            owner = (
                construction.memory()
                .reserve[Self.Run]()
                .initialize(
                    Self.Run(
                        self.try_clone(),
                        construction.try_clone(),
                        cleanup^,
                        input^,
                    )
                )
                .share()
            )
            decoding = owner.try_clone()
        except memory:
            return .refused(memory^, construction._on_memory)
        if owner.value().cleanup:
            # _start_prepared alone pairs the child's private R pointer with
            # the outer admitted pending operation's stable environment.
            return Effect[
                FrameParts, Self.Error, Self.R
            ].unsafe_pending_reason_with_storage[
                SharedSlot[Self.Run],
                _PreparedRun[Self.Q, Self.A, Self.E, Self.R],
                Self._start_prepared,
            ](
                construction, owner^
            )
        var decoded = Effect[
            _Decoded[Self.Q, Self.Error], Self.Error, Self.R
        ].leaf_reason_with_storage[SharedSlot[Self.Run], Self._decode](
            construction, decoding^
        )
        return decoded^.flat_map_with_storage[
            SharedSlot[Self.Run], FrameParts, Self._execute
        ](construction, owner^)

    def handle(
        self,
        construction: EffectConstruction[Self.Error, Self.R],
        var bytes: EncodedBytes,
    ) -> Effect[FrameParts, Self.Error, Self.R]:
        return self._handle(
            construction, Variant[EncodedBytes, RpcEnvelope](bytes^), None
        )

    def handle_envelope(
        self,
        construction: EffectConstruction[Self.Error, Self.R],
        var envelope: RpcEnvelope,
    ) -> Effect[FrameParts, Self.Error, Self.R]:
        return self._handle(
            construction, Variant[EncodedBytes, RpcEnvelope](envelope^), None
        )

    def handle_with_storage(
        self,
        construction: EffectConstruction[Self.Error, Self.R],
        cleanup: PreparedCleanupConfig[Self.Error],
        var bytes: EncodedBytes,
    ) -> Effect[FrameParts, Self.Error, Self.R]:
        var selected: Optional[PreparedCleanupConfig[Self.Error]]
        try:
            selected = cleanup.try_clone()
        except memory:
            return .refused(memory^, construction._on_memory)
        var result = self._handle(
            construction, Variant[EncodedBytes, RpcEnvelope](bytes^), selected^
        )
        result._unsafe_cleanup_bound = cleanup.retained_entries()
        return result^
