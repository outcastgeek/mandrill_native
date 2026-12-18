from effect.runtime.async_run import (
    PendingOperation,
    RunContext,
    RunObserver,
    RunDriver,
    owned_run,
    unsafe_owned_run,
)
from effect.memory.storage import PreparedMemory, SlotLease, MemoryError
from effect.core.outcome import Outcome
from std.builtin._coroutine import AnyCoroutine, _suspend_async
from std.testing import assert_equal, assert_true, assert_false, TestSuite
from std.runtime._asyncrt import create_raising_task
from std.time import monotonic, sleep


@fieldwise_init
struct GateState(Movable):
    var open: Int
    var starts: Int
    var address: Int
    var changed: Bool


@fieldwise_init
struct GateOperation(PendingOperation):
    comptime A = Int
    comptime E = Int
    var gate: Pointer[GateState, MutUnsafeUntrackedOrigin]
    var state: Int

    def poll(mut self, mut context: RunContext) -> Optional[Outcome[Int, Int]]:
        var address = Int(Pointer(to=self))
        if self.state == 0:
            self.gate[].starts += 1
            self.gate[].address = address
            self.state = 1
        elif self.gate[].address != address:
            self.gate[].changed = True
        if self.gate[].open == 0:
            return None
        if context.interrupted():
            return Outcome[Int, Int].failure(-1)
        return Outcome[Int, Int].success(42)

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


def test_pending_and_once() raises:
    var memory = PreparedMemory(4, 1024)
    var reserved = memory.reserve[GateState]()
    var gate_owner = reserved^.initialize(GateState(0, 0, 0, False))
    var gate = Pointer[GateState, MutUnsafeUntrackedOrigin](
        unsafe_from_address=gate_owner.address()
    )
    var (driver, observer) = unsafe_owned_run(memory, GateOperation(gate, 0))
    assert_false(driver.poll())
    assert_equal(gate[].starts, 1)
    assert_false(observer.is_ready())
    gate[].open = 1
    assert_true(driver.poll())
    assert_true(driver.poll())
    assert_equal(observer.publication_count(), 1)
    assert_false(gate[].changed)
    var result = observer.poll()
    if case .some(var value) = result^:
        assert_equal(value^.take(), 42)
    else:
        raise Error("missing completion")
    assert_false(observer.poll())
    _ = gate_owner


def expect_error(var result: Optional[Outcome[Int, Int]], expected: Int) raises:
    if case .some(var value) = result^:
        var failed = False
        try:
            _ = value^.take()
        except error:
            assert_equal(error, expected)
            failed = True
        assert_true(failed)
    else:
        raise Error("missing outcome")


def discard_observer(var observer: RunObserver[Int, Int]):
    pass


def test_cancel_before_start() raises:
    var memory = PreparedMemory(7, 1024)
    var reserved = memory.reserve[GateState]()
    var owner = reserved^.initialize(GateState(0, 0, 0, False))
    var gate = Pointer[GateState, MutUnsafeUntrackedOrigin](
        unsafe_from_address=owner.address()
    )
    var (driver, observer) = unsafe_owned_run(memory, GateOperation(gate, 0))
    driver.request_cancel()
    driver.enable_wakes(memory)
    var cancellation = driver.cancellation_handle()
    assert_false(cancellation.request())
    assert_true(driver.poll())
    assert_equal(gate[].starts, 0)
    expect_error(observer.poll(), -1)
    _ = owner


def test_cancel_suspended_cleanup() raises:
    var memory = PreparedMemory(4, 1024)
    var reserved = memory.reserve[GateState]()
    var owner = reserved^.initialize(GateState(0, 0, 0, False))
    var gate = Pointer[GateState, MutUnsafeUntrackedOrigin](
        unsafe_from_address=owner.address()
    )
    var (driver, observer) = unsafe_owned_run(memory, GateOperation(gate, 0))
    assert_false(driver.poll())
    driver.request_cancel()
    assert_false(driver.poll())
    assert_false(observer.is_ready())
    gate[].open = 1
    assert_true(driver.poll())
    expect_error(observer.poll(), -1)
    assert_equal(gate[].starts, 1)
    _ = owner


def test_observer_loss() raises:
    var memory = PreparedMemory(4, 1024)
    var reserved = memory.reserve[GateState]()
    var owner = reserved^.initialize(GateState(0, 0, 0, False))
    var gate = Pointer[GateState, MutUnsafeUntrackedOrigin](
        unsafe_from_address=owner.address()
    )
    var (driver, observer) = unsafe_owned_run(memory, GateOperation(gate, 0))
    assert_false(driver.poll())
    discard_observer(observer^)
    gate[].open = 1
    assert_true(driver.poll())
    assert_equal(gate[].starts, 1)
    _ = owner


