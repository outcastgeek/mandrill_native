"""Typed unary calls over the selected channel and caller-funded admission."""
from std.utils import Variant
from std.builtin.rebind import rebind_var
from ..core.computation import Effect, HasMemory
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.encoded import EncodedBytes
from ..memory.storage import PreparedMemory, MemoryError
from ..encoding.frame_parts import FrameParts
from ..schema.issue import SchemaIssue
from ..concurrent.semaphore import SemaphoreError
from .definition import RpcCallId
from .wire import RpcWireError, RpcEnvelopeKind


trait RpcChannel(Movable):
    comptime Error: Movable & Deinitable

    def exchange[
        R: HasMemory
    ](self, var request: FrameParts, controls: PreparedMemory) -> Effect[
        EncodedBytes, Self.Error, R
    ]:
        ...


trait HasRpcChannel(Movable):
    comptime Channel: RpcChannel

    def rpc_channel(ref self) -> ref[self] Self.Channel:
        ...


@fieldwise_init
struct _Domain[E: Movable & Deinitable](Movable):
    var value: Self.E


@fieldwise_init
struct _Schema[request: Bool](Movable):
    var issue: SchemaIssue


@fieldwise_init
struct _Wire(Movable):
    var value: RpcWireError


@fieldwise_init
struct _Uncertain[B: Movable & Deinitable](Movable):
    var call: Outcome[RpcCallId, MemoryError]
    var source: Self.B


@fieldwise_init
struct _Admission(Movable):
    var value: SemaphoreError


@fieldwise_init
struct _Tag[code: Int](ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Kind(Movable):
    var value: RpcEnvelopeKind


struct RpcClientError[E: Movable & Deinitable, Backend: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Domain = 1
    comptime RequestSchema = 2
    comptime ResponseSchema = 3
    comptime Wire = 4
    comptime UncertainTransport = 5
    comptime Admission = 6
    comptime MissingResponse = 7
    comptime ExtraResponses = 8
    comptime CorrelationMismatch = 9
    comptime OperationMismatch = 10
    comptime UnexpectedResponseKind = 11
    comptime InputConsumed = 12
    comptime Arms = Variant[
        _Domain[Self.E],
        _Schema[True],
        _Schema[False],
        _Wire,
        _Uncertain[Self.Backend],
        _Admission,
        _Tag[7],
        _Tag[8],
        _Tag[9],
        _Tag[10],
        _Kind,
        _Tag[12],
    ]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Backend]()
        require_owned_capture[SchemaIssue]()

    @staticmethod
    def domain(var value: Self.E) -> Self:
        return Self(_Domain[Self.E](value^))

    @staticmethod
    def request_schema(var issue: SchemaIssue) -> Self:
        return Self(_Schema[True](issue^))

    @staticmethod
    def response_schema(var issue: SchemaIssue) -> Self:
        return Self(_Schema[False](issue^))

    @staticmethod
    def wire(var value: RpcWireError) -> Self:
        return Self(_Wire(value^))

    @staticmethod
    def uncertain(var call: RpcCallId, var source: Self.Backend) -> Self:
        return Self(
            _Uncertain[Self.Backend](
                Outcome[RpcCallId, MemoryError].success(call^), source^
            )
        )

    @staticmethod
    def uncertain(
        var call: Outcome[RpcCallId, MemoryError], var source: Self.Backend
    ) -> Self:
        return Self(_Uncertain[Self.Backend](call^, source^))

    @staticmethod
    def admission(var value: SemaphoreError) -> Self:
        return Self(_Admission(value^))

    @staticmethod
    def missing_response() -> Self:
        return Self(_Tag[7]())

    @staticmethod
    def extra_response() -> Self:
        return Self(_Tag[8]())

    @staticmethod
    def correlation_mismatch() -> Self:
        return Self(_Tag[9]())

    @staticmethod
    def operation_mismatch() -> Self:
        return Self(_Tag[10]())

    @staticmethod
    def unexpected_kind(var value: RpcEnvelopeKind) -> Self:
        return Self(_Kind(value^))

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Tag[12]())

    def kind(self) -> Int:
        if self._arm.isa[_Domain[Self.E]]():
            return Self.Domain
        if self._arm.isa[_Schema[True]]():
            return Self.RequestSchema
        if self._arm.isa[_Schema[False]]():
            return Self.ResponseSchema
        if self._arm.isa[_Wire]():
            return Self.Wire
        if self._arm.isa[_Uncertain[Self.Backend]]():
            return Self.UncertainTransport
        if self._arm.isa[_Admission]():
            return Self.Admission
        if self._arm.isa[_Kind]():
            return Self.UnexpectedResponseKind
        comptime for code in range(7, 13):
            comptime if code != 11:
                if self._arm.isa[_Tag[code]]():
                    return code
        return 0

    def uncertain_call(
        self,
    ) -> ref[self._arm[_Uncertain[Self.Backend]].call] Outcome[
        RpcCallId, MemoryError
    ]:
        return self._arm[_Uncertain[Self.Backend]].call

    def uncertain_source(
        self,
    ) -> ref[self._arm[_Uncertain[Self.Backend]].source] Self.Backend:
        return self._arm[_Uncertain[Self.Backend]].source

    def domain_error(self) -> ref[self._arm[_Domain[Self.E]].value] Self.E:
        return self._arm[_Domain[Self.E]].value


