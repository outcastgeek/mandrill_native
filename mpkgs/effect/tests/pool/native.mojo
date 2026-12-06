from std.atomic import Atomic
from std.time import monotonic, sleep
from std.testing import assert_true, assert_equal
from max.gpu.host import DeviceContext
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import Outcome, FailureReason, PrimaryOutcome, Refusal
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.runtime.max_cpu import MAXCPUProvider, HasMAXTaskProvider
from effect.runtime.poll import PendingOperation, RunContext
from effect.scope.owner import ScopeFinalization
from effect.pool.native import NativePoolTasks, NativePoolTask
from effect.time.clock import MonotonicClock
from effect.time.schedule import HasClock


@fieldwise_init
struct Gate(Movable):
    var entered: Atomic[Int64]
    var open: Atomic[Int64]
    var interrupted: Atomic[Int64]
    var dropped: Atomic[Int64]
    var factories: Atomic[Int64]


@fieldwise_init
struct Services(HasClock, HasMAXTaskProvider, HasMemory):
    comptime ClockType = MonotonicClock
    comptime task_width = 2
    var storage: PreparedMemory
    var selected_clock: MonotonicClock
    var tasks: MAXCPUProvider[2]
    var gate: SharedSlot[Gate]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def clock(ref self) -> ref[self] MonotonicClock:
        return self.selected_clock

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.tasks


@fieldwise_init
struct Child(HasMemory):
    var storage: PreparedMemory
    var gate: SharedSlot[Gate]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def __deinit__(deinit self):
        _ = self.gate._unsafe_mut_pointer()[].dropped.fetch_add(1)


@fieldwise_init
struct Job(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var gate: Optional[SharedSlot[Gate]]
    var entered: Bool
    var failure: Optional[Self.E]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        if self.failure:
            return Outcome[Int, Self.E].failure(self.failure.take())
        var pointer = self.gate.value()._unsafe_mut_pointer()
        if not self.entered:
            _ = pointer[].entered.fetch_add(1)
            self.entered = True
        if context.interrupted():
            pointer[].interrupted.store(1)
        if pointer[].open.load() == 0:
            return None
        if context.interrupted():
            return Outcome[Int, Self.E].failure(Self.E.interrupted())
        return Outcome[Int, Self.E].success(42)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.interrupted()


def make_child(services: Services) raises MemoryError -> Child:
    var storage = services.storage.try_clone()
    var gate = services.gate.try_clone()
    _ = services.gate._unsafe_mut_pointer()[].factories.fetch_add(1)
    return Child(storage^, gate^)


def make_job(unused: NoneType, mut child: Child) -> Job:
    try:
        return Job(child.gate.try_clone(), False, None)
    except error:
        return Job(
            None,
            False,
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            ),
        )


def on_memory(error: MemoryError) -> Int:
    return error.code


def main() raises:
    var memory = PreparedMemory(64, 4096)
    var construction = PreparedMemory(12, 4096)
    var slot = memory.reserve[Gate]()
    var gate = (
        slot
        ^.initialize(
            Gate(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
            )
        ).share()
    )
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var root = NativePoolTasks[Services, Int].prepare(
        Services(
            memory.try_clone(),
            MonotonicClock(),
            MAXCPUProvider[2](contexts^, memory),
            gate.try_clone(),
        )
    )
    var alias = root.try_clone()
    var now = root.now()
    var later = alias.now()
    assert_true(not later < now)
    var context = RunContext()
    var first: NativePoolTask[Int, Int, Child, 2]
    var second: NativePoolTask[Int, Int, Child, 2]
    var recipe = Effect[Int, Int, Child].pending_reason[
        NoneType, Job, make_job, on_memory
    ](None, construction)
    var recipe2 = recipe.try_clone_recipe(construction)
    try:
        first = root.launch[Int, Child, make_child](recipe^, context)
    except:
        raise Error("first native pool child refused")
    try:
        second = alias.launch[Int, Child, make_child](recipe2^, context)
    except:
        gate._unsafe_mut_pointer()[].open.store(1)
        _ = root.shutdown()
        raise Error("second native pool child refused")
    var local = first.try_clone()
    local.request_interrupt()
    var observed_cancel = False
    try:
        var cancelled = local.poll(context)
        try:
            _ = cancelled.take().take()
        except error:
            observed_cancel = error.is_interrupted()
    except:
        observed_cancel = False
    var deadline = monotonic() + 5_000_000_000
    while (
        gate._unsafe_mut_pointer()[].entered.load() < 2
        and monotonic() < deadline
    ):
        sleep(0.000001)
    var both_entered = gate._unsafe_mut_pointer()[].entered.load() == 2
    var independent = gate._unsafe_mut_pointer()[].interrupted.load() == 0
    var third_recipe = Effect[Int, Int, Child].pending_reason[
        NoneType, Job, make_job, on_memory
    ](None, construction)
    var refused = False
    try:
        _ = root.launch[Int, Child, make_child](third_recipe^, context)
    except:
        refused = True
    var factories = gate._unsafe_mut_pointer()[].factories.load()
    var report = ScopeFinalization[Int](PrimaryOutcome[Int].succeeded())
    var pending_shutdown = not root.poll_shutdown(report, context)
    deadline = monotonic() + 5_000_000_000
    while (
        gate._unsafe_mut_pointer()[].interrupted.load() == 0
        and monotonic() < deadline
    ):
        sleep(0.000001)
    var interrupted = gate._unsafe_mut_pointer()[].interrupted.load() == 1
    var held = gate._unsafe_mut_pointer()[].dropped.load() == 0
    gate._unsafe_mut_pointer()[].open.store(1)
    var final = root.shutdown()
    assert_true(not final.has_failures())
    assert_true(observed_cancel)
    assert_true(both_entered)
    assert_true(independent)
    assert_true(refused)
    assert_equal(factories, 2)
    assert_true(pending_shutdown)
    assert_true(interrupted)
    assert_true(held)
    assert_equal(gate._unsafe_mut_pointer()[].dropped.load(), 2)
    assert_true(not report.has_failures())
    _ = first^
    _ = second^
    _ = local^
    _ = alias^
    _ = root^
    _ = gate^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)
    print(
        "pool native root owns two accepted children, observer cancellation is"
        " local, admission precedes child factory, and shutdown waits before"
        " retiring ChildR: PASS"
    )
