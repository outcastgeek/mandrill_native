"""Replay a recorded encoded activity before admitting a fresh body invocation."""
from ..core.computation import (
    Effect,
    Exit,
    _Node,
    _Transition,
    _typed_transition,
)
from ..core.outcome import FailureReason, Defect
from ..core.defect import LibraryDefect
from .types import WorkflowError as _LocalWorkflowError
from ..memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryError,
    ErasedLease,
)
from ..runtime.poll import RunContext
from .types import (
    HasWorkflowEngine,
    StoredRecordedActivity as RecordedActivity,
    EncodedWorkflowOutcome,
)


@fieldwise_init
struct _Request[R: HasMemory & HasWorkflowEngine](Movable):
    var run: Self.R.Engine.Key
    var identity: Self.R.Engine.Key
    var attempt: Int
    var input: Self.R.Engine.Bytes

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.run.try_clone(),
            self.identity.try_clone(),
            self.attempt,
            self.input.try_clone(),
        )


def _record_success[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var value: EncodedWorkflowOutcome[R.Engine.Bytes],
    request: _Request[R],
    mut env: R,
    context: RunContext,
) -> Exit[EncodedWorkflowOutcome[R.Engine.Bytes], R.Engine.Error]:
    comptime A = EncodedWorkflowOutcome[R.Engine.Bytes]
    if context.interrupted():
        return Exit[A, R.Engine.Error].failure(
            FailureReason[R.Engine.Error].interrupted()
        )
    var recorded: RecordedActivity[R.Engine.Key, R.Engine.Bytes]
    try:
        recorded = RecordedActivity(
            request.identity.try_clone(),
            request.attempt,
            request.input.try_clone(),
            value.try_clone(),
        )
    except error:
        return Exit[A, R.Engine.Error].failure(
            FailureReason[R.Engine.Error].expected(on_memory(error))
        )
    try:
        var stored = env.workflow_engine().record_activity_now(
            request.run, recorded
        )
        _ = stored^
        return Exit[A, R.Engine.Error].success(value^)
    except error:
        return Exit[A, R.Engine.Error].failure(
            FailureReason[R.Engine.Error].expected(error^)
        )


def _record[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    capture: Pointer[UInt8, MutUnsafeUntrackedOrigin],
    var input: Optional[ErasedLease],
    var admission: Optional[ErasedLease],
    mut env: R,
    mut context: RunContext,
    fallback: Optional[PreparedMemory],
) -> _Transition:
    comptime A = EncodedWorkflowOutcome[R.Engine.Bytes]
    if not input:
        return _typed_transition[A, R.Engine.Error](
            None, None, MemoryError(MemoryError.InvalidLayout), None
        )
    var owner = input.take()
    # SAFETY: this node has unchanged A/E and a uniquely owned predecessor
    # Exit slot. Failed bodies transfer that initialized owner untouched.
    var cell = owner._unsafe_data().unsafe_bitcast[Exit[A, R.Engine.Error]]()
    if cell[].is_failure():
        return _typed_transition[A, R.Engine.Error](owner^, None, None, None)
    # SAFETY: no callback can observe this unique cell. The non-raising path
    # writes the same exact Exit layout before returning its still-live owner;
    # its destructor and initialized flag remain paired throughout.
    var source = cell.unsafe_take_pointee()
    var request = capture.unsafe_bitcast[_Request[R]]()
    var result: Exit[A, R.Engine.Error]
    try:
        var value = source^.take()
        result = _record_success[R, on_memory](value^, request[], env, context)
    except reason:
        result = Exit[A, R.Engine.Error].failure(reason^)
    cell.unsafe_write(result^)
    return _typed_transition[A, R.Engine.Error](owner^, None, None, None)


def _make[
    R: HasMemory & HasWorkflowEngine,
    body: def(R.Engine.Bytes, mut R) thin -> Effect[
        EncodedWorkflowOutcome[R.Engine.Bytes], R.Engine.Error, R
    ],
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](request: _Request[R], mut env: R) -> Effect[
    EncodedWorkflowOutcome[R.Engine.Bytes], R.Engine.Error, R
]:
    comptime A = EncodedWorkflowOutcome[R.Engine.Bytes]
    comptime Program = Effect[A, R.Engine.Error, R]
    try:
        var prior = env.workflow_engine().inspect_activity_now(
            request.run, request.identity, request.attempt
        )
        if case .some(ref stored) = prior:
            if not stored.encoded_input.equals(request.input):
                return Program.from_exit_once[on_memory](
                    Exit[A, R.Engine.Error].failure(
                        .defected(
                            Defect.library(
                                LibraryDefect.MissingInterpreterOutcome,
                                code=_LocalWorkflowError.ActivityConflict,
                            )
                        )
                    ),
                    env.memory(),
                )
            try:
                return Program.succeed_once[on_memory](
                    stored.outcome.try_clone(), env.memory()
                )
            except error:
                return Program.refused(error^, on_memory)
    except error:
        return Program.fail_once[on_memory](error^, env.memory())
    # Admit all recording graph controls before invoking the external body
    # factory. A completed external operation can still precede append refusal.
    try:
        var node_slot = env.memory().reserve[_Node[R]]()
        var capture_slot = env.memory().reserve[_Request[R]]()
        var retained = request.try_clone()
        var capture = capture_slot^.initialize(retained^)._unsafe_erase()
        var result = body(request.input, env)
        result._materialize(env.memory())
        if result._refusal:
            return result^
        var node = (
            node_slot
            ^.initialize(
                _Node[R](
                    capture^,
                    _record[R, on_memory],
                    None,
                    False,
                    None,
                    0,
                    Program._validate_output_layout,
                )
            )._unsafe_erase()
        )
        var tail = node._unsafe_data().unsafe_bitcast[_Node[R]]()
        if result._unsafe_tail:
            result._unsafe_tail.value()[].next = node^
        else:
            result._unsafe_head = node^
        result._unsafe_tail = tail
        return result^
    except error:
        return Program.refused(error^, on_memory)


def activity[
    R: HasMemory & HasWorkflowEngine,
    body: def(R.Engine.Bytes, mut R) thin -> Effect[
        EncodedWorkflowOutcome[R.Engine.Bytes], R.Engine.Error, R
    ],
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: R.Engine.Key,
    var identity: R.Engine.Key,
    attempt: Int,
    var input: R.Engine.Bytes,
    mut construction: PreparedMemory,
) -> Effect[EncodedWorkflowOutcome[R.Engine.Bytes], R.Engine.Error, R]:
    """Run and record one named attempt, or replay its complete stored outcome.

    The body supplies encoded success or domain failure. Body/runtime failures
    are not recorded. This volatile adapter asserts no physical durability.
    """
    if attempt <= 0 or attempt > Int(UInt32.max):
        return Effect[
            EncodedWorkflowOutcome[R.Engine.Bytes], R.Engine.Error, R
        ].from_exit_once[on_memory](
            Exit[
                EncodedWorkflowOutcome[R.Engine.Bytes], R.Engine.Error
            ].failure(
                .defected(
                    Defect.library(
                        LibraryDefect.MissingInterpreterOutcome,
                        code=_LocalWorkflowError.InvalidIdentity,
                    )
                )
            ),
            construction,
        )
    return Effect[
        EncodedWorkflowOutcome[R.Engine.Bytes], R.Engine.Error, R
    ].defer[
        _Request[R],
        _make[R, body, on_memory],
        on_memory,
    ](
        _Request[R](run^, identity^, attempt, input^), construction
    )
