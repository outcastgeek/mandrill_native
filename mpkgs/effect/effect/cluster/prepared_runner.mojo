"""Selected native delivery admission and retained recovery-token ownership."""
from std.sys import size_of, align_of
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    Partition,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotPool,
    PoolLease,
    _checked_add,
)
from ..memory.buffer import PreparedValues
from ..cache.index import _row_bytes, _prepare_rows
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from .typed import ClusterAddress, ClaimToken


struct _Addresses:
    pass


struct _Active:
    pass


struct _Diagnostics:
    pass


@fieldwise_init
struct _ActiveRuns(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var entries: PoolLease[PreparedValues[Optional[ClusterAddress]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ClusterAddress]()


@fieldwise_init
struct _ActiveRun(Movable, UnsafeAuditedCapture):
    var active: SharedSlot[_ActiveRuns]
    var index: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_ActiveRuns]()

    def __deinit__(deinit self):
        var address: Optional[ClusterAddress] = None
        var state = self.active._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].entries.value().mutable_span()[self.index]:
                address = (
                    state[].entries.value().mutable_span()[self.index].take()
                )
        _ = address^
        _ = self.active^


@fieldwise_init
struct PreparedClusterClaimToken(Movable, UnsafeAuditedCapture):
    var _owner: SharedSlot[ClaimToken]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ClaimToken]()

    def token(ref self) -> ref[self] ClaimToken:
        return Pointer[ClaimToken, origin_of(self)](
            unsafe_from_address=Int(self._owner._unsafe_mut_pointer())
        )[]

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())


@fieldwise_init
struct PreparedClusterRunnerMemory(Movable, UnsafeAuditedCapture):
    var active: SharedSlot[_ActiveRuns]
    var diagnostics: PreparedMemory
    var per_entity: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_ActiveRuns]()
        require_owned_capture[ClaimToken]()

    @staticmethod
    def storage_bytes(maximum_pending: Int) raises MemoryError -> Int:
        if maximum_pending <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        var total = _row_bytes[Optional[ClusterAddress]](1, maximum_pending)
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                1,
                size_of[_ActiveRuns](),
                max(CACHE_LINE_ALIGNMENT, align_of[_ActiveRuns]()),
            ),
        )
        return _checked_add(
            total,
            PreparedMemory.storage_bytes(
                maximum_pending,
                size_of[ClaimToken](),
                max(CACHE_LINE_ALIGNMENT, align_of[ClaimToken]()),
            ),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan, maximum_pending: Int, per_entity: Int
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(maximum_pending)
        if per_entity <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        var rows = _prepare_rows[Optional[ClusterAddress], _Addresses](
            plan, 1, maximum_pending
        )
        var entries = rows.try_checkout()
        for _ in range(maximum_pending):
            entries.value().append(Optional[ClusterAddress]())
        var active = plan.partition(
            Partition[_Active](
                1,
                size_of[_ActiveRuns](),
                max(CACHE_LINE_ALIGNMENT, align_of[_ActiveRuns]()),
            )
        )
        var diagnostics = plan.partition(
            Partition[_Diagnostics](
                maximum_pending,
                size_of[ClaimToken](),
                max(CACHE_LINE_ALIGNMENT, align_of[ClaimToken]()),
            )
        )
        var pool = diagnostics._memory.try_clone()
        var owner = (
            active._memory.reserve[_ActiveRuns]()
            .initialize(_ActiveRuns(BlockingSpinLock(), entries^))
            .share()
        )
        return Self(owner^, pool^, per_entity)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.active.try_clone(),
            self.diagnostics.try_clone(),
            self.per_entity,
        )

    def reserve(self, address: ClusterAddress) raises MemoryError -> _ActiveRun:
        var owner = self.active.try_clone()
        var selected = -1
        var state = owner._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var matching = 0
            for index in range(len(state[].entries.value())):
                ref current = state[].entries.value().as_span()[index]
                if current:
                    if current.value().equals(address):
                        matching += 1
                elif selected < 0:
                    selected = index
            if matching >= self.per_entity or selected < 0:
                raise MemoryError(MemoryError.NoSlot)
            # Identity retention is admitted only after the physical/concurrency
            # bound succeeds, before the entry becomes visible.
            var held = address.try_clone()
            state[].entries.value().mutable_span()[selected] = held^
        return _ActiveRun(owner^, selected)


