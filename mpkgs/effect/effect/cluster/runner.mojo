"""Accepted claims execute through R and record completion before delivery."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.builtin.rebind import rebind_var
from .executor import ClusterExecutor, HasClusterExecutor
from .typed import (
    ClusterAddress,
    ClaimOptions,
    ClaimToken,
    PreparedClusterClaim,
)
from .identity import ClusterRequestId
from .types import (
    HasClusterMessageStore,
    DurableClusterMessageStore,
    SavedReply,
)
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    Refusal,
)
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.identity import _ErasedIdentity
from ..core.encoded import EncodedValue
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ..memory.buffer import PreparedValues
from ..time.duration import HasWallClock, UtcMillis


@fieldwise_init
struct _ClaimFailure[S: Movable & Deinitable](Movable):
    var source: Self.S


@fieldwise_init
struct _FencedFailure[S: Movable & Deinitable, phase: Int](Movable):
    var token: Outcome[ClaimToken, MemoryError]
    var source: Self.S


@fieldwise_init
struct _Consumed(ImplicitlyCopyable):
    pass


struct ClusterRunnerError[
    S: Movable & Deinitable, E: Movable & Deinitable, C: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    comptime Arm = Variant[
        _ClaimFailure[Self.S],
        _FencedFailure[Self.E, 1],
        _FencedFailure[Self.C, 2],
        _FencedFailure[Self.S, 3],
        _Consumed,
        MemoryError,
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()

    @staticmethod
    def uncertain_claim(var source: Self.S) -> Self:
        return Self(_ClaimFailure[Self.S](source^))

    @staticmethod
    def execution(
        var token: Outcome[ClaimToken, MemoryError], var source: Self.E
    ) -> Self:
        return Self(_FencedFailure[Self.E, 1](token^, source^))

    @staticmethod
    def uncertain_completion_clock(
        var token: Outcome[ClaimToken, MemoryError], var source: Self.C
    ) -> Self:
        return Self(_FencedFailure[Self.C, 2](token^, source^))

    @staticmethod
    def uncertain_completion(
        var token: Outcome[ClaimToken, MemoryError], var source: Self.S
    ) -> Self:
        return Self(_FencedFailure[Self.S, 3](token^, source^))

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Consumed())

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    def is_execution(self) -> Bool:
        return self._arm.isa[_FencedFailure[Self.E, 1]]()

    def is_uncertain_completion(self) -> Bool:
        return self._arm.isa[_FencedFailure[Self.S, 3]]()

    def is_input_consumed(self) -> Bool:
        return self._arm.isa[_Consumed]()


comptime _Error[
    R: HasClusterMessageStore & HasClusterExecutor & HasWallClock
] = ClusterRunnerError[R.Store.Error, R.Executor.Error, R.WallClockType.Failure]


def _memory[
    R: HasClusterMessageStore & HasClusterExecutor & HasWallClock
](error: MemoryError) -> _Error[R]:
    return _Error[R].memory(error)


# These cells consume the accepted payload and produced reply once. Metadata
# cloning never replaces an original provider failure with its own refusal.
@fieldwise_init
struct _ClaimState[B: EncodedValue](Movable):
    var token: ClaimToken
    var payload: Optional[Self.B]
    var gate: BlockingSpinLock


def _retained_token[
    B: EncodedValue
](state: SharedSlot[_ClaimState[B]]) -> Outcome[ClaimToken, MemoryError]:
    try:
        return .success(state.value().token.try_clone())
    except error:
        return .failure(error^)


def _execution_error[
    R: HasClusterMessageStore & HasClusterExecutor & HasWallClock
](
    state: SharedSlot[_ClaimState[R.Store.Bytes]], var source: R.Executor.Error
) -> _Error[R]:
    return _Error[R].execution(_retained_token(state), source^)


def _clock[
    R: HasClusterMessageStore & HasClusterExecutor & HasWallClock
](state: SharedSlot[_ClaimState[R.Store.Bytes]], mut env: R) -> Exit[
    UtcMillis, _Error[R]
]:
    var now = env.wall_clock().now()
    try:
        return .success(now^.take())
    except source:
        return .failure(
            FailureReason[_Error[R]].expected(
                _Error[R].uncertain_completion_clock(
                    _retained_token(state), source^
                )
            )
        )


@fieldwise_init
struct _Reply[B: EncodedValue](Movable):
    var state: SharedSlot[_ClaimState[Self.B]]
    var reply: Optional[SavedReply[Self.B]]
    var gate: BlockingSpinLock


from .types import StoreCompletion, ClaimToken as _RawToken


@fieldwise_init
struct ClusterRunOutcome(Movable):
    var request: ClusterRequestId
    var completion: StoreCompletion


@fieldwise_init
struct _Complete[B: EncodedValue](Movable):
    var reply: SharedSlot[_Reply[Self.B]]
    var now: UtcMillis


def _record[
    R: HasClusterMessageStore & HasClusterExecutor & HasWallClock
](capture: _Complete[R.Store.Bytes], mut env: R) -> Exit[
    ClusterRunOutcome, _Error[R]
]:
    comptime Error = _Error[R]
    comptime Result = Exit[ClusterRunOutcome, Error]
    comptime assert (
        R.Store.Key == _ErasedIdentity
    ), "Cluster runner requires the checked typed identity store"
    ref state = capture.reply.value().state
    var request: ClusterRequestId
    var token: ClaimToken
    try:
        request = state.value().token.request.try_clone()
        token = state.value().token.try_clone()
    except error:
        return .failure(FailureReason[Error].expected(Error.memory(error)))
    var raw: _RawToken[R.Store.Key]
    try:
        raw = rebind_var[_RawToken[R.Store.Key]](token^._erase())
    except invalid:
        return .failure(
            FailureReason[Error].defected(
                Defect.library(
                    LibraryDefect.MissingInterpreterOutcome, code=invalid.code
                )
            )
        )
    var reply: SavedReply[R.Store.Bytes]
    with BlockingScopedLock(capture.reply._unsafe_mut_pointer()[].gate):
        if not capture.reply.value().reply:
            return .failure(
                FailureReason[Error].expected(Error.input_consumed())
            )
        reply = capture.reply._unsafe_mut_pointer()[].reply.take()
    var kind, payload = reply^.into_parts()
    var completion: StoreCompletion
    try:
        completion = env.cluster_message_store().complete_decision_now(
            raw, kind, payload, Int(capture.now.value())
        )
    except source:
        return .failure(
            FailureReason[Error].expected(
                Error.uncertain_completion(_retained_token(state), source^)
            )
        )
    return .success(ClusterRunOutcome(request^, completion))


@fieldwise_init
struct _AfterClock[
    R: HasClusterMessageStore & HasClusterExecutor & HasWallClock
](Movable):
    var reply: SharedSlot[_Reply[Self.R.Store.Bytes]]
    var construction: EffectConstruction[_Error[Self.R], Self.R]


def _after_clock[
    R: HasClusterMessageStore & HasClusterExecutor & HasWallClock
](capture: _AfterClock[R], var now: UtcMillis, mut env: R) -> Effect[
    ClusterRunOutcome, _Error[R], R
]:
    try:
        return Effect[ClusterRunOutcome, _Error[R], R].leaf_reason_with_storage[
            _Complete[R.Store.Bytes], _record[R]
        ](
            capture.construction,
            _Complete[R.Store.Bytes](capture.reply.try_clone(), now),
        )
    except error:
        return .construction_refused(capture.construction, error^)


@fieldwise_init
struct _Run[R: HasClusterMessageStore & HasClusterExecutor & HasWallClock](
    Movable
):
    var state: SharedSlot[_ClaimState[Self.R.Store.Bytes]]
    var construction: EffectConstruction[_Error[Self.R], Self.R]


def _after_execution[
    R: HasClusterMessageStore & HasClusterExecutor & HasWallClock
](capture: _Run[R], var reply: SavedReply[R.Store.Bytes], mut env: R) -> Effect[
    ClusterRunOutcome, _Error[R], R
]:
    comptime Error = _Error[R]
    try:
        var memory = capture.construction.memory().try_clone()
        var held = (
            memory.reserve[_Reply[R.Store.Bytes]]()
            .initialize(
                _Reply[R.Store.Bytes](
                    capture.state.try_clone(), reply^, BlockingSpinLock()
                )
            )
            .share()
        )
        var now = Effect[UtcMillis, Error, R].leaf_reason_with_storage[
            SharedSlot[_ClaimState[R.Store.Bytes]], _clock[R]
        ](capture.construction, capture.state.try_clone())
        var completion = now^.flat_map_with_storage[
            _AfterClock[R], ClusterRunOutcome, _after_clock[R]
        ](
            capture.construction,
            _AfterClock[R](held^, capture.construction.try_clone()),
        )
        return completion^.uninterruptible_with_storage(capture.construction)
    except error:
        return .construction_refused(capture.construction, error^)


def _execute[
    R: HasClusterMessageStore & HasClusterExecutor & HasWallClock
](capture: _Run[R], var none: NoneType, mut env: R) -> Effect[
    ClusterRunOutcome, _Error[R], R
]:
    comptime Error = _Error[R]
    comptime assert (
        R.Executor.Environment == R
    ), "Cluster executor must preserve the original application environment"
    comptime assert R.Executor.Bytes == R.Store.Bytes, (
        "Cluster executor and message store must preserve identical encoded"
        " bytes"
    )
    try:
        var address = capture.state.value().token.address.try_clone()
        var payload: R.Store.Bytes
        with BlockingScopedLock(capture.state._unsafe_mut_pointer()[].gate):
            if not capture.state.value().payload:
                return Effect[
                    ClusterRunOutcome, Error, R
                ].from_result_once_with_storage(
                    capture.construction, .failure(Error.input_consumed())
                )
            payload = capture.state._unsafe_mut_pointer()[].payload.take()
        var native = env.cluster_executor().execute(
            address^, rebind_var[R.Executor.Bytes](payload^)
        )
        var program = rebind_var[
            Effect[SavedReply[R.Store.Bytes], R.Executor.Error, R]
        ](native^)
        var mapped = program^.map_error_with_storage[
            SharedSlot[_ClaimState[R.Store.Bytes]], Error, _execution_error[R]
        ](capture.construction, capture.state.try_clone())
        return mapped^.flat_map_with_storage[
            _Run[R], ClusterRunOutcome, _after_execution[R]
        ](
            capture.construction,
            _Run[R](
                capture.state.try_clone(), capture.construction.try_clone()
            ),
        )
    except error:
        return .construction_refused(capture.construction, error^)


def _unit(none: NoneType) -> NoneType:
    return None


def run_claim[
    R: HasClusterMessageStore & HasClusterExecutor & HasWallClock
](
    construction: EffectConstruction[_Error[R], R],
    var claim: PreparedClusterClaim[R.Store.Bytes],
) -> Effect[ClusterRunOutcome, _Error[R], R]:
    """Execute one owned accepted claim; a reply is exposed only after commit.
    """
    try:
        # Move the complete claim before moving any interior ownership fields.
        var token, payload, _ = claim^.into_parts()
        var state = (
            construction.memory()
            .reserve[_ClaimState[R.Store.Bytes]]()
            .initialize(
                _ClaimState[R.Store.Bytes](token^, payload^, BlockingSpinLock())
            )
            .share()
        )
        var start = Effect[NoneType, _Error[R], R].sync_with_storage[
            NoneType, _unit
        ](construction, None)
        return start^.flat_map_with_storage[
            _Run[R], ClusterRunOutcome, _execute[R]
        ](construction, _Run[R](state^, construction.try_clone()))
    except error:
        return .construction_refused(construction, error^)


from ..runtime.shared_fork import (
    HasTaskSpawner,
    fork_shared_effect_recipe_with_storage,
)
from ..runtime.max_cpu import RawEffectFiberOperation
from ..runtime.parallel import PositiveWidth
from ..runtime.poll import PendingOperation, RunContext
from ..scope.owner import OwnedFiber
from ..scope.shared import SharedScope
from ..scope.execution import PreparedScopedExecution
from ..scope.scoped import scoped_with_storage
from ..core.iteration import iterate_with_storage
from .types import (
    PreparedClusterClaims as _RawClaims,
    PreparedClusterClaim as _RawClaim,
    ClaimOptions as _RawOptions,
    ClusterError,
)

comptime _RunResult[
    R: HasClusterMessageStore & HasClusterExecutor & HasWallClock
] = Outcome[ClusterRunOutcome, _Error[R]]
comptime _Fiber[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
] = OwnedFiber[
    RawEffectFiberOperation[_RunResult[R], _Error[R], R, R.task_width],
    _Error[R],
]


def _child[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](none: NoneType, env: R) raises FailureReason[_Error[R]] -> R:
    try:
        return env.task_environment()
    except error:
        raise FailureReason[_Error[R]].expected(_Error[R].memory(error))


@fieldwise_init
struct _Active[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](Movable):
    var index: Int
    var fiber: _Fiber[Self.R]


@fieldwise_init
struct _Batch[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](Movable):
    var remaining: PreparedValues[PreparedClusterClaim[Self.R.Store.Bytes]]
    var active: PreparedValues[_Active[Self.R]]
    var output: PreparedValues[Optional[_RunResult[Self.R]]]
    var result: PreparedValues[_RunResult[Self.R]]
    var next: Int
    var receipt: Optional[SharedErasedLease]
    var width: PositiveWidth
    var scope: SharedScope[_Error[Self.R]]
    var construction: EffectConstruction[_Error[Self.R], Self.R]

    def finish(
        deinit self,
    ) raises MemoryError -> PreparedValues[_RunResult[Self.R]]:
        for index in range(len(self.output)):
            self.result.append(self.output._unsafe_at(index).take())
        return self.result^


struct _Cell[T: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var state: Optional[Self.T]

    def __init__(out self, var state: Self.T):
        self.gate = BlockingSpinLock()
        self.state = state^


@fieldwise_init
struct _Advance[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](Movable):
    var cell: SharedSlot[_Cell[_Batch[Self.R]]]
    var construction: EffectConstruction[_Error[Self.R], Self.R]


def _forked[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](capture: _Advance[R], var fiber: _Fiber[R], mut env: R) -> Effect[
    _Batch[R], _Error[R], R
]:
    var state: Optional[_Batch[R]] = None
    with BlockingScopedLock(capture.cell._unsafe_mut_pointer()[].gate):
        if capture.cell._unsafe_mut_pointer()[].state:
            state = capture.cell._unsafe_mut_pointer()[].state.take()
    if not state:
        return .from_exit_once_with_storage(
            capture.construction,
            .failure(
                .defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            ),
        )
    try:
        var index = state.value().next
        state.value().active.append(_Active[R](index, fiber^))
        state.value().next += 1
    except error:
        return .construction_refused(capture.construction, error^)
    return .from_result_once_with_storage(
        capture.construction, .success(state.take())
    )


def _joined[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](
    capture: _Advance[R], var result: Tuple[Int, _RunResult[R]], mut env: R
) -> Effect[_Batch[R], _Error[R], R]:
    var state: Optional[_Batch[R]] = None
    with BlockingScopedLock(capture.cell._unsafe_mut_pointer()[].gate):
        if capture.cell._unsafe_mut_pointer()[].state:
            state = capture.cell._unsafe_mut_pointer()[].state.take()
    if not state:
        return .from_exit_once_with_storage(
            capture.construction,
            .failure(
                .defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            ),
        )
    var slot, value = result^
    var pointer = Pointer[_Active[R], MutUnsafeUntrackedOrigin](
        unsafe_from_address=state.value()
        .active._unsafe_buffer.value()
        .address()
    )
    var finished = pointer.unsafe_offset(slot).unsafe_take_pointee()
    for index in range(slot + 1, len(state.value().active)):
        var next = pointer.unsafe_offset(index).unsafe_take_pointee()
        pointer.unsafe_offset(index - 1).unsafe_write(next^)
    state.value().active._unsafe_length -= 1
    state.value().output._unsafe_at(finished.index) = value^
    return .from_result_once_with_storage(
        capture.construction, .success(state.take())
    )


def _condition[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](state: _Batch[R], env: R) -> Bool:
    return len(state.remaining) != 0 or len(state.active) != 0


def _step[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](var state: _Batch[R], mut env: R) -> Effect[_Batch[R], _Error[R], R]:
    var construction: EffectConstruction[_Error[R], R]
    try:
        construction = state.construction.try_clone()
    except error:
        return .refused(error^, state.construction._on_memory)
    try:
        var cell = (
            construction.memory()
            .reserve[_Cell[_Batch[R]]]()
            .initialize(_Cell[_Batch[R]](state^))
            .share()
        )
        var next = _Advance[R](cell.try_clone(), construction.try_clone())
        var pointer = cell._unsafe_mut_pointer()
        if (
            len(pointer[].state.value().remaining)
            and len(pointer[].state.value().active)
            < pointer[].state.value().width.value()
        ):
            var claim = pointer[].state.value().remaining.pop_front()
            var program = run_claim[R](
                construction, claim.take()
            ).either_with_storage(construction)
            var fork = fork_shared_effect_recipe_with_storage[
                NoneType, _RunResult[R], _Error[R], R, R, _child[R]
            ](construction, None, program^, pointer[].state.value().scope)
            return fork^.flat_map_with_storage[
                _Advance[R], _Batch[R], _forked[R]
            ](construction, next^)
        var joined = Effect[
            Tuple[Int, _RunResult[R]], _Error[R], R
        ].pending_reason_with_storage[
            SharedSlot[_Cell[_Batch[R]]], _JoinAny[R], _join_any[R]
        ](
            construction, cell.try_clone()
        )
        return joined^.flat_map_with_storage[
            _Advance[R], _Batch[R], _joined[R]
        ](construction, next^)
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _Options(Movable):
    var input: Optional[ClaimOptions]
    var gate: BlockingSpinLock


@fieldwise_init
struct _Plan[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](Movable):
    var options: SharedSlot[_Options]
    var width: PositiveWidth
    var construction: EffectConstruction[_Error[Self.R], Self.R]


@fieldwise_init
struct _ClaimPlan[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](Movable):
    var plan: _Plan[Self.R]
    var scope: SharedScope[_Error[Self.R]]


def _claim[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](capture: _ClaimPlan[R], mut env: R) -> Exit[
    _RawClaims[R.Store.Key, R.Store.Bytes, R.Store.ClaimCapacity], _Error[R]
]:
    comptime Error = _Error[R]
    comptime assert (
        R.Store.Key == _ErasedIdentity
    ), "runner store keys must use the typed Cluster role adapter"
    var options: ClaimOptions
    with BlockingScopedLock(capture.plan.options._unsafe_mut_pointer()[].gate):
        if not capture.plan.options.value().input:
            return .failure(.expected(Error.input_consumed()))
        options = capture.plan.options._unsafe_mut_pointer()[].input.take()
    var raw = rebind_var[_RawOptions[R.Store.Key]](options^._erase())
    try:
        return .success(
            env.cluster_message_store().claim_now(
                raw.owner, raw.now, raw.lease_until, raw.limit
            )
        )
    except source:
        return .failure(.expected(Error.uncertain_claim(source^)))


def _finish[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](
    construction: EffectConstruction[_Error[R], R],
    var state: _Batch[R],
    mut env: R,
) -> Effect[PreparedValues[_RunResult[R]], _Error[R], R]:
    try:
        return .from_result_once_with_storage(
            construction, .success(state^.finish())
        )
    except error:
        return .construction_refused(construction, error^)


def _claimed[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](
    capture: _ClaimPlan[R],
    var claims: _RawClaims[R.Store.Key, R.Store.Bytes, R.Store.ClaimCapacity],
    mut env: R,
) -> Effect[PreparedValues[_RunResult[R]], _Error[R], R]:
    comptime Error = _Error[R]
    comptime assert (
        R.Store.Key == _ErasedIdentity
    ), "claimed records must retain checked typed identity roles"
    ref construction = capture.plan.construction
    if claims.length < 0 or claims.length > R.Store.ClaimCapacity:
        return .from_exit_once_with_storage(
            construction,
            .failure(
                .defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            ),
        )
    try:
        var remaining = PreparedValues[PreparedClusterClaim[R.Store.Bytes]](
            env.memory(), claims.length
        )
        var active = PreparedValues[_Active[R]](
            env.memory(), min(capture.plan.width.value(), claims.length)
        )
        var output = PreparedValues[Optional[_RunResult[R]]](
            env.memory(), claims.length
        )
        var result = PreparedValues[_RunResult[R]](env.memory(), claims.length)
        for _ in range(claims.length):
            output.append(None)
        for index in range(claims.length):
            var raw: _RawClaim[R.Store.Key, R.Store.Bytes]
            try:
                raw = claims.take(index)
            except invalid:
                return .from_exit_once_with_storage(
                    construction,
                    .failure(
                        .defected(
                            Defect.library(
                                LibraryDefect.MissingInterpreterOutcome,
                                code=invalid.code,
                            )
                        )
                    ),
                )
            var typed: PreparedClusterClaim[R.Store.Bytes]
            try:
                typed = PreparedClusterClaim[R.Store.Bytes]._from_raw(
                    rebind_var[_RawClaim[_ErasedIdentity, R.Store.Bytes]](raw^)
                )
            except invalid:
                return .from_exit_once_with_storage(
                    construction,
                    .failure(
                        .defected(
                            Defect.library(
                                LibraryDefect.MissingInterpreterOutcome,
                                code=invalid.code,
                            )
                        )
                    ),
                )
            remaining.append(typed^)
        var receipt: Optional[SharedErasedLease] = None
        if claims.receipt:
            receipt = claims.receipt.take()
        var state = _Batch[R](
            remaining^,
            active^,
            output^,
            result^,
            0,
            receipt^,
            capture.plan.width,
            capture.scope.try_clone(),
            construction.try_clone(),
        )
        var initial = Effect[_Batch[R], Error, R].from_result_once_with_storage(
            construction, .success(state^)
        )
        var loop = iterate_with_storage[
            _Batch[R], Error, R, _condition[R], _step[R]
        ](construction, initial^)
        return loop^.flat_map_with_storage[
            EffectConstruction[_Error[R], R],
            PreparedValues[_RunResult[R]],
            _finish[R],
        ](construction, construction.try_clone())
    except error:
        return .construction_refused(construction, error^)


def _make[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](
    capture: _Plan[R], scope: SharedScope[_Error[R]], mut env: R
) raises FailureReason[_Error[R]] -> Effect[
    PreparedValues[_RunResult[R]], _Error[R], R
]:
    try:
        var plan = _Plan[R](
            capture.options.try_clone(),
            capture.width,
            capture.construction.try_clone(),
        )
        var input = _ClaimPlan[R](plan^, scope.try_clone())
        var next = _ClaimPlan[R](
            _Plan[R](
                capture.options.try_clone(),
                capture.width,
                capture.construction.try_clone(),
            ),
            scope.try_clone(),
        )
        var claim = Effect[
            _RawClaims[R.Store.Key, R.Store.Bytes, R.Store.ClaimCapacity],
            _Error[R],
            R,
        ].leaf_reason_with_storage[_ClaimPlan[R], _claim[R]](
            capture.construction, input^
        )
        return claim^.flat_map_with_storage[
            _ClaimPlan[R], PreparedValues[_RunResult[R]], _claimed[R]
        ](capture.construction, next^)
    except error:
        raise FailureReason[_Error[R]].expected(_Error[R].memory(error))


struct ClusterRunner:
    @staticmethod
    def run_once[
        R: HasTaskSpawner
        & HasClusterMessageStore
        & HasClusterExecutor
        & HasWallClock
        & Deinitable
    ](
        construction: EffectConstruction[_Error[R], R],
        execution: PreparedScopedExecution[_Error[R]],
        var options: ClaimOptions,
        parallelism: PositiveWidth,
    ) -> Effect[PreparedValues[_RunResult[R]], _Error[R], R]:
        try:
            var owned = (
                construction.memory()
                .reserve[_Options]()
                .initialize(_Options(options^, BlockingSpinLock()))
                .share()
            )
            var plan = _Plan[R](owned^, parallelism, construction.try_clone())
            return scoped_with_storage[
                _Plan[R], PreparedValues[_RunResult[R]], _Error[R], R, _make[R]
            ](construction, plan^, 0, execution.try_clone())
        except error:
            return .construction_refused(construction, error^)

    @staticmethod
    def run_once_durable[
        R: HasTaskSpawner
        & HasClusterMessageStore
        & HasClusterExecutor
        & HasWallClock
        & Deinitable
    ](
        construction: EffectConstruction[_Error[R], R],
        execution: PreparedScopedExecution[_Error[R]],
        var options: ClaimOptions,
        parallelism: PositiveWidth,
    ) -> Effect[PreparedValues[_RunResult[R]], _Error[R], R] where conforms_to(
        R.Store, DurableClusterMessageStore
    ):
        return ClusterRunner.run_once[R](
            construction, execution, options^, parallelism
        )


@fieldwise_init
struct _JoinAny[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](PendingOperation):
    comptime A = Tuple[Int, _RunResult[Self.R]]
    comptime E = FailureReason[_Error[Self.R]]
    var cell: SharedSlot[_Cell[_Batch[Self.R]]]
    var done: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        var pointer = self.cell._unsafe_mut_pointer()
        if not pointer[].state:
            self.done = True
            return Outcome[Self.A, Self.E].failure(self.driver_lost())
        for index in range(len(pointer[].state.value().active)):
            try:
                var ready = (
                    pointer[]
                    .state.value()
                    .active._unsafe_at(index)
                    .fiber.poll(context)
                )
                if ready:
                    self.done = True
                    var outcome = ready.take()
                    try:
                        return Outcome[Self.A, Self.E].success(
                            (index, outcome^.take())
                        )
                    except reason:
                        return Outcome[Self.A, Self.E].failure(reason^)
            except error:
                self.done = True
                return Outcome[Self.A, Self.E].failure(self.driver_lost())
        return None

    def request_interrupt(mut self):
        var pointer = self.cell._unsafe_mut_pointer()
        if pointer[].state:
            for index in range(len(pointer[].state.value().active)):
                pointer[].state.value().active._unsafe_at(
                    index
                ).fiber.request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        # The enclosing canonical scope retains and joins every accepted task;
        # this operation owns observation handles, never a second task engine.
        self.request_interrupt()
        return self.driver_lost()


def _join_any[
    R: HasTaskSpawner
    & HasClusterMessageStore
    & HasClusterExecutor
    & HasWallClock
    & Deinitable
](
    cell: SharedSlot[_Cell[_Batch[R]]], mut env: R, context: RunContext
) raises MemoryError -> _JoinAny[R]:
    return _JoinAny[R](cell.try_clone(), False)