def test_driver_loss() raises:
    var memory = PreparedMemory(4, 1024)
    var reserved = memory.reserve[GateState]()
    var owner = reserved^.initialize(GateState(0, 0, 0, False))
    var gate = Pointer[GateState, MutUnsafeUntrackedOrigin](
        unsafe_from_address=owner.address()
    )
    var observation: Optional[RunObserver[Int, Int]] = None
    with_driver_loss(memory, gate, observation)
    if case .some(ref observer) = observation:
        expect_error(observer.poll(), -2)
        assert_equal(observer.publication_count(), 1)
    else:
        raise Error("missing observer")
    _ = owner


def with_driver_loss(
    memory: PreparedMemory,
    gate: Pointer[GateState, MutUnsafeUntrackedOrigin],
    mut observation: Optional[RunObserver[Int, Int]],
) raises:
    var (driver, observer) = unsafe_owned_run(memory, GateOperation(gate, 0))
    assert_false(driver.poll())
    observation = observer^


__async def await_result(
    mut observer: RunObserver[Int, Int], mut observed: Int
) raises -> NoneType:
    var result = __await observer
    if case .some(var value) = result^:
        try:
            observed = value^.take()
        except error:
            observed = error
    return None


def wait_registered[
    A: Movable & Deinitable, E: Movable & Deinitable
](observer: RunObserver[A, E]) -> Bool:
    var deadline = monotonic() + 5_000_000_000
    while not observer.is_waiting() and monotonic() < deadline:
        sleep(0.000001)
    return observer.is_waiting()


def test_native_await() raises:
    var memory = PreparedMemory(4, 1024)
    var reserved = memory.reserve[GateState]()
    var owner = reserved^.initialize(GateState(0, 0, 0, False))
    var gate = Pointer[GateState, MutUnsafeUntrackedOrigin](
        unsafe_from_address=owner.address()
    )
    var (driver, observer) = unsafe_owned_run(memory, GateOperation(gate, 0))
    assert_false(driver.poll())
    var observed = 0
    var task = create_raising_task(await_result(observer, observed))
    var registered = wait_registered(observer)
    var suspended_value = observed
    gate[].open = 1
    var settled = driver.poll()
    _ = task^.wait()
    assert_true(registered)
    assert_equal(suspended_value, 0)
    assert_true(settled)
    assert_equal(observed, 42)
    _ = owner


def test_completion_before_await() raises:
    var memory = PreparedMemory(4, 1024)
    var reserved = memory.reserve[GateState]()
    var owner = reserved^.initialize(GateState(1, 0, 0, False))
    var gate = Pointer[GateState, MutUnsafeUntrackedOrigin](
        unsafe_from_address=owner.address()
    )
    var (driver, observer) = unsafe_owned_run(memory, GateOperation(gate, 0))
    assert_true(driver.poll())
    var observed = 0
    var task = create_raising_task(await_result(observer, observed))
    _ = task^.wait()
    assert_equal(observed, 42)
    _ = owner


@fieldwise_init
struct LeaseOperation(PendingOperation):
    comptime A = SlotLease[Int]
    comptime E = Int
    var result: Optional[SlotLease[Int]]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[SlotLease[Int], Int]]:
        var result = self.result^
        self.result = None
        if case .some(var lease) = result^:
            return Outcome[SlotLease[Int], Int].success(lease^)
        return Outcome[SlotLease[Int], Int].failure(-3)

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


def consume_lease(var lease: SlotLease[Int]):
    pass


def test_move_only_delivery() raises:
    var memory = PreparedMemory(4, 1024)
    var reservation = memory.reserve[Int]()
    var lease = reservation^.initialize(77)
    var (driver, observer) = owned_run(memory, LeaseOperation(lease^))
    assert_equal(memory.usage().active, 4)
    assert_true(driver.poll())
    assert_equal(memory.usage().active, 2)
    var result = observer.poll()
    _ = observer^
    assert_equal(memory.usage().active, 1)
    if case .some(var value) = result^:
        var receipt = value^.take()
        assert_equal(receipt.value(), 77)
        consume_lease(receipt^)
    else:
        raise Error("missing receipt")
    assert_equal(memory.usage().active, 0)
    driver.request_cancel()
    assert_true(driver.poll())


def test_admission_refusal() raises:
    var memory = PreparedMemory(2, 1024)
    var reserved = memory.reserve[GateState]()
    var owner = reserved^.initialize(GateState(1, 0, 0, False))
    var gate = Pointer[GateState, MutUnsafeUntrackedOrigin](
        unsafe_from_address=owner.address()
    )
    var refused = False
    try:
        _ = unsafe_owned_run(memory, GateOperation(gate, 0))
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        refused = True
    assert_true(refused)
    assert_equal(gate[].starts, 0)
    assert_equal(memory.usage().active, 1)
    _ = owner


