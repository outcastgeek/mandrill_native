"""Observer cancellation withdraws observation, while accepted grouped work settles."""
from std.atomic import Atomic
from std.collections import Array
from std.testing import assert_equal, assert_true, assert_false
from std.time import sleep
from max.gpu.host import DeviceContext
from effect.data.request_resolver import RequestResolver, RequestScope
from effect.data.request import Request, RequestKey, RequestGroup
from effect.data.request_batch import PreparedResolvedBatch
from effect.data._request_loader import _LoaderCell
from effect.core.computation import Effect, Exit
from effect.core.outcome import FailureReason, Refusal
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.memory.buffer import PreparedValues
from effect.runtime.max_cpu import MAXCPUProvider
from effect.runtime.async_run import start_effect
from effect.runtime.poll import PendingOperation, RunContext
from effect.scope.shared import SharedScope
from effect.scope.owner import PrimaryOutcome
from resolver import Env, retain, Policy, Error, on_memory
from loader import success
from roles import identity


struct Gate(Movable, UnsafeAuditedCapture):
    var entered: Atomic[Int64]
    var release: Atomic[Int64]
    var cancelled: Atomic[Int64]

    def __init__(out self):
        self.entered = Atomic(Int64(0))
        self.release = Atomic(Int64(0))
        self.cancelled = Atomic(Int64(0))

    @staticmethod
    def audit_capture():
        pass  # exact atomics, no application origin


struct Wait(PendingOperation, UnsafeAuditedCapture):
    comptime A = PreparedValues[Exit[Int, Int]]
    comptime E = FailureReason[Int]
    var input: Optional[PreparedValues[Int]]
    var gate: SharedSlot[Gate]
    var memory: PreparedMemory

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Gate]]()
        require_owned_capture[PreparedValues[Int]]()

    def __init__(
        out self,
        var input: PreparedValues[Int],
        var gate: SharedSlot[Gate],
        var memory: PreparedMemory,
    ):
        self.input = input^
        self.gate = gate^
        self.memory = memory^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.interrupted()

    def poll(mut self, mut context: RunContext) -> Optional[Exit[Self.A, Int]]:
        self.gate._unsafe_mut_pointer()[].entered.store(1)
        if context.interrupted():
            self.gate._unsafe_mut_pointer()[].cancelled.store(1)
            return Exit[Self.A, Int].failure(Self.E.interrupted())
        if self.gate.value().release.load() == 0:
            return None
        try:
            var input = self.input.take()
            var output = Self.A(self.memory, len(input))
            while len(input):
                var next = input.pop_front()
                output.append(Exit[Int, Int].success(next.take() * 2))
            return Exit[Self.A, Int].success(output^)
        except error:
            return Exit[Self.A, Int].failure(
                Self.E.refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )


struct TakeWait(PendingOperation, UnsafeAuditedCapture):
    comptime A = Wait.A
    comptime E = Wait.E
    var wait: Optional[Wait]

    @staticmethod
    def audit_capture():
        require_owned_capture[Wait]()

    def __init__(out self, var wait: Optional[Wait]):
        self.wait = wait^

    @staticmethod
    def make(cell: SharedSlot[_LoaderCell[Wait]], mut env: Env) -> Self:
        return Self(cell._unsafe_mut_pointer()[].take())

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.interrupted()

    def poll(mut self, mut context: RunContext) -> Optional[Exit[Self.A, Int]]:
        if self.wait:
            return self.wait.value().poll(context)
        return Exit[Self.A, Int].failure(Self.E.interrupted())


def run(
    gate: SharedSlot[Gate],
    group: RequestGroup,
    var input: PreparedValues[Int],
    mut env: Env,
) -> Effect[Wait.A, Int, Env]:
    try:
        var operation = Wait(input^, gate.try_clone(), env.frames.try_clone())
        var cell = (
            env.frames.reserve[_LoaderCell[Wait]]()
            .initialize(_LoaderCell[Wait](operation^))
            .share()
        )
        return Effect[Wait.A, Int, Env].pending_reason[
            SharedSlot[_LoaderCell[Wait]], TakeWait, TakeWait.make, on_memory
        ](cell^, env.recipes)
    except error:
        return Effect[Wait.A, Int, Env].refused(error^, on_memory)


def request(
    memory: PreparedMemory, value: Int
) raises -> Request[Int, Int, Int]:
    return Request[Int, Int, Int](
        RequestKey.from_stable(identity(memory, 1)),
        RequestGroup.from_stable(identity(memory, 2)),
        value,
    )


def main() raises:
    var memory = PreparedMemory(512, 8192)
    var recipes = PreparedMemory(24, 8192)
    var keys = PreparedMemory(20, 512)
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var env = Env(
        memory.try_clone(),
        recipes.try_clone(),
        MAXCPUProvider[1](contexts^, memory),
        RequestScope(memory),
    )
    var scope = SharedScope[Error].prepare(memory, 1)
    var gate = memory.reserve[Gate]().initialize(Gate()).share()
    var maker = RequestResolver[Int, Int, Int, Env].make[
        SharedSlot[Gate], run, retain
    ](scope, gate.try_clone(), recipes)
    var resolver = success(maker.run(env, Policy()))
    var inputs = PreparedValues[Request[Int, Int, Int]](memory, 1)
    inputs.append(request(keys, 21))
    var query = resolver.resolve_many(inputs^, recipes)
    var started = start_effect(Policy(), query^, retain(env))
    var driver, observer = success(started^)
    while gate.value().entered.load() == 0:
        assert_false(driver.poll())
        sleep(0.0001)
    driver.request_cancel()
    while not driver.poll():
        pass
    var terminal = observer.poll()
    var output = success(terminal.take())
    var row = output.pop_front()
    var interrupted = False
    try:
        var exit = row.take()
        _ = exit^.take()
    except reason:
        interrupted = reason.is_interrupted()
    assert_true(interrupted)
    _ = output^
    _ = observer^
    _ = driver^
    assert_equal(gate.value().cancelled.load(), 0)
    # A new observer attaches to the accepted load rather than starting99.
    var duplicate = resolver.resolve(request(keys, 99), recipes)
    var duplicate_start = start_effect(Policy(), duplicate^, retain(env))
    var duplicate_driver, duplicate_observer = success(duplicate_start^)
    assert_false(duplicate_driver.poll())
    gate._unsafe_mut_pointer()[].release.store(1)
    while not duplicate_driver.poll():
        sleep(0.0001)
    var duplicate_ready = duplicate_observer.poll()
    var result = success(duplicate_ready.take())
    assert_equal(result.value(), 42)
    assert_equal(gate.value().cancelled.load(), 0)
    _ = result^
    _ = duplicate_observer^
    _ = duplicate_driver^
    scope.begin_close(PrimaryOutcome[Error].succeeded())
    var context = RunContext()
    while not scope.poll_close(context):
        sleep(0.0001)
    _ = resolver^
    _ = maker^
    _ = scope^
    _ = env^
    _ = gate^
    assert_equal(memory.usage().active, 0)
    assert_equal(recipes.usage().active, 0)
    assert_equal(keys.usage().active, 0)
    print(
        "RequestResolver: cancelled observer gets ordered Interrupted row;"
        " accepted native loader continues, deduplicates and settles before"
        " observation: PASS"
    )
