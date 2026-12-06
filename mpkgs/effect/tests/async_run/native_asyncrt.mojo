"""Actual bundled AsyncRT consumes a native await of an admitted Effect run.

This runtime is the pinned stdlib's own test path; no compatibility shim is
involved. Its compiler frames and AsyncRT bookkeeping remain outside R.
"""
from std.atomic import Atomic
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from std.time import sleep
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    Effect,
    HasMemory,
    PreparedMemory,
    Outcome,
    start_effect,
    observe_run,
)
from effect.runtime.poll import RunContext, PendingOperation
from effect.runtime.async_run import unsafe_start_native_drive
from effect.memory.storage import BufferLease, MemoryError, SharedSlot
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)


@fieldwise_init
struct Gate(Movable, UnsafeAuditedCapture):
    @staticmethod
    def audit_capture():
        # Reviewed concrete inline Atomic[Int64] counters, with no pointees or
        # borrowed application payload. std Atomic reflection is opaque here.
        pass

    var open: Atomic[Int64]
    var factories: Atomic[Int64]
    var polls: Atomic[Int64]


@fieldwise_init
struct Environment(HasMemory):
    var backing: PreparedMemory
    var gate: SharedSlot[Gate]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


struct Policy(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return -100 - reason.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -200 - reason.code

    def defect(self, var reason: Defect) -> Int:
        return -300 - reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -400


@fieldwise_init
struct PendingValue(PendingOperation, UnsafeAuditedCapture):
    @staticmethod
    def audit_capture():
        # The optional arm owns a counted physical Gate slot or is empty. Its
        # factory installs only try_clone() output; no origin is erased here.
        require_owned_capture[Gate]()

    comptime A = Int
    comptime E = Int
    var gate: Optional[SharedSlot[Gate]]
    var refusal: Int

    def poll(mut self, mut context: RunContext) -> Optional[Outcome[Int, Int]]:
        guard case .some(held) = self.gate else:
            return Outcome[Int, Int].failure(self.refusal)
        var gate = held._unsafe_mut_pointer()
        _ = gate[].polls.fetch_add(1)
        if gate[].open.load() == 0:
            return None
        return Outcome[Int, Int].success(42)

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


def factory(capture: Int, mut env: Environment) -> PendingValue:
    _ = env.gate._unsafe_mut_pointer()[].factories.fetch_add(1)
    try:
        return PendingValue(env.gate.try_clone(), 0)
    except error:
        return PendingValue(None, on_memory(error))


def on_memory(error: MemoryError) -> Int:
    return -100 - error.code


def exercise(memory: PreparedMemory, cancelled: Bool) raises:
    var slot = memory.reserve[Gate]()
    var gate = (
        slot
        ^.initialize(
            Gate(Atomic(Int64(0)), Atomic(Int64(0)), Atomic(Int64(0)))
        ).share()
    )
    var construction = PreparedMemory(8, 1024)
    var recipe = Effect[Int, Int, Environment].pending[
        Int, PendingValue, factory, on_memory
    ](0, construction)
    var env = Environment(memory.try_clone(), gate.try_clone())
    var admitted = start_effect(Policy(), recipe^, env^)
    var (driver, observer) = admitted^.take()
    assert_false(driver.poll())
    assert_equal(gate._unsafe_mut_pointer()[].factories.load(), 1)
    var task = create_raising_task(observe_run(observer))
    # Test instrumentation waits for the library's own admitted registration.
    # Scheduling and coroutine ownership are entirely the upstream Task API.
    var cell = observer._completion._unsafe_mut_pointer()
    var registered = False
    while not registered:
        cell[].acquire()
        registered = Bool(cell[].waiter)
        cell[].release()
        if not registered:
            sleep(0.0001)
    var held_pending = True
    if cancelled:
        driver.request_cancel()
        held_pending = not driver.poll()
    gate._unsafe_mut_pointer()[].open.store(1)
    var completed = driver.poll()
    var result = task^.wait()
    # Consuming the linear upstream task waits and destroys only completed
    # native state; every assertion follows that required ownership handoff.
    assert_true(completed)
    assert_true(held_pending)
    var observed = -999
    if case .some(var outcome) = result^:
        try:
            observed = outcome^.take()
        except error:
            observed = error
    assert_equal(observed, -1 if cancelled else 42)
    assert_equal(observer.publication_count(), 1)
    assert_equal(
        Int(gate._unsafe_mut_pointer()[].polls.load()), 3 if cancelled else 2
    )


def verify_native_driver_admission() raises:
    var memory = PreparedMemory(6, 2048)
    var gate = (
        memory.reserve[Gate]()
        .initialize(Gate(Atomic(Int64(0)), Atomic(Int64(0)), Atomic(Int64(0))))
        .share()
    )
    var construction = PreparedMemory(2, 1024)
    var recipe = Effect[Int, Int, Environment].pending[
        Int, PendingValue, factory, on_memory
    ](0, construction)
    var env = Environment(memory.try_clone(), gate.try_clone())
    var driver, observer = start_effect(Policy(), recipe^, env^).take()
    var installs = 0
    var finished = 0

    def install(
        var frame: BufferLease,
        var error_slot: BufferLease,
        var chain: Optional[BufferLease],
    ) {mut installs}:
        installs += 1

    def finish() {mut finished}:
        finished += 1

    var before = memory.usage().active
    var code = 0
    try:
        var task = unsafe_start_native_drive(
            driver,
            memory,
            64,
            8,
            install,
            finish,
            chain_memory=memory,
            chain_size=64,
            chain_alignment=8,
        )
        gate._unsafe_mut_pointer()[].open.store(1)
        try:
            _ = task^.wait()
        except:
            pass
    except error:
        code = error.code
    assert_equal(code, MemoryError.NoSlot)
    assert_equal(installs, 0)
    assert_equal(finished, 0)
    assert_equal(memory.usage().active, before)
    assert_equal(gate.value().factories.load(), 0)
    gate._unsafe_mut_pointer()[].open.store(1)
    assert_true(driver.poll())
    var result = observer.poll()
    assert_equal(result.take().take(), 42)


def main() raises:
    var memory = PreparedMemory(16, 2048)
    exercise(memory, False)
    exercise(memory, True)
    assert_equal(memory.usage().active, 0)
    verify_native_driver_admission()
    print(
        "linear upstream AsyncRT -> Effect.pending -> suspend/cancel/settle;"
        " physical records retired: PASS"
    )