from std.utils import Variant
from .typed import ClusterOwner, ClaimOptions
from .memory_store.claims import PreparedClusterClaim as _RawClaim
from ..core.identity import _ErasedIdentity
from .types import SavedChunk
from .memory_store.payload import (
    PreparedClusterPayloadReservation,
    PreparedClusterStoreError,
)
from .types import ClusterError
from ..core.encoded import EncodedBytes
from ..time.duration import UtcMillis
from ..rpc.prepared.wire import (
    PreparedRpcEncoder,
    PreparedRpcHeader,
    PreparedRpcMetadataEntry,
    PreparedRpcWireError,
)
from ..schema.owned_writer import JsonWriter
from ..schema.issue import SchemaIssue


@fieldwise_init
struct PreparedClusterDelivery(Movable, UnsafeAuditedCapture):
    var _claim: _RawClaim[_ErasedIdentity]
    var _token: ClaimToken
    var _reply: PreparedClusterPayloadReservation
    var _active: _ActiveRun

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_RawClaim[_ErasedIdentity]]()
        require_owned_capture[PreparedClusterPayloadReservation]()
        require_owned_capture[_ActiveRun]()

    def token(ref self) -> ref[self] ClaimToken:
        return self._token

    def payload(ref self) -> Span[mut=False, UInt8, origin_of(self)]:
        var view = self._claim.payload.as_span()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(view.unsafe_ptr())
            ),
            length=len(view),
        )

    def reply_capacity(self) -> Int:
        return self._reply.capacity()

    def append_reply(
        mut self, bytes: Span[mut=False, UInt8, _]
    ) raises MemoryError:
        self._reply.extend_from_slice(bytes)

    def encode_reply[
        origin: ImmOrigin,
        MetadataOrigin: ImmOrigin,
        F: def(mut JsonWriter) raises SchemaIssue -> NoneType,
    ](
        mut self,
        var encoder: PreparedRpcEncoder,
        header: PreparedRpcHeader[origin],
        metadata: Span[mut=False, PreparedRpcMetadataEntry, MetadataOrigin],
        var payload: F,
    ) raises PreparedRpcWireError:
        encoder^.encode(header, metadata, self._reply.buffer_mut(), payload^)

    def chunks(
        ref self,
    ) -> Span[mut=False, SavedChunk[EncodedBytes], origin_of(self)]:
        var view = self._claim.chunks()
        return Span(
            unsafe_ptr=Pointer[SavedChunk[EncodedBytes], origin_of(self)](
                unsafe_from_address=Int(view.unsafe_ptr())
            ),
            length=len(view),
        )

    def into_parts(
        deinit self,
    ) -> Tuple[
        _RawClaim[_ErasedIdentity],
        ClaimToken,
        PreparedClusterPayloadReservation,
        _ActiveRun,
    ]:
        return self._claim^, self._token^, self._reply^, self._active^


@fieldwise_init
struct PreparedClusterRunRequest(Movable):
    var owner: ClusterOwner
    var now: UtcMillis
    var lease_until: UtcMillis

    def into_options(deinit self) -> ClaimOptions:
        return ClaimOptions(self.owner^, self.now, self.lease_until, 1)


@fieldwise_init
struct _RunnerFailure[T: Movable & Deinitable, phase: Int](Movable):
    var token: PreparedClusterClaimToken
    var source: Self.T


@fieldwise_init
struct _ClaimFailure(Movable):
    var source: ClusterError


