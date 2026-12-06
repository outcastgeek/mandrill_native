from effect.workflow.types import WorkflowOutcomeKind
from effect.workflow import (
    activity,
    wait_deadline,
    RecordedDeadline,
    deliver_signal,
    inspect_signal,
    wait_signal,
    RecordedSignal,
    PreparedWorkflowEngine,
    WorkflowVersion,
    WorkflowHandle,
    WorkflowRegistration,
    register,
    start,
    inspect,
    WorkflowHead,
    RecordedActivity,
    EncodedWorkflowOutcome,
    transition,
    record_activity,
    inspect_activity,
    complete,
)
from effect.workflow.types import (
    HasWorkflowEngine,
    WorkflowError,
    WorkflowStatus,
)
from effect.workflow.lifecycle_types import (
    WorkflowCheckpoint,
    WorkflowStatus as ClosedWorkflowStatus,
)
from effect.workflow.identity import (
    WorkflowRunId,
    WorkflowDefinitionId,
    WorkflowActivityId,
    WorkflowDeadlineId,
    WorkflowSignalId,
)
from effect.time.duration import UtcMillis
from effect.core.encoded import EncodedBytes
from effect.data.primary_key import KeyDomain, StableKey
from effect.encoding.bytes import ByteBuffer, PreparedBytePool
from effect.memory.storage import PreparedMemory, HasMemory, Region, RegionKey
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from std.sys import size_of
from std.testing import assert_equal


struct App(KeyDomain):
    comptime TAG = "app"


struct Payloads:
    pass


comptime Engine = PreparedWorkflowEngine[EncodedBytes, 2, 2, 2]


@fieldwise_init
struct Env(HasMemory, HasWorkflowEngine):
    comptime Engine = PreparedWorkflowEngine[EncodedBytes, 2, 2, 2]
    var storage: PreparedMemory
    var engine: Self.Engine
    var calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def workflow_engine(ref self) -> ref[self] Self.Engine:
        return self.engine


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = WorkflowError

    def refusal(self, var reason: Refusal) -> WorkflowError:
        return WorkflowError(WorkflowError.Storage, reason.code)

    def interruption(self) -> WorkflowError:
        return WorkflowError(100)

    def provider_failure(self, reason: ProviderFailure) -> WorkflowError:
        return WorkflowError(101)

    def defect(self, var reason: Defect) -> WorkflowError:
        return WorkflowError(102)

    def finalization(
        self, var reason: Finalization[WorkflowError]
    ) -> WorkflowError:
        return WorkflowError(103)


from effect.core.computation import Effect


def body(
    input: EncodedBytes, mut env: Env
) -> Effect[EncodedWorkflowOutcome[EncodedBytes], WorkflowError, Env]:
    env.calls += 1
    try:
        return Effect[
            EncodedWorkflowOutcome[EncodedBytes], WorkflowError, Env
        ].succeed_once[WorkflowError.from_memory](
            EncodedWorkflowOutcome(
                WorkflowOutcomeKind.Succeeded, input.try_clone()
            ),
            env.memory(),
        )
    except error:
        return Effect[
            EncodedWorkflowOutcome[EncodedBytes], WorkflowError, Env
        ].refused(error^, WorkflowError.from_memory)