from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.computation import EffectConstruction, Exit
from ..core.outcome import FailureReason, Defect, LibraryDefect, PrimaryOutcome
from ..memory.storage import MemoryError, SharedSlot, _checked_add
from ..memory.buffer import PreparedValues
from ..memory.cleanup import PreparedCleanupConfig, PreparedExitMapper
from ..concurrent.semaphore import (
    Semaphore,
    SemaphoreMemory,
    PositiveWeight,
    PreparedSemaphoreAcquire,
    PreparedSemaphorePermit,
    _acquire_failure,
)
from ..scope.resource import ResourceBinding
from ..scope.child import AdmittedProgram
from ..scope.owner import ResourceValue
from ..scope.execution import PreparedScopedExecution
from ..runtime.poll import PendingOperation, RunContext
from ..schema.validation import check_json_limits
from ..schema.context import (
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from ..encoding.frame import complete_frames
from .typed_operation import RpcOperation
from .wire import RpcEnvelope, RpcEnvelopePolicy, RpcMetadata, decode_envelope


def _policy(operation_limits: ParseLimits) -> ParsePolicy:
    return ParsePolicy(
        operation_limits,
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )


def encode_request[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
](
    operation: RpcOperation[Q, A, E],
    request: Q,
    call: RpcCallId,
    var metadata: RpcMetadata,
    policy: RpcEnvelopePolicy,
    controls: PreparedMemory,
) raises RpcClientError[E, B] -> FrameParts:
    var payload: type_of(operation.request_codec().encode_unconfigured(request))
    try:
        payload = operation.request_codec().encode_unconfigured(request)
        check_json_limits(payload, _policy(operation.limits()))
    except issue:
        raise RpcClientError[E, B].request_schema(issue^)
    var envelope: RpcEnvelope
    try:
        envelope = RpcEnvelope(
            operation.spec().id.try_clone(),
            operation.spec().version,
            call.try_clone(),
            RpcEnvelopeKind.request(),
            None,
            payload^,
            metadata^,
        )
    except error:
        raise RpcClientError[E, B].wire(RpcWireError.memory(error))
    try:
        return envelope.encode(policy, controls)
    except error:
        raise RpcClientError[E, B].wire(error^)


def decode_response[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
](
    operation: RpcOperation[Q, A, E],
    call: RpcCallId,
    bytes: Span[mut=False, UInt8, _],
    policy: RpcEnvelopePolicy,
    controls: PreparedMemory,
) raises RpcClientError[E, B] -> A:
    comptime Error = RpcClientError[E, B]
    var frames: type_of(complete_frames(bytes, policy.frame))
    try:
        frames = complete_frames(bytes, policy.frame)
    except error:
        raise Error.wire(RpcWireError.frame(error^))
    if frames.count == 0:
        raise Error.missing_response()
    if frames.count > 1:
        raise Error.extra_response()
    var response: RpcEnvelope
    try:
        response = decode_envelope(frames.payload, policy, controls)
    except error:
        raise Error.wire(error^)
    if response.call != call:
        raise Error.correlation_mismatch()
    if (
        response.operation != operation.spec().id
        or response.version != operation.spec().version
    ):
        raise Error.operation_mismatch()
    if response.kind.is_success():
        try:
            check_json_limits(response.payload, _policy(operation.limits()))
            return operation.success_codec().decode_unconfigured(
                response.payload
            )
        except issue:
            raise Error.response_schema(issue^)
    if response.kind.is_domain_error():
        var domain: E
        try:
            check_json_limits(response.payload, _policy(operation.limits()))
            domain = operation.error_codec().decode_unconfigured(
                response.payload
            )
        except issue:
            raise Error.response_schema(issue^)
        raise Error.domain(domain^)
    raise Error.unexpected_kind(response.kind.copy())


@fieldwise_init
struct _Request[Q: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var input: Optional[Tuple[Self.Q, RpcMetadata]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()


@fieldwise_init
struct _UncertainMapper[E: Movable & Deinitable, B: Movable & Deinitable](
    Movable, def(var B) -> RpcClientError[E, B]
):
    var call: RpcCallId

    def __call__(self, var source: Self.B) -> RpcClientError[Self.E, Self.B]:
        var custody: Outcome[RpcCallId, MemoryError]
        try:
            custody = .success(self.call.try_clone())
        except error:
            custody = .failure(error^)
        return .uncertain(custody^, source^)


comptime _TransportControls[
    E: Movable & Deinitable, B: Movable & Deinitable, R: HasMemory
] = AdmittedProgram[
    EncodedBytes, B, RpcClientError[E, B], R, _UncertainMapper[E, B]
]


@fieldwise_init
struct _Transport[
    Q: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var input: Optional[Tuple[Self.Q, RpcMetadata]]
    var controls: Optional[_TransportControls[Self.E, Self.B, Self.R]]
    var held: Optional[Self.Q]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.B]()


@fieldwise_init
struct _Call[
    Q: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
](Movable):
    var input: SharedSlot[_Transport[Self.Q, Self.E, Self.B, Self.R]]
    var permit: PreparedSemaphorePermit

    def into_parts(
        deinit self,
    ) -> Tuple[
        SharedSlot[_Transport[Self.Q, Self.E, Self.B, Self.R]],
        PreparedSemaphorePermit,
    ]:
        return self.input^, self.permit^


@fieldwise_init
struct _AcquireCapture[
    Q: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
](Movable):
    var input: SharedSlot[_Request[Self.Q]]
    var admission: Semaphore
    var cleanup: PreparedCleanupConfig[RpcClientError[Self.E, Self.B]]
    var call: RpcCallId
    var construction: EffectConstruction[RpcClientError[Self.E, Self.B], Self.R]


struct _Acquire[
    Q: Movable & Deinitable,
    Domain: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = _Call[Self.Q, Self.Domain, Self.B, Self.R]
    comptime Error = RpcClientError[Self.Domain, Self.B]
    comptime E = FailureReason[Self.Error]
    var input: Optional[
        SharedSlot[_Transport[Self.Q, Self.Domain, Self.B, Self.R]]
    ]
    var acquisition: Optional[PreparedSemaphoreAcquire]
    var mapper: Optional[PreparedExitMapper[Self.Error]]
    var initial: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.Error]()
        PreparedSemaphoreAcquire.audit_capture()

    def __init__(
        out self,
        var input: Optional[
            SharedSlot[_Transport[Self.Q, Self.Domain, Self.B, Self.R]]
        ],
        var acquisition: Optional[PreparedSemaphoreAcquire],
        var mapper: Optional[PreparedExitMapper[Self.Error]],
        var initial: Optional[Self.E],
    ):
        self.input = input^
        self.acquisition = acquisition^
        self.mapper = mapper^
        self.initial = initial^

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if case .some(ref acquisition) = self.acquisition:
            acquisition.request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.initial:
            return Outcome[Self.A, Self.E].failure(self.initial.take())
        if not self.acquisition:
            return None
        var result = self.acquisition.value().poll(context)
        if not result:
            return None
        var raw = result.take()
        var normalized: Exit[PreparedSemaphorePermit, SemaphoreError]
        try:
            normalized = .success(raw^.take())
        except error:
            normalized = .failure(_acquire_failure(error^).into_reason())

        def admission(var error: SemaphoreError) -> Self.Error:
            return Self.Error.admission(error^)

        var mapped = self.mapper.take().map(normalized^, admission)
        var permit: PreparedSemaphorePermit
        try:
            permit = mapped^.take()
        except reason:
            return Outcome[Self.A, Self.E].failure(reason^)
        return Outcome[Self.A, Self.E].success(
            Self.A(self.input.take(), permit^)
        )


def _start_acquire[
    Q: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
](
    capture: _AcquireCapture[Q, E, B, R], mut env: R, context: RunContext
) raises MemoryError -> _Acquire[Q, E, B, R]:
    comptime Error = RpcClientError[E, B]
    var permit_errors = PreparedExitMapper[Error].admit_bounded(
        capture.cleanup, 0, capture.construction.memory()
    )
    var transport_errors = PreparedExitMapper[Error].admit(
        capture.cleanup, capture.construction.memory()
    )
    var reserved = capture.construction.memory().reserve[
        _Transport[Q, E, B, R]
    ]()
    # This is the actual provider terminal and mapper: its exact typed cell is
    # transferred to the nested graph operation, never an unused capacity probe.
    var controls = _TransportControls[E, B, R].admit_with_mapper(
        capture.construction,
        transport_errors^,
        _UncertainMapper[E, B](capture.call.try_clone()),
        context,
        capture.construction.memory(),
    )
    var input: Optional[Tuple[Q, RpcMetadata]] = None
    var pointer = capture.input._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].input:
            input = pointer[].input.take()
    if not input:
        return _Acquire[Q, E, B, R](
            None,
            None,
            None,
            Optional(FailureReason[Error].expected(Error.input_consumed())),
        )
    var shared = (
        reserved
        ^.initialize(
            _Transport[Q, E, B, R](
                BlockingSpinLock(), input^, Optional(controls^), None
            )
        ).share()
    )
    var acquisition: PreparedSemaphoreAcquire
    try:
        acquisition = capture.admission._engine.acquire(PositiveWeight(1))
    except error:
        return _Acquire[Q, E, B, R](
            Optional(shared^),
            None,
            None,
            Optional(FailureReason[Error].expected(Error.admission(error^))),
        )
    return _Acquire[Q, E, B, R](
        Optional(shared^),
        Optional(acquisition^),
        Optional(permit_errors^),
        None,
    )


struct _Release[
    Q: Movable & Deinitable,
    Domain: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime Error = RpcClientError[Self.Domain, Self.B]
    comptime E = FailureReason[Self.Error]
    var value: Optional[_Call[Self.Q, Self.Domain, Self.B, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_Call[Self.Q, Self.Domain, Self.B, Self.R]]()

    def __init__(
        out self, var value: _Call[Self.Q, Self.Domain, Self.B, Self.R]
    ):
        self.value = value^

    def finish(mut self) -> Outcome[NoneType, Self.E]:
        if not self.value:
            return .success(None)
        var input, permit = self.value.take().into_parts()
        var pointer = input._unsafe_mut_pointer()
        var held: Optional[Self.Q] = None
        var unused: Optional[Tuple[Self.Q, RpcMetadata]] = None
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            if pointer[].held:
                held = pointer[].held.take()
            if pointer[].input:
                unused = pointer[].input.take()
        # Application payload retirement runs outside the state gate and before
        # releasing the permit, as when the native body frame retires.
        _ = held^
        _ = unused^
        try:
            _ = permit.release_now()
        except error:
            return .failure(.expected(Self.Error.admission(error^)))
        return .success(None)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        return self.finish()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Outcome[NoneType, Self.E]:
        return self.finish()


def _release[
    Q: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
](
    unused: NoneType,
    var value: _Call[Q, E, B, R],
    primary: PrimaryOutcome[RpcClientError[E, B]],
) raises FailureReason[RpcClientError[E, B]] -> _Release[Q, E, B, R]:
    return _Release[Q, E, B, R](value^)


@fieldwise_init
struct _Use[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
](Movable):
    var operation: RpcOperation[Self.Q, Self.A, Self.E]
    var call: RpcCallId
    var policy: RpcEnvelopePolicy
    var cleanup: PreparedCleanupConfig[RpcClientError[Self.E, Self.B]]
    var construction: EffectConstruction[RpcClientError[Self.E, Self.B], Self.R]


def _state[
    Q: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
](value: _Call[Q, E, B, R]) -> Outcome[
    SharedSlot[_Transport[Q, E, B, R]], MemoryError
]:
    try:
        return .success(value.input.try_clone())
    except error:
        return .failure(error^)


@fieldwise_init
struct _Provider[
    E: Movable & Deinitable, B: Movable & Deinitable, R: HasMemory
](Movable):
    var gate: BlockingSpinLock
    var program: Optional[Effect[EncodedBytes, Self.B, Self.R]]
    var controls: Optional[_TransportControls[Self.E, Self.B, Self.R]]


struct _ProviderRun[
    EType: Movable & Deinitable, B: Movable & Deinitable, R: HasMemory
](PendingOperation):
    comptime A = EncodedBytes
    comptime Error = RpcClientError[Self.EType, Self.B]
    comptime E = FailureReason[Self.Error]
    comptime Child = _TransportControls[Self.EType, Self.B, Self.R].Operation
    var child: Optional[Self.Child]
    var initial: Optional[Self.E]

    def __init__(
        out self, var child: Optional[Self.Child], var initial: Optional[Self.E]
    ):
        self.child = child^
        self.initial = initial^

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
            return Exit[Self.A, Self.Error].failure(self.initial.take())
        if case .some(ref child) = self.child:
            return child.poll(context)
        return None

    def settle_driver_loss_outcome(mut self) -> Exit[Self.A, Self.Error]:
        if self.initial:
            return .failure(self.initial.take())
        if case .some(ref child) = self.child:
            return child.settle_driver_loss_outcome()
        return .failure(self.driver_lost())


def _start_provider[
    E: Movable & Deinitable, B: Movable & Deinitable, R: HasMemory
](
    capture: SharedSlot[_Provider[E, B, R]], mut env: R, context: RunContext
) raises MemoryError -> _ProviderRun[E, B, R]:
    var pointer = capture._unsafe_mut_pointer()
    var program: Optional[Effect[EncodedBytes, B, R]] = None
    var controls: Optional[_TransportControls[E, B, R]] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].program:
            program = pointer[].program.take()
        if pointer[].controls:
            controls = pointer[].controls.take()
    if not program or not controls:
        return _ProviderRun[E, B, R](
            None,
            Optional(
                FailureReason[RpcClientError[E, B]].expected(.input_consumed())
            ),
        )
    # Only this canonical pending factory forms the nested R borrow. Its outer
    # graph retains the same executing R through all child loss settlement.
    return _ProviderRun[E, B, R](
        Optional(controls.take()._unsafe_attach(program.take(), env)), None
    )


def _decode[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
](capture: _Use[Q, A, E, B, R], var bytes: EncodedBytes, mut env: R) -> Effect[
    A, RpcClientError[E, B], R
]:
    var result: A
    try:
        result = decode_response[Q, A, E, B](
            capture.operation,
            capture.call,
            bytes.as_span(),
            capture.policy,
            capture.construction.memory(),
        )
    except error:
        return .from_result_once_with_storage(
            capture.construction, .failure(error^)
        )
    return .from_result_once_with_storage(
        capture.construction, .success(result^)
    )


def _use[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasRpcChannel & Deinitable,
](
    capture: _Use[Q, A, E, B, R],
    var resource: ResourceValue[_Call[Q, E, B, R]],
    mut env: R,
) -> Effect[A, RpcClientError[E, B], R] where (R.Channel.Error == B):
    comptime Result = Effect[A, RpcClientError[E, B], R]
    var selected = resource.with_value(_state[Q, E, B, R])
    if not selected:
        return Result.from_exit_once_with_storage(
            capture.construction,
            .failure(
                .defected(Defect.library(LibraryDefect.ResourceScopeEnded))
            ),
        )
    var state: SharedSlot[_Transport[Q, E, B, R]]
    try:
        state = selected.take().take()
    except error:
        return .construction_refused(capture.construction, error^)
    var pointer = state._unsafe_mut_pointer()
    var input: Optional[Tuple[Q, RpcMetadata]] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].input:
            input = pointer[].input.take()
    if not input:
        return Result.from_result_once_with_storage(
            capture.construction,
            .failure(RpcClientError[E, B].input_consumed()),
        )
    var request, metadata = input.take()
    var frame: FrameParts
    try:
        frame = encode_request[Q, A, E, B](
            capture.operation,
            request,
            capture.call,
            metadata^,
            capture.policy,
            capture.construction.memory(),
        )
    except error:
        return Result.from_result_once_with_storage(
            capture.construction, .failure(error^)
        )
    comptime assert (
        R.Channel.Error == B
    ), "channel error role must equal the declared backend"
    var selected_transport = env.rpc_channel().exchange[R](
        frame^, capture.construction.memory()
    )
    var transport = rebind_var[Effect[EncodedBytes, B, R]](selected_transport^)
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        pointer[].held = request^
    try:
        if transport._unsafe_cleanup_bound < 0:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        PreparedExitMapper[RpcClientError[E, B]].validate_bound(
            capture.cleanup, transport._unsafe_cleanup_bound
        )
    except error:
        return .construction_refused(capture.construction, error^)
    var admitted: Optional[_TransportControls[E, B, R]] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].controls:
            admitted = pointer[].controls.take()
    if not admitted:
        return Result.from_result_once_with_storage(
            capture.construction, .failure(.input_consumed())
        )
    var provider: SharedSlot[_Provider[E, B, R]]
    try:
        provider = capture.construction.capture(
            _Provider[E, B, R](
                BlockingSpinLock(), Optional(transport^), admitted^
            )
        )
    except error:
        return .construction_refused(capture.construction, error^)
    # _ProviderRun is an internal same-R graph loan, not an escaping application
    # capture. The canonical pending node pins R until its child is retired.
    var translated = Effect[
        EncodedBytes, RpcClientError[E, B], R
    ].unsafe_pending_reason_with_storage[
        SharedSlot[_Provider[E, B, R]],
        _ProviderRun[E, B, R],
        _start_provider[E, B, R],
    ](
        capture.construction, provider^
    )
    try:
        var decode = _Use[Q, A, E, B, R](
            capture.operation.try_clone(),
            capture.call.try_clone(),
            capture.policy.copy(),
            capture.cleanup.try_clone(),
            capture.construction.try_clone(),
        )
        return translated^.flat_map_with_storage[
            _Use[Q, A, E, B, R], A, _decode[Q, A, E, B, R]
        ](capture.construction, decode^)
    except error:
        return .construction_refused(capture.construction, error^)


@fieldwise_init
struct RpcClient[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Backend: Movable & Deinitable,
](Movable):
    comptime Error = RpcClientError[Self.E, Self.Backend]
    var operation: RpcOperation[Self.Q, Self.A, Self.E]
    var policy: RpcEnvelopePolicy
    var admission: Semaphore

    @staticmethod
    def new(
        var operation: RpcOperation[Self.Q, Self.A, Self.E],
        policy: RpcEnvelopePolicy,
        maximum_in_flight: PositiveWeight,
        memory: SemaphoreMemory,
    ) raises SemaphoreError -> Self:
        return Self.new_with_memory(
            operation^, policy, maximum_in_flight, memory
        )

    @staticmethod
    def new_with_memory(
        var operation: RpcOperation[Self.Q, Self.A, Self.E],
        policy: RpcEnvelopePolicy,
        maximum_in_flight: PositiveWeight,
        memory: SemaphoreMemory,
    ) raises SemaphoreError -> Self:
        return Self(
            operation^,
            policy.copy(),
            Semaphore.new_with_memory(maximum_in_flight.value(), memory),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.operation.try_clone(),
            self.policy.copy(),
            self.admission.try_clone(),
        )

    def call_with_storage[
        R: HasMemory & HasRpcChannel & Deinitable
    ](
        self,
        construction: EffectConstruction[Self.Error, R],
        execution: PreparedScopedExecution[Self.Error],
        var request: Self.Q,
        var call: RpcCallId,
        var metadata: RpcMetadata,
    ) -> Effect[Self.A, Self.Error, R] where (R.Channel.Error == Self.Backend):
        try:
            var input = construction.capture(
                _Request[Self.Q](
                    BlockingSpinLock(), Optional((request^, metadata^))
                )
            )
            var cleanup = execution.cleanup_config().try_clone()
            var acquire_capture = _AcquireCapture[
                Self.Q, Self.E, Self.Backend, R
            ](
                input^,
                self.admission.try_clone(),
                cleanup.try_clone(),
                call.try_clone(),
                construction.try_clone(),
            )
            var acquire = Effect[
                _Call[Self.Q, Self.E, Self.Backend, R], Self.Error, R
            ].pending_reason_with_storage[
                _AcquireCapture[Self.Q, Self.E, Self.Backend, R],
                _Acquire[Self.Q, Self.E, Self.Backend, R],
                _start_acquire[Self.Q, Self.E, Self.Backend, R],
            ](
                construction, acquire_capture^
            )
            comptime Binding = ResourceBinding[
                NoneType,
                _Call[Self.Q, Self.E, Self.Backend, R],
                Self.Error,
                R,
                _Release[Self.Q, Self.E, Self.Backend, R],
                _release[Self.Q, Self.E, Self.Backend, R],
            ]
            var controls = construction.memory().try_clone()
            var binding = Binding.new(acquire^, None, controls)
            var body = _Use[Self.Q, Self.A, Self.E, Self.Backend, R](
                self.operation.try_clone(),
                call^,
                self.policy.copy(),
                cleanup^,
                construction.try_clone(),
            )
            return binding.use_with_storage[
                type_of(body),
                Self.A,
                _use[Self.Q, Self.A, Self.E, Self.Backend, R],
            ](construction, body^, execution)
        except error:
            return .construction_refused(construction, error^)

    def call[
        R: HasMemory & HasRpcChannel & Deinitable
    ](
        self,
        construction: EffectConstruction[Self.Error, R],
        execution: PreparedScopedExecution[Self.Error],
        var request: Self.Q,
        var call: RpcCallId,
        var metadata: RpcMetadata,
    ) -> Effect[Self.A, Self.Error, R] where (R.Channel.Error == Self.Backend):
        return self.call_with_storage[R](
            construction, execution, request^, call^, metadata^
        )