struct PreparedClusterRunnerError[
    E: Movable & Deinitable, C: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    comptime Arm = Variant[
        MemoryError,
        _ClaimFailure,
        _RunnerFailure[Self.E, 1],
        _RunnerFailure[Self.C, 2],
        _RunnerFailure[PreparedClusterStoreError, 3],
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()
        require_owned_capture[PreparedClusterClaimToken]()
        require_owned_capture[PreparedClusterStoreError]()

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    @staticmethod
    def uncertain_claim(source: ClusterError) -> Self:
        return Self(_ClaimFailure(source))

    @staticmethod
    def execution(
        var token: PreparedClusterClaimToken, var source: Self.E
    ) -> Self:
        return Self(_RunnerFailure[Self.E, 1](token^, source^))

    @staticmethod
    def uncertain_completion_clock(
        var token: PreparedClusterClaimToken, var source: Self.C
    ) -> Self:
        return Self(_RunnerFailure[Self.C, 2](token^, source^))

    @staticmethod
    def uncertain_completion(
        var token: PreparedClusterClaimToken,
        var source: PreparedClusterStoreError,
    ) -> Self:
        return Self(
            _RunnerFailure[PreparedClusterStoreError, 3](token^, source^)
        )

    def is_memory(self) -> Bool:
        return self._arm.isa[MemoryError]()

    def is_uncertain_claim(self) -> Bool:
        return self._arm.isa[_ClaimFailure]()

    def is_execution(self) -> Bool:
        return self._arm.isa[_RunnerFailure[Self.E, 1]]()

    def is_uncertain_completion_clock(self) -> Bool:
        return self._arm.isa[_RunnerFailure[Self.C, 2]]()

    def is_uncertain_completion(self) -> Bool:
        return self._arm.isa[_RunnerFailure[PreparedClusterStoreError, 3]]()

    def into_parts(deinit self) -> Self.Arm:
        return self._arm^


from ..runtime.poll import PendingOperation, RunContext
from ..core.outcome import Outcome, FailureReason
from .types import ReplyKind


trait PreparedClusterExecutor(Deinitable, Movable):
    comptime Reservation: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Operation: PendingOperation

    def try_reserve(
        self, owner: ClusterOwner, reply_capacity: Int
    ) raises MemoryError -> Self.Reservation:
        ...

    def execute(
        self,
        var reservation: Self.Reservation,
        var delivery: PreparedClusterDelivery,
    ) -> Self.Operation:
        ...


def check_prepared_executor[T: PreparedClusterExecutor]():
    comptime assert (
        T.Operation.A == Tuple[PreparedClusterDelivery, ReplyKind]
    ), "prepared executor must return its actual delivery and typed reply kind"
    comptime assert (
        T.Operation.E == FailureReason[T.Error]
    ), "prepared executor must preserve its original failure channel"


from std.builtin.rebind import rebind_var
from ..memory.storage import Reservation, _checked_mul
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import (
    RuntimeErrorMapTarget,
    Refusal,
    Defect,
    LibraryDefect,
    PrimaryOutcome,
    Finalization,
)
from .memory_store.prepared import MemoryClusterMessageStore
from .types import ClaimToken as _RawToken
from .identity import (
    ClusterRequestId,
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
    ActivationId,
)
from .runner import ClusterRunOutcome


@fieldwise_init
struct _Projection(Movable):
    var frame: Optional[Reservation[ClaimToken]]


@fieldwise_init
struct _Projected(Movable):
    var token: ClaimToken
    var diagnostic: PreparedClusterClaimToken
    var request: ClusterRequestId

    def into_parts(
        deinit self,
    ) -> Tuple[ClaimToken, PreparedClusterClaimToken, ClusterRequestId]:
        return self.token^, self.diagnostic^, self.request^


def _project_claim(
    mut capture: _Projection, raw: _RawToken[_ErasedIdentity]
) -> Outcome[_Projected, PreparedClusterStoreError]:
    var copied: _RawToken[_ErasedIdentity]
    try:
        copied = raw.try_clone()
    except error:
        return .failure(PreparedClusterStoreError.memory(error))
    var token: ClaimToken
    try:
        token = ClaimToken._from_raw(copied^)
    except error:
        return .failure(PreparedClusterStoreError.store(error))
    try:
        var retained = token.try_clone()
        var request = token.request.try_clone()
        var diagnostic = PreparedClusterClaimToken(
            capture.frame.take().initialize(retained^).share()
        )
        return .success(_Projected(token^, diagnostic^, request^))
    except error:
        return .failure(PreparedClusterStoreError.memory(error))


def _claim_error[
    E: Movable & Deinitable, C: Movable & Deinitable
](var error: PreparedClusterStoreError) -> PreparedClusterRunnerError[E, C]:
    var arm = error^.into_parts()
    if arm.isa[MemoryError]():
        return .memory(arm^.unwrap[MemoryError]())
    return .uncertain_claim(arm^.unwrap[ClusterError]())


def _same_bytes(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Bool:
    if len(left) != len(right):
        return False
    for index in range(len(left)):
        if left[index] != right[index]:
            return False
    return True


def _same_token(left: ClaimToken, right: ClaimToken) -> Bool:
    return (
        left.address.equals(right.address)
        and left.request.equals(right.request)
        and left.owner.address.equals(right.owner.address)
        and left.owner.activation.equals(right.owner.activation)
        and left.owner.generation.value() == right.owner.generation.value()
        and left.claim_generation == right.claim_generation
        and left.attempt == right.attempt
        and left.lease_until.value() == right.lease_until.value()
    )


def _same_raw(raw: _RawToken[_ErasedIdentity], typed: ClaimToken) -> Bool:
    return (
        _same_bytes(
            raw.address.entity_type.as_bytes(),
            typed.address.entity_type.as_bytes(),
        )
        and _same_bytes(
            raw.address.entity.as_bytes(), typed.address.entity.as_bytes()
        )
        and _same_bytes(
            raw.address.shard.as_bytes(), typed.address.shard.as_bytes()
        )
        and _same_bytes(raw.request.as_bytes(), typed.request.as_bytes())
        and _same_bytes(
            raw.owner.address.entity_type.as_bytes(),
            typed.owner.address.entity_type.as_bytes(),
        )
        and _same_bytes(
            raw.owner.address.entity.as_bytes(),
            typed.owner.address.entity.as_bytes(),
        )
        and _same_bytes(
            raw.owner.address.shard.as_bytes(),
            typed.owner.address.shard.as_bytes(),
        )
        and _same_bytes(
            raw.owner.activation.as_bytes(), typed.owner.activation.as_bytes()
        )
        and raw.owner.generation == typed.owner.generation.value()
        and raw.generation == typed.claim_generation
        and raw.attempt == typed.attempt
        and raw.lease_until == Int(typed.lease_until.value())
    )


@fieldwise_init
struct _Original[E: Movable & Deinitable](Movable):
    var token: PreparedClusterClaimToken
    var cause: FailureReason[Self.E]


@fieldwise_init
struct _RunInput[Clock: Movable & Deinitable](Movable):
    var request: PreparedClusterRunRequest
    var clock: Self.Clock

    def into_parts(deinit self) -> Tuple[PreparedClusterRunRequest, Self.Clock]:
        return self.request^, self.clock^


struct _Config[
    T: PreparedClusterExecutor,
    C: Movable & Deinitable,
    Clock: Movable & Deinitable,
    records: Int,
    addresses: Int,
    chunks: Int,
    observers: Int,
](Movable, UnsafeAuditedCapture):
    comptime Store = MemoryClusterMessageStore[
        _ErasedIdentity,
        Self.records,
        Self.addresses,
        Self.chunks,
        Self.observers,
    ]
    var store: Self.Store
    var memory: PreparedClusterRunnerMemory
    var executor: SharedSlot[Self.T]
    var frames: PreparedMemory
    var completed_at: def(var Self.Clock) thin -> Outcome[UtcMillis, Self.C]
    var gate: BlockingSpinLock
    var input: Optional[_RunInput[Self.Clock]]

    def __init__(
        out self,
        var store: Self.Store,
        var memory: PreparedClusterRunnerMemory,
        var executor: SharedSlot[Self.T],
        var frames: PreparedMemory,
        completed_at: def(var Self.Clock) thin -> Outcome[UtcMillis, Self.C],
        var input: _RunInput[Self.Clock],
    ):
        self.store = store^
        self.memory = memory^
        self.executor = executor^
        self.frames = frames^
        self.completed_at = completed_at
        self.gate = BlockingSpinLock()
        self.input = input^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Store]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.C]()
        require_owned_capture[Self.Clock]()


struct _Pending[
    T: PreparedClusterExecutor,
    C: Movable & Deinitable,
    Clock: Movable & Deinitable,
    records: Int,
    addresses: Int,
    chunks: Int,
    observers: Int,
](PendingOperation, UnsafeAuditedCapture):
    comptime Config = _Config[
        Self.T,
        Self.C,
        Self.Clock,
        Self.records,
        Self.addresses,
        Self.chunks,
        Self.observers,
    ]
    comptime A = Optional[ClusterRunOutcome]
    comptime Error = PreparedClusterRunnerError[Self.T.Error, Self.C]
    comptime E = FailureReason[Self.Error]
    var store: Self.Config.Store
    var frames: PreparedMemory
    var original: Optional[Reservation[_Original[Self.T.Error]]]
    var native: Optional[Self.T.Operation]
    var token: Optional[PreparedClusterClaimToken]
    var request: Optional[ClusterRequestId]
    var clock: Optional[Self.Clock]
    var completed_at: def(var Self.Clock) thin -> Outcome[UtcMillis, Self.C]
    var initial: Optional[Outcome[Self.A, Self.E]]
    var done: Bool

    def __init__(
        out self,
        var store: Self.Config.Store,
        var frames: PreparedMemory,
        completed_at: def(var Self.Clock) thin -> Outcome[UtcMillis, Self.C],
    ):
        self.store = store^
        self.frames = frames^
        self.completed_at = completed_at
        self.original = None
        self.native = None
        self.token = None
        self.request = None
        self.clock = None
        self.initial = None
        self.done = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        check_prepared_executor[Self.T]()
        require_owned_capture[Self.T.Operation]()
        require_owned_capture[Self.Clock]()
        require_owned_capture[Self.C]()

    def _failed(mut self, var reason: Self.E) -> Outcome[Self.A, Self.E]:
        self.done = True
        return .failure(reason^)

    def _native_failure(
        mut self,
        var cause: FailureReason[Self.T.Error],
        cancelled: Bool = False,
    ) -> Self.E:
        if cancelled:
            if cause.cleanup_count() == 0:
                return .interrupted()
            var report: Finalization[Self.T.Error]
            try:
                report = cause^.take_finalization()
            except preserved:
                return self._native_failure(preserved^)
            report.primary = PrimaryOutcome[Self.T.Error].interrupted()
            cause = FailureReason[Self.T.Error].finalization_failed(report^)
        var aliases: PreparedValues[PreparedClusterClaimToken]
        var target: RuntimeErrorMapTarget[Self.Error]
        try:
            aliases = PreparedValues[PreparedClusterClaimToken](
                self.frames, _checked_add(cause.cleanup_count(), 1)
            )
            for _ in range(_checked_add(cause.cleanup_count(), 1)):
                aliases.append(self.token.value().try_clone())
            target = RuntimeErrorMapTarget[Self.Error](
                self.frames, cause.cleanup_count()
            )
        except error:
            var held = (
                self.original.take()
                .initialize(_Original(self.token.take(), cause^))
                .erase()
            )
            return .refused(
                Refusal.with_source_cause(
                    error.requested,
                    error.available,
                    0,
                    error.code,
                    unsafe_source=held^,
                )
            )

        def convert(var source: Self.T.Error) {mut aliases} -> Self.Error:
            var chosen = aliases.pop()
            var token = chosen.take()
            return Self.Error.execution(token^, source^)

        return cause^._unsafe_map_error_target_with(target, convert)

    def _commit(
        mut self, var delivery: PreparedClusterDelivery, kind: ReplyKind
    ) -> Outcome[Self.A, Self.E]:
        if not _same_token(
            delivery.token(), self.token.value().token()
        ) or not _same_raw(delivery._claim.token, self.token.value().token()):
            return self._failed(
                .expected(
                    Self.Error.uncertain_completion(
                        self.token.take(),
                        PreparedClusterStoreError.store(
                            ClusterError(ClusterError.StaleClaim)
                        ),
                    )
                )
            )
        var clock = self.clock.take()
        var now: UtcMillis
        var outcome = self.completed_at(clock^)
        try:
            now = outcome^.take()
        except source:
            return self._failed(
                .expected(
                    Self.Error.uncertain_completion_clock(
                        self.token.take(), source^
                    )
                )
            )
        # No suspension separates the successful clock read from the fenced store transition.
        var claim, _, reply, active = delivery^.into_parts()
        var completion: type_of(
            self.store.complete_prepared_now(
                claim.token, kind, reply^, Int(now.value())
            )
        )
        try:
            completion = self.store.complete_prepared_now(
                claim.token, kind, reply^, Int(now.value())
            )
        except source:
            _ = active^
            return self._failed(
                .expected(
                    Self.Error.uncertain_completion(self.token.take(), source^)
                )
            )
        _ = active^
        self.done = True
        return .success(
            Optional[ClusterRunOutcome](
                value=ClusterRunOutcome(self.request.take(), completion)
            )
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        check_prepared_executor[Self.T]()
        if self.done:
            return None
        if self.initial:
            self.done = True
            var result = self.initial.take()
            if result.is_success():
                context._preserve_terminal_success = True
            return result^
        if not self.native:
            return None
        var cancelled = context.interrupted()
        if cancelled:
            self.native.value().request_interrupt()
        var ready = rebind_var[
            Optional[
                Outcome[
                    Tuple[PreparedClusterDelivery, ReplyKind],
                    FailureReason[Self.T.Error],
                ]
            ]
        ](self.native.value().poll(context))
        if not ready:
            return None
        self.native = None
        var result = ready.take()
        if cancelled:
            try:
                _ = result^.take()
            except cause:
                return self._failed(self._native_failure(cause^, True))
            return self._failed(.interrupted())
        var delivered: Tuple[PreparedClusterDelivery, ReplyKind]
        try:
            delivered = result^.take()
        except cause:
            return self._failed(self._native_failure(cause^))
        var delivery, kind = delivered^
        var committed = self._commit(delivery^, kind)
        if committed.is_success():
            context._preserve_terminal_success = True
        return committed^

    def request_interrupt(mut self):
        if self.native:
            self.native.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        if self.native:
            var outcome = rebind_var[
                Outcome[
                    Tuple[PreparedClusterDelivery, ReplyKind],
                    FailureReason[Self.T.Error],
                ]
            ](self.native.value().settle_driver_loss_outcome())
            self.native = None
            try:
                _ = outcome^.take()
            except cause:
                return self._native_failure(cause^)
        return self.driver_lost()

    def __deinit__(deinit self):
        if self.native:
            _ = self.settle_driver_loss()
        _ = self.native^
        _ = self.initial^
        _ = self.clock^
        _ = self.request^
        _ = self.token^
        _ = self.original^
        _ = self.frames^
        _ = self.store^


def _start[
    T: PreparedClusterExecutor,
    C: Movable & Deinitable,
    Clock: Movable & Deinitable,
    records: Int,
    addresses: Int,
    chunks: Int,
    observers: Int,
    R: HasMemory,
](
    owner: SharedSlot[
        _Config[T, C, Clock, records, addresses, chunks, observers]
    ],
    mut env: R,
    context: RunContext,
) raises MemoryError -> _Pending[
    T, C, Clock, records, addresses, chunks, observers
]:
    comptime Config = _Config[
        T, C, Clock, records, addresses, chunks, observers
    ]
    comptime Pending = _Pending[
        T, C, Clock, records, addresses, chunks, observers
    ]
    comptime Error = Pending.Error
    var config = owner._unsafe_mut_pointer()
    var input: Optional[_RunInput[Clock]] = None
    with BlockingScopedLock(Pointer(to=config[].gate)):
        if config[].input:
            input = config[].input.take()
    var pending = Pending(
        config[].store.try_clone(),
        config[].frames.try_clone(),
        config[].completed_at,
    )
    if not input:
        pending.initial = Outcome[Pending.A, Pending.E].failure(
            .defected(Defect.library(LibraryDefect.SyncCallbackConsumed))
        )
        return pending^
    var request, clock = input.take().into_parts()
    if context.interrupted():
        pending.initial = Outcome[Pending.A, Pending.E].failure(.interrupted())
        return pending^
    var typed_owner = request.owner.try_clone()
    var options = request^.into_options()._erase()
    try:
        config[].store.check_prepared_claim_options(options)
    except error:
        pending.initial = Outcome[Pending.A, Pending.E].failure(
            .expected(_claim_error[T.Error, C](error^))
        )
        return pending^
    var active: _ActiveRun
    var diagnostic: Reservation[ClaimToken]
    var reply: PreparedClusterPayloadReservation
    var provider: T.Reservation
    try:
        active = config[].memory.reserve(typed_owner.address)
        diagnostic = config[].memory.diagnostics.reserve[ClaimToken]()
        reply = config[].store.reserve_prepared_payload()
        pending.original = config[].frames.reserve[_Original[T.Error]]()
        provider = (
            config[].executor.value().try_reserve(typed_owner, reply.capacity())
        )
    except error:
        pending.initial = Outcome[Pending.A, Pending.E].failure(
            .expected(Error.memory(error))
        )
        return pending^
    if context.interrupted():
        pending.initial = Outcome[Pending.A, Pending.E].failure(.interrupted())
        return pending^
    var projected: type_of(
        config[].store.claim_one_projected_now[
            _Projection, _Projected, _project_claim
        ](options, _Projection(Optional(diagnostic^)))
    )
    try:
        projected = config[].store.claim_one_projected_now[
            _Projection, _Projected, _project_claim
        ](options, _Projection(Optional(diagnostic^)))
    except error:
        pending.initial = Outcome[Pending.A, Pending.E].failure(
            .expected(_claim_error[T.Error, C](error^))
        )
        return pending^
    var claims, projection = projected^
    var claim = claims.pop_front()
    if not claim:
        pending.initial = Outcome[Pending.A, Pending.E].success(None)
        return pending^
    var token, retained, identity = projection.take().into_parts()
    pending.token = retained^
    pending.request = identity^
    pending.clock = Optional[Clock](value=clock^)
    var delivery = PreparedClusterDelivery(
        claim.take(), token^, reply^, active^
    )
    if context.interrupted():
        pending.initial = Outcome[Pending.A, Pending.E].failure(.interrupted())
        return pending^
    pending.native = config[].executor.value().execute(provider^, delivery^)
    return pending^


def run_next_prepared[
    T: PreparedClusterExecutor,
    C: Movable & Deinitable,
    Clock: Movable & Deinitable,
    R: HasMemory,
    records: Int,
    addresses: Int,
    chunks: Int = records,
    observers: Int = records,
](
    construction: EffectConstruction[PreparedClusterRunnerError[T.Error, C], R],
    store: MemoryClusterMessageStore[
        _ErasedIdentity, records, addresses, chunks, observers
    ],
    memory: PreparedClusterRunnerMemory,
    executor: SharedSlot[T],
    var request: PreparedClusterRunRequest,
    var clock: Clock,
    completed_at: def(var Clock) thin -> Outcome[UtcMillis, C],
) -> Effect[
    Optional[ClusterRunOutcome], PreparedClusterRunnerError[T.Error, C], R
]:
    check_prepared_executor[T]()
    comptime Config = _Config[
        T, C, Clock, records, addresses, chunks, observers
    ]
    comptime Pending = _Pending[
        T, C, Clock, records, addresses, chunks, observers
    ]
    try:
        var config = (
            construction.memory()
            .reserve[Config]()
            .initialize(
                Config(
                    store.try_clone(),
                    memory.try_clone(),
                    executor.try_clone(),
                    construction.memory().try_clone(),
                    completed_at,
                    _RunInput[Clock](request^, clock^),
                )
            )
            .share()
        )
        return Effect[
            Optional[ClusterRunOutcome],
            PreparedClusterRunnerError[T.Error, C],
            R,
        ].pending_reason_with_storage[
            SharedSlot[Config],
            Pending,
            _start[T, C, Clock, records, addresses, chunks, observers, R],
        ](
            construction, config^
        )
    except error:
        return .construction_refused(construction, error^)


from ..runtime.graph_future.context import GraphFutureContext
from ..runtime.graph_future.binding import Binding
from .runner import ClusterRunner


def run_next_prepared_in[
    T: PreparedClusterExecutor,
    C: Movable & Deinitable,
    Clock: Movable & Deinitable,
    R: HasMemory,
    records: Int,
    addresses: Int,
    chunks: Int = records,
    observers: Int = records,
](
    ref context: GraphFutureContext[PreparedClusterRunnerError[T.Error, C], R],
    store: MemoryClusterMessageStore[
        _ErasedIdentity, records, addresses, chunks, observers
    ],
    memory: PreparedClusterRunnerMemory,
    executor: SharedSlot[T],
    var request: PreparedClusterRunRequest,
    var clock: Clock,
    completed_at: def(var Clock) thin -> Outcome[UtcMillis, C],
) -> Binding[
    Optional[ClusterRunOutcome], PreparedClusterRunnerError[T.Error, C], R
]:
    # Binding carries the enclosing invocation's cancellation registration and
    # drives this same admitted operation through its original mutable R.
    return context.bind(
        run_next_prepared[
            T, C, Clock, R, records, addresses, chunks, observers
        ](
            context.construction,
            store,
            memory,
            executor,
            request^,
            clock^,
            completed_at,
        )
    )


__extension ClusterRunner:
    @staticmethod
    def run_next_prepared[
        T: PreparedClusterExecutor,
        C: Movable & Deinitable,
        Clock: Movable & Deinitable,
        R: HasMemory,
        records: Int,
        addresses: Int,
        chunks: Int = records,
        observers: Int = records,
    ](
        construction: EffectConstruction[
            PreparedClusterRunnerError[T.Error, C], R
        ],
        store: MemoryClusterMessageStore[
            _ErasedIdentity, records, addresses, chunks, observers
        ],
        memory: PreparedClusterRunnerMemory,
        executor: SharedSlot[T],
        var request: PreparedClusterRunRequest,
        var clock: Clock,
        completed_at: def(var Clock) thin -> Outcome[UtcMillis, C],
    ) -> Effect[
        Optional[ClusterRunOutcome], PreparedClusterRunnerError[T.Error, C], R
    ]:
        from .prepared_runner import run_next_prepared as invoke_prepared

        return invoke_prepared[
            T, C, Clock, R, records, addresses, chunks, observers
        ](construction, store, memory, executor, request^, clock^, completed_at)

    @staticmethod
    def run_next_prepared_in[
        T: PreparedClusterExecutor,
        C: Movable & Deinitable,
        Clock: Movable & Deinitable,
        R: HasMemory,
        records: Int,
        addresses: Int,
        chunks: Int = records,
        observers: Int = records,
    ](
        ref context: GraphFutureContext[
            PreparedClusterRunnerError[T.Error, C], R
        ],
        store: MemoryClusterMessageStore[
            _ErasedIdentity, records, addresses, chunks, observers
        ],
        memory: PreparedClusterRunnerMemory,
        executor: SharedSlot[T],
        var request: PreparedClusterRunRequest,
        var clock: Clock,
        completed_at: def(var Clock) thin -> Outcome[UtcMillis, C],
    ) -> Binding[
        Optional[ClusterRunOutcome], PreparedClusterRunnerError[T.Error, C], R
    ]:
        from .prepared_runner import run_next_prepared_in as invoke_prepared_in

        return invoke_prepared_in[
            T, C, Clock, R, records, addresses, chunks, observers
        ](context, store, memory, executor, request^, clock^, completed_at)