def main() raises:
    var key_memory = PreparedMemory(2, 256)
    var encoded: Array[UInt8, 69] = [
        1,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        3,
        97,
        112,
        112,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        2,
        110,
        115,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        3,
        1,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        2,
        104,
        105,
        2,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        2,
        0,
        255,
        3,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        8,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        42,
    ]
    var key = StableKey[App].from_encoded(Span(encoded).as_imm(), key_memory)
    var deadline_id = WorkflowDeadlineId.from_stable(key.try_clone())
    var signal_id = WorkflowSignalId.from_stable(key.try_clone())
    var activity_id = WorkflowActivityId.from_stable(key.try_clone())
    var run = WorkflowRunId.from_stable(key^)
    var backing = PreparedMemory(4, 64)
    var controls = PreparedMemory(5, 512)
    var slots = Region[Payloads](
        RegionKey[Payloads](), 4, size_of[ByteBuffer]()
    )
    var pool = PreparedBytePool(slots^, backing, controls, 32)
    var name_bytes = pool.checkout()
    name_bytes.append(UInt8(97))
    var name = EncodedBytes(name_bytes^.share(controls))
    var definition: WorkflowDefinitionId
    try:
        definition = WorkflowDefinitionId.from_bytes(name^)
    except error:
        raise Error("definition name", error.code)
    var signature_bytes = pool.checkout()
    signature_bytes.append(UInt8(1))
    var signature = EncodedBytes(signature_bytes^.share(controls))
    var input_bytes = pool.checkout()
    input_bytes.append(UInt8(2))
    var input = EncodedBytes(input_bytes^.share(controls))
    var version: WorkflowVersion
    try:
        version = WorkflowVersion(UInt32(1))
    except error:
        raise Error("version", error.code)
    var state = PreparedMemory(1, 8192)
    var engine = Engine.prepare(state, 128, 32, 128)
    var env = Env(PreparedMemory(16, 4096), engine.try_clone(), 0)
    var construction = PreparedMemory(32, 4096)
    var registration = register[Env, WorkflowError.from_memory](
        WorkflowRegistration(definition.try_clone(), version, signature^),
        construction,
    )
    var program = start[Env, WorkflowError.from_memory](
        WorkflowHandle(run.try_clone(), definition.try_clone(), version),
        input.try_clone(),
        construction,
    )
    var same_run: Bool
    var same_definition: Bool
    var checkpoint: WorkflowCheckpoint[EncodedBytes]
    var initial_head: WorkflowHead[EncodedBytes]
    try:
        _ = registration.run(env, Policy()).take()
        initial_head = program.run(env, Policy()).take()
        same_run = initial_head.handle.run == run
        same_definition = initial_head.handle.definition == definition
    except error:
        raise Error("typed workflow: ", error.code)
    try:
        checkpoint = initial_head.checkpoint()
    except error:
        raise Error("typed checkpoint retention")
    assert_equal(same_run, True)
    assert_equal(same_definition, True)
    var observed = inspect[Env, WorkflowError.from_memory](
        run.try_clone(), construction
    )
    var observed_ready: Bool
    try:
        var head = observed.run(env, Policy()).take()
        observed_ready = Bool(head)
    except error:
        raise Error("typed inspect", error.code)
    assert_equal(observed_ready, True)
    var running = transition[Env, WorkflowError.from_memory](
        run.try_clone(),
        checkpoint^,
        ClosedWorkflowStatus[EncodedBytes].running(),
        construction,
    )
    var execution: UInt64
    try:
        var head = running.run(env, Policy()).take()
        execution = head.execution
    except error:
        raise Error("typed transition", error.code)
    assert_equal(execution, 1)
    var waiting = wait_signal[Env, WorkflowError.from_memory](
        run.try_clone(), signal_id.try_clone(), version, construction
    )
    var waiting_checks: Tuple[Bool, Int, Bool]
    try:
        var result = waiting.run(env, Policy()).take()
        var head = observed.run(env, Policy()).take()
        waiting_checks = (
            result.is_ready(),
            head.value().status._raw_code(),
            head.value().waiting_on.value().is_signal(),
        )
    except error:
        raise Error("typed wait signal", error.code)
    assert_equal(waiting_checks[0], False)
    assert_equal(waiting_checks[1], WorkflowStatus.Suspended)
    assert_equal(waiting_checks[2], True)
    var delivery = deliver_signal[Env, WorkflowError.from_memory](
        run.try_clone(),
        RecordedSignal(signal_id.try_clone(), version, input.try_clone()),
        construction,
    )
    var delivery_checks: Tuple[Bool, Int, Bool, Bool, Bool, Bool]
    try:
        var signal = delivery.run(env, Policy()).take()
        _ = delivery.run(env, Policy()).take()
        var head = observed.run(env, Policy()).take()
        var ready = waiting.run(env, Policy()).take()
        var is_ready = ready.is_ready()
        var ready_signal = ready^.into_ready()
        delivery_checks = (
            signal.identity == signal_id,
            head.value().status._raw_code(),
            Bool(head.value().waiting_on),
            head.value().wake_reason.value().is_signal(),
            is_ready,
            ready_signal.value().payload.equals(input),
        )
    except error:
        raise Error("typed deliver signal", error.code)
    assert_equal(delivery_checks[0], True)
    assert_equal(delivery_checks[1], WorkflowStatus.Ready)
    assert_equal(delivery_checks[2], False)
    assert_equal(delivery_checks[3], True)
    assert_equal(delivery_checks[4], True)
    assert_equal(delivery_checks[5], True)
    var signal_read = inspect_signal[Env, WorkflowError.from_memory](
        run.try_clone(), signal_id.try_clone(), version, construction
    )
    var signal_present: Bool
    try:
        var signal = signal_read.run(env, Policy()).take()
        signal_present = Bool(signal)
    except error:
        raise Error("typed inspect signal", error.code)
    assert_equal(signal_present, True)
    var alternate_buffer = pool.checkout()
    alternate_buffer.append(UInt8(9))
    var alternate = EncodedBytes(alternate_buffer^.share(controls))
    var conflict = deliver_signal[Env, WorkflowError.from_memory](
        run.try_clone(),
        RecordedSignal(signal_id.try_clone(), version, alternate^),
        construction,
    )
    var conflict_code = 0
    try:
        _ = conflict.run(env, Policy()).take()
    except error:
        conflict_code = error.code
    assert_equal(conflict_code, WorkflowError.SignalConflict)
    var mismatched_version: WorkflowVersion
    try:
        mismatched_version = WorkflowVersion(UInt32(2))
    except error:
        raise Error("mismatched signal version construction", error.code)
    var mismatch = wait_signal[Env, WorkflowError.from_memory](
        run.try_clone(), signal_id.try_clone(), mismatched_version, construction
    )
    var mismatch_code = 0
    try:
        _ = mismatch.run(env, Policy()).take()
    except error:
        mismatch_code = error.code
    assert_equal(mismatch_code, WorkflowError.DefinitionMismatch)
    var deadline_wait = wait_deadline[Env, WorkflowError.from_memory](
        run.try_clone(),
        RecordedDeadline(deadline_id.try_clone(), UtcMillis(Int64(100))),
        UtcMillis(Int64(99)),
        construction,
    )
    var deadline_checks: Tuple[Bool, Int, Bool, Int64]
    try:
        var result = deadline_wait.run(env, Policy()).take()
        var head = observed.run(env, Policy()).take()
        deadline_checks = (
            result.is_waiting(),
            head.value().status._raw_code(),
            head.value().waiting_on.value().is_deadline(),
            head.value().deadline.value().at.value(),
        )
    except error:
        raise Error("typed deadline suspension", error.code)
    assert_equal(deadline_checks[0], True)
    assert_equal(deadline_checks[1], WorkflowStatus.Suspended)
    assert_equal(deadline_checks[2], True)
    assert_equal(deadline_checks[3], Int64(100))
    var deadline_due = wait_deadline[Env, WorkflowError.from_memory](
        run.try_clone(),
        RecordedDeadline(deadline_id.try_clone(), UtcMillis(Int64(100))),
        UtcMillis(Int64(100)),
        construction,
    )
    var due_checks: Tuple[Bool, Int, Bool, Bool]
    try:
        var result = deadline_due.run(env, Policy()).take()
        var head = observed.run(env, Policy()).take()
        due_checks = (
            result.is_due(),
            head.value().status._raw_code(),
            Bool(head.value().waiting_on),
            head.value().wake_reason.value().is_deadline(),
        )
    except error:
        raise Error("typed deadline due", error.code)
    assert_equal(due_checks[0], True)
    assert_equal(due_checks[1], WorkflowStatus.Ready)
    assert_equal(due_checks[2], False)
    assert_equal(due_checks[3], True)
    var recording = record_activity[Env, WorkflowError.from_memory](
        run.try_clone(),
        RecordedActivity(
            activity_id.try_clone(),
            UInt32(1),
            input.try_clone(),
            EncodedWorkflowOutcome(
                WorkflowOutcomeKind.Succeeded, input.try_clone()
            ),
        ),
        construction,
    )
    var same_activity: Bool
    try:
        var record = recording.run(env, Policy()).take()
        same_activity = record.identity == activity_id
    except error:
        raise Error("typed activity record", error.code)
    assert_equal(same_activity, True)
    var replaying = inspect_activity[Env, WorkflowError.from_memory](
        run.try_clone(), activity_id.try_clone(), UInt32(1), construction
    )
    var replayed: Bool
    try:
        var record = replaying.run(env, Policy()).take()
        replayed = Bool(record)
    except error:
        raise Error("typed activity inspect", error.code)
    assert_equal(replayed, True)
    var completing = complete[Env, WorkflowError.from_memory](
        run.try_clone(),
        EncodedWorkflowOutcome(
            WorkflowOutcomeKind.Succeeded, input.try_clone()
        ),
        construction,
    )
    var terminal: Int
    var terminal_payload: Bool
    try:
        var head = completing.run(env, Policy()).take()
        terminal = head.status._raw_code()
        terminal_payload = Bool(
            head.outcome()
        ) and head.outcome().value()[].payload.equals(input)
    except error:
        raise Error("typed complete", error.code)
    assert_equal(terminal, WorkflowStatus.Completed)
    assert_equal(terminal_payload, True)
    var durable = activity[Env, body, WorkflowError.from_memory](
        run.try_clone(),
        activity_id.try_clone(),
        UInt32(1),
        input.try_clone(),
        construction,
    )
    try:
        _ = durable.run(env, Policy()).take()
    except error:
        raise Error("typed replay activity", error.code)
    assert_equal(env.calls, 0)
    assert_equal(env.storage.usage().active, 0)
    print(
        "typed workflow: source identity roles survive checked storage erasure"
        " and typed delivery PASS"
    )