__async def registration_race(
    mut driver: RunDriver[GateOperation],
    mut observer: RunObserver[Int, Int],
    mut observed: Int,
) raises -> NoneType:
    var cell = observer._completion._unsafe_mut_pointer()

    @inline(.always)
    def register(handle: AnyCoroutine) {mut driver, cell}:
        # Publication is forced after entering suspend but before registration.
        _ = driver.poll()
        cell[].register(handle)

    _suspend_async(register)
    var result = observer.poll()
    if case .some(var value) = result^:
        try:
            observed = value^.take()
        except error:
            observed = error
    return None


def test_registration_publication_race() raises:
    var memory = PreparedMemory(4, 1024)
    var reserved = memory.reserve[GateState]()
    var owner = reserved^.initialize(GateState(1, 0, 0, False))
    var gate = Pointer[GateState, MutUnsafeUntrackedOrigin](
        unsafe_from_address=owner.address()
    )
    var (driver, observer) = unsafe_owned_run(memory, GateOperation(gate, 0))
    var observed = 0
    var task = create_raising_task(
        registration_race(driver, observer, observed)
    )
    _ = task^.wait()
    assert_equal(observed, 42)
    assert_equal(observer.publication_count(), 1)
    _ = owner


def resume_moved_driver(var driver: RunDriver[GateOperation]) -> Bool:
    return driver.poll()


def test_pending_frame_stable_across_driver_move() raises:
    var memory = PreparedMemory(4, 1024)
    var reserved = memory.reserve[GateState]()
    var owner = reserved^.initialize(GateState(0, 0, 0, False))
    var gate = Pointer[GateState, MutUnsafeUntrackedOrigin](
        unsafe_from_address=owner.address()
    )
    var (driver, observer) = unsafe_owned_run(memory, GateOperation(gate, 0))
    assert_false(driver.poll())
    gate[].open = 1
    assert_true(resume_moved_driver(driver^))
    assert_false(gate[].changed)
    assert_true(observer.is_ready())
    _ = owner


@fieldwise_init
struct PendingLease(PendingOperation):
    comptime A = SlotLease[Int]
    comptime E = Int
    var gate: Pointer[GateState, MutUnsafeUntrackedOrigin]
    var payload: Optional[SlotLease[Int]]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[SlotLease[Int], Int]]:
        if self.gate[].open == 0:
            return None
        var payload = self.payload^
        self.payload = None
        if case .some(var receipt) = payload^:
            return Outcome[SlotLease[Int], Int].success(receipt^)
        return Outcome[SlotLease[Int], Int].failure(-3)

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


__async def await_receipt(
    mut observer: RunObserver[SlotLease[Int], Int],
    mut delivered: Optional[SlotLease[Int]],
) raises -> NoneType:
    var result = __await observer
    if case .some(var outcome) = result^:
        try:
            delivered = outcome^.take()
        except error:
            _ = error
    return None


def test_move_only_native_await() raises:
    var memory = PreparedMemory(5, 1024)
    var gate_slot = memory.reserve[GateState]()
    var gate_owner = gate_slot^.initialize(GateState(0, 0, 0, False))
    var gate = Pointer[GateState, MutUnsafeUntrackedOrigin](
        unsafe_from_address=gate_owner.address()
    )
    var output_slot = memory.reserve[Int]()
    var output = output_slot^.initialize(77)
    var (driver, observer) = unsafe_owned_run(
        memory, PendingLease(gate, output^)
    )
    assert_false(driver.poll())
    var delivered: Optional[SlotLease[Int]] = None
    var task = create_raising_task(await_receipt(observer, delivered))
    var registered = wait_registered(observer)
    var was_pending = not Bool(delivered)
    gate[].open = 1
    var completed = driver.poll()
    _ = task^.wait()
    assert_true(registered)
    assert_true(was_pending)
    assert_true(completed)
    assert_true(Bool(delivered))
    var receipt = delivered.take()
    assert_equal(receipt.value(), 77)
    consume_lease(receipt^)
    assert_equal(memory.usage().active, 1)
    _ = gate_owner


def discard_pending_driver(var driver: RunDriver[GateOperation]):
    pass


def test_driver_loss_wakes_native_awaiter() raises:
    var memory = PreparedMemory(4, 1024)
    var gate_slot = memory.reserve[GateState]()
    var gate_owner = gate_slot^.initialize(GateState(0, 0, 0, False))
    var gate = Pointer[GateState, MutUnsafeUntrackedOrigin](
        unsafe_from_address=gate_owner.address()
    )
    var (driver, observer) = unsafe_owned_run(memory, GateOperation(gate, 0))
    assert_false(driver.poll())
    var observed = 0
    var task = create_raising_task(await_result(observer, observed))
    var registered = wait_registered(observer)
    var suspended_value = observed
    discard_pending_driver(driver^)
    _ = task^.wait()
    assert_true(registered)
    assert_equal(suspended_value, 0)
    assert_equal(observed, -2)
    _ = gate_owner


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
