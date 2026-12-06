"""Cold, role-checked signal delivery and logical Workflow suspension."""
from std.builtin.rebind import rebind_var
from ..core.computation import Effect, Exit
from ..core.outcome import Outcome
from ..core.encoded import EncodedValue
from ..core.identity import _ErasedIdentity
from ..memory.storage import HasMemory, PreparedMemory, MemoryError
from .types import (
    HasWorkflowEngine,
    WorkflowError,
    StoredRecordedSignal as _Signal,
)
from .identity import WorkflowRunId, WorkflowSignalId, WorkflowVersion
from .typed import _check, _raw_run, _conversion_failure


@fieldwise_init
struct RecordedSignal[B: EncodedValue](Movable):
    var identity: WorkflowSignalId
    var version: WorkflowVersion
    var payload: Self.B

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.identity.try_clone(), self.version, self.payload.try_clone()
        )

    def _erase(deinit self) -> _Signal[_ErasedIdentity, Self.B]:
        var version = Int(self.version.value())
        return _Signal(
            _ErasedIdentity.from_stable[WorkflowSignalId.RoleType, 4](
                self.identity^
            ),
            version,
            self.payload^,
        )

    @staticmethod
    def _from_raw(
        var value: _Signal[_ErasedIdentity, Self.B]
    ) raises WorkflowError -> Self:
        var identity, version, payload = value^.into_parts()
        if version <= 0 or version > Int(UInt32.max):
            raise WorkflowError(WorkflowError.InvalidIdentity)
        var typed_version = WorkflowVersion(UInt32(version))
        try:
            return Self(
                identity^.into_stable[WorkflowSignalId.RoleType, 4](),
                typed_version,
                payload^,
            )
        except error:
            raise WorkflowError(WorkflowError.InvalidIdentity)


struct SignalWait[B: EncodedValue](Movable):
    """Ready owns the recorded signal; Waiting denotes a journaled suspension.
    """

    var _ready: Optional[RecordedSignal[Self.B]]

    def __init__(out self, var ready: Optional[RecordedSignal[Self.B]]):
        self._ready = ready^

    def is_ready(self) -> Bool:
        return Bool(self._ready)

    def into_ready(deinit self) -> Optional[RecordedSignal[Self.B]]:
        return self._ready^


def _decoded[
    R: HasMemory & HasWorkflowEngine
](var raw: _Signal[R.Engine.Key, R.Engine.Bytes]) -> Exit[
    RecordedSignal[R.Engine.Bytes], R.Engine.Error
]:
    try:
        return .success(
            RecordedSignal[R.Engine.Bytes]._from_raw(
                rebind_var[_Signal[_ErasedIdentity, R.Engine.Bytes]](raw^)
            )
        )
    except error:
        return .failure(_conversion_failure[R.Engine.Error](error))


def _deliver[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    value: Tuple[WorkflowRunId, RecordedSignal[R.Engine.Bytes]], mut env: R
) -> Exit[RecordedSignal[R.Engine.Bytes], R.Engine.Error]:
    _check[R]()
    var run: WorkflowRunId
    var signal: RecordedSignal[R.Engine.Bytes]
    try:
        run = value[0].try_clone()
        signal = value[1].try_clone()
    except error:
        return .failure(.expected(on_memory(error)))
    var raw_signal = rebind_var[_Signal[R.Engine.Key, R.Engine.Bytes]](
        signal^._erase()
    )
    var result: _Signal[R.Engine.Key, R.Engine.Bytes]
    try:
        result = env.workflow_engine().deliver_signal_now(
            _raw_run[R](run^), raw_signal
        )
    except error:
        return .failure(.expected(error^))
    return _decoded[R](result^)


def deliver_signal[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: WorkflowRunId,
    var signal: RecordedSignal[R.Engine.Bytes],
    mut construction: PreparedMemory,
) -> Effect[RecordedSignal[R.Engine.Bytes], R.Engine.Error, R]:
    _check[R]()
    return Effect[
        RecordedSignal[R.Engine.Bytes], R.Engine.Error, R
    ].leaf_reason[
        Tuple[WorkflowRunId, RecordedSignal[R.Engine.Bytes]],
        _deliver[R, on_memory],
        on_memory,
    ](
        (run^, signal^), construction
    )


def _lookup[
    R: HasMemory & HasWorkflowEngine,
    waiting: Bool,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    value: Tuple[WorkflowRunId, WorkflowSignalId, WorkflowVersion], mut env: R
) -> Exit[Optional[RecordedSignal[R.Engine.Bytes]], R.Engine.Error]:
    _check[R]()
    var run: WorkflowRunId
    var identity: WorkflowSignalId
    try:
        run = value[0].try_clone()
        identity = value[1].try_clone()
    except error:
        return .failure(.expected(on_memory(error)))
    var key = rebind_var[R.Engine.Key](
        _ErasedIdentity.from_stable[WorkflowSignalId.RoleType, 4](identity^)
    )
    var result: Optional[_Signal[R.Engine.Key, R.Engine.Bytes]]
    try:
        comptime if waiting:
            result = env.workflow_engine().wait_signal_now(
                _raw_run[R](run^), key, Int(value[2].value())
            )
        else:
            result = env.workflow_engine().inspect_signal_now(
                _raw_run[R](run^), key, Int(value[2].value())
            )
    except error:
        return .failure(.expected(error^))
    if not result:
        return .success(None)
    var converted = _decoded[R](result.take())
    try:
        return .success(
            Optional[RecordedSignal[R.Engine.Bytes]](value=converted^.take())
        )
    except reason:
        return .failure(reason^)


def _inspect[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    value: Tuple[WorkflowRunId, WorkflowSignalId, WorkflowVersion], mut env: R
) -> Exit[Optional[RecordedSignal[R.Engine.Bytes]], R.Engine.Error]:
    return _lookup[R, False, on_memory](value, env)


def _wait[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    value: Tuple[WorkflowRunId, WorkflowSignalId, WorkflowVersion], mut env: R
) -> Exit[SignalWait[R.Engine.Bytes], R.Engine.Error]:
    var lookup = _lookup[R, True, on_memory](value, env)
    try:
        return .success(SignalWait(lookup^.take()))
    except reason:
        return .failure(reason^)


def inspect_signal[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: WorkflowRunId,
    var identity: WorkflowSignalId,
    version: WorkflowVersion,
    mut construction: PreparedMemory,
) -> Effect[Optional[RecordedSignal[R.Engine.Bytes]], R.Engine.Error, R]:
    _check[R]()
    return Effect[
        Optional[RecordedSignal[R.Engine.Bytes]], R.Engine.Error, R
    ].leaf_reason[
        Tuple[WorkflowRunId, WorkflowSignalId, WorkflowVersion],
        _inspect[R, on_memory],
        on_memory,
    ](
        (run^, identity^, version), construction
    )


def wait_signal[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: WorkflowRunId,
    var identity: WorkflowSignalId,
    version: WorkflowVersion,
    mut construction: PreparedMemory,
) -> Effect[SignalWait[R.Engine.Bytes], R.Engine.Error, R]:
    _check[R]()
    return Effect[SignalWait[R.Engine.Bytes], R.Engine.Error, R].leaf_reason[
        Tuple[WorkflowRunId, WorkflowSignalId, WorkflowVersion],
        _wait[R, on_memory],
        on_memory,
    ]((run^, identity^, version), construction)
