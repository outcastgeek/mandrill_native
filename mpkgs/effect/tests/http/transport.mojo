"""Cold transport admission, owned once factories, pinned provider lifetime and native await."""
from std.atomic import Atomic
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_true, assert_false
from effect.http.transport import (
    PreparedTransportFuture,
    TransportFuture,
    TransportFactory,
)
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.async_run import owned_run, drive_run, RunObserver
from effect.core.outcome import Outcome


struct Counters(Movable):
    var calls: Atomic[Int64]
    var inputs: Atomic[Int64]
    var captures: Atomic[Int64]
    var interrupts: Atomic[Int64]
    var settlements: Atomic[Int64]
    var pin_violations: Atomic[Int64]

    def __init__(out self):
        self.calls = Atomic[Int64](0)
        self.inputs = Atomic[Int64](0)
        self.captures = Atomic[Int64](0)
        self.interrupts = Atomic[Int64](0)
        self.settlements = Atomic[Int64](0)
        self.pin_violations = Atomic[Int64](0)


@fieldwise_init
struct Input(Movable):
    var counters: SharedSlot[Counters]

    def __deinit__(deinit self):
        _ = self.counters._unsafe_mut_pointer()[].inputs.fetch_add(1)


@fieldwise_init
struct Capture(Movable):
    var counters: SharedSlot[Counters]

    def __deinit__(deinit self):
        _ = self.counters._unsafe_mut_pointer()[].captures.fetch_add(1)


@fieldwise_init
struct Op(PendingOperation):
    comptime A = Int
    comptime E = Int
    var input: Input
    var capture: Optional[Capture]
    var polls: Int
    var address: Int
    var interrupted: Bool
    var settled: Bool

    def check_address(mut self):
        var current = Int(Pointer(to=self))
        if self.address == 0:
            self.address = current
        if self.address != current:
            _ = self.input.counters._unsafe_mut_pointer()[].pin_violations.fetch_add(
                1
            )

    def poll(mut self, mut context: RunContext) -> Optional[Outcome[Int, Int]]:
        self.check_address()
        self.polls += 1
        if self.interrupted:
            return Outcome[Int, Int].failure(91)
        if self.polls == 1:
            return None
        return Outcome[Int, Int].success(42)

    def request_interrupt(mut self):
        if not self.interrupted:
            self.interrupted = True
            _ = self.input.counters._unsafe_mut_pointer()[].interrupts.fetch_add(
                1
            )

    def cancelled(self) -> Int:
        return 91

    def driver_lost(self) -> Int:
        return 92

    def settle_driver_loss(mut self) -> Int:
        self.check_address()
        if not self.settled:
            self.settled = True
            _ = self.input.counters._unsafe_mut_pointer()[].settlements.fetch_add(
                1
            )
        return 92

    def __deinit__(deinit self):
        if self.address and self.address != Int(Pointer(to=self)):
            _ = self.input.counters._unsafe_mut_pointer()[].pin_violations.fetch_add(
                1
            )


def factory(var input: Input) -> Op:
    _ = input.counters._unsafe_mut_pointer()[].calls.fetch_add(1)
    return Op(input^, None, 0, 0, False, False)


@fieldwise_init
struct OwnedFactory(TransportFactory):
    comptime Input = Input
    comptime Operation = Op
    var capture: Capture

    def create(deinit self, var input: Input) -> Op:
        _ = input.counters._unsafe_mut_pointer()[].calls.fetch_add(1)
        return Op(input^, self.capture^, 0, 0, False, False)


def cancelled() -> Int:
    return 91


def lost() -> Int:
    return 92


comptime Reserved = PreparedTransportFuture[Input, Op, factory, cancelled, lost]
comptime Thin = TransportFuture[Input, Op, factory, cancelled, lost]
comptime Owned = TransportFuture[Input, Op, None, cancelled, lost, OwnedFactory]


def relocated[T: Movable](var value: T) -> T:
    return value^


def counters(memory: PreparedMemory) raises MemoryError -> SharedSlot[Counters]:
    return memory.reserve[Counters]().initialize(Counters()).share()


def thin_admission_and_pin() raises:
    var memory = PreparedMemory(1, 2048)
    var metadata = PreparedMemory(1, 1024)
    var stats = counters(metadata)
    var reserved = Reserved.reserve(memory)
    assert_equal(stats.value().calls.load(), 0)
    var future = reserved^.bind(Input(stats.try_clone()))
    assert_equal(stats.value().calls.load(), 0)
    var refused = False
    try:
        _ = Reserved.reserve(memory)
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    var context = RunContext()
    assert_false(Bool(future.poll(context)))
    var moved = relocated(future^)
    var ready = moved.poll(context)
    assert_equal(ready.take().take(), 42)
    assert_false(Bool(moved.poll(context)))
    assert_equal(stats.value().calls.load(), 1)
    _ = moved^
    assert_equal(stats.value().inputs.load(), 1)
    assert_equal(stats.value().pin_violations.load(), 0)
    assert_equal(memory.usage().active, 0)
    var convenient = Thin.prepare(memory, Input(stats.try_clone()))
    _ = convenient^
    assert_equal(stats.value().calls.load(), 1)
    assert_equal(stats.value().inputs.load(), 2)


def owned_once_admission_drop_and_loss() raises:
    var memory = PreparedMemory(1, 2048)
    var metadata = PreparedMemory(1, 1024)
    var stats = counters(metadata)
    var prepared = Reserved.reserve_with_factory(
        memory, OwnedFactory(Capture(stats.try_clone()))
    )
    var refused = False
    try:
        _ = Reserved.reserve_with_factory(
            memory, OwnedFactory(Capture(stats.try_clone()))
        )
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    assert_equal(stats.value().calls.load(), 0)
    assert_equal(stats.value().captures.load(), 1)
    var future = prepared^.bind(Input(stats.try_clone()))
    assert_equal(stats.value().calls.load(), 0)
    var context = RunContext()
    assert_false(Bool(future.poll(context)))
    var moved = relocated(future^)
    assert_equal(moved.settle_driver_loss(), 92)
    assert_false(Bool(moved.poll(context)))
    assert_equal(stats.value().settlements.load(), 1)
    _ = moved^
    assert_equal(stats.value().calls.load(), 1)
    assert_equal(stats.value().captures.load(), 2)
    assert_equal(stats.value().inputs.load(), 1)
    assert_equal(stats.value().pin_violations.load(), 0)
    assert_equal(memory.usage().active, 0)
    var cold = Owned.prepare(
        memory,
        Input(stats.try_clone()),
        OwnedFactory(Capture(stats.try_clone())),
    )
    assert_equal(cold.settle_driver_loss(), 92)
    assert_false(Bool(cold.poll(context)))
    _ = cold^
    assert_equal(stats.value().calls.load(), 1)
    assert_equal(stats.value().settlements.load(), 1)
    assert_equal(stats.value().captures.load(), 3)
    assert_equal(stats.value().inputs.load(), 2)
    var abandoned = Reserved.reserve_with_factory(
        memory, OwnedFactory(Capture(stats.try_clone()))
    )
    _ = abandoned^
    assert_equal(stats.value().captures.load(), 4)
    assert_equal(stats.value().pin_violations.load(), 0)
    assert_equal(memory.usage().active, 0)
    var unpolled = Thin.prepare_with_factory(
        memory,
        Input(stats.try_clone()),
        OwnedFactory(Capture(stats.try_clone())),
    )
    _ = unpolled^
    assert_equal(stats.value().calls.load(), 1)
    assert_equal(stats.value().captures.load(), 5)
    assert_equal(stats.value().inputs.load(), 3)


def interrupt_before_first_poll() raises:
    var memory = PreparedMemory(1, 2048)
    var metadata = PreparedMemory(1, 1024)
    var stats = counters(metadata)
    var future = Owned.prepare(
        memory,
        Input(stats.try_clone()),
        OwnedFactory(Capture(stats.try_clone())),
    )
    future.request_interrupt()
    future.request_interrupt()
    assert_equal(stats.value().calls.load(), 0)
    assert_equal(stats.value().interrupts.load(), 0)
    var context = RunContext()
    var ready = future.poll(context)
    var interrupted = False
    try:
        _ = ready.take().take()
    except error:
        interrupted = error == 91
    assert_true(interrupted)
    assert_equal(stats.value().calls.load(), 1)
    assert_equal(stats.value().interrupts.load(), 1)
    _ = future^
    assert_equal(stats.value().inputs.load(), 1)
    assert_equal(stats.value().captures.load(), 1)


__async def observe(mut observer: RunObserver[Int, Int]) raises -> Int:
    var ready = observer.__await__()
    try:
        return ready.take().take()
    except:
        raise Error("transport observation failed")


def native_await() raises:
    var memory = PreparedMemory(1, 2048)
    var metadata = PreparedMemory(1, 1024)
    var runs = PreparedMemory(8, 4096)
    var stats = counters(metadata)
    var future = Owned.prepare(
        memory,
        Input(stats.try_clone()),
        OwnedFactory(Capture(stats.try_clone())),
    )
    var driver, observer = owned_run(runs, future^)
    assert_equal(stats.value().calls.load(), 0)
    var work = create_raising_task(drive_run(driver))
    var waiting = create_raising_task(observe(observer))
    var failed = False
    try:
        work^.wait()
    except:
        failed = True
    var observed = waiting^.wait()
    assert_false(failed)
    assert_equal(observed, 42)
    assert_equal(stats.value().calls.load(), 1)
    _ = driver^
    _ = observer^
    assert_equal(stats.value().inputs.load(), 1)
    assert_equal(stats.value().captures.load(), 1)
    assert_equal(stats.value().pin_violations.load(), 0)
    assert_equal(memory.usage().active, 0)
    assert_equal(runs.usage().active, 0)


@fieldwise_init
struct ZeroFactory(TransportFactory):
    comptime Input = NoneType
    comptime Operation = Op
    var input: Input
    var capture: Capture

    def create(deinit self, var unit: NoneType) -> Op:
        _ = self.input.counters._unsafe_mut_pointer()[].calls.fetch_add(1)
        return Op(self.input^, self.capture^, 0, 0, False, False)


@fieldwise_init
struct Immediate(PendingOperation):
    comptime A = Int
    comptime E = Int

    def poll(mut self, mut context: RunContext) -> Optional[Outcome[Int, Int]]:
        return Outcome[Int, Int].success(43)

    def cancelled(self) -> Int:
        return 91

    def driver_lost(self) -> Int:
        return 92


def immediate(var unit: NoneType) -> Immediate:
    return Immediate()


def no_input_factories() raises:
    var memory = PreparedMemory(1, 2048)
    var metadata = PreparedMemory(1, 1024)
    var stats = counters(metadata)
    comptime Empty = TransportFuture[
        NoneType, Op, None, cancelled, lost, ZeroFactory
    ]
    var future = Empty.prepare_with_factory(
        memory,
        ZeroFactory(Input(stats.try_clone()), Capture(stats.try_clone())),
    )
    assert_equal(stats.value().calls.load(), 0)
    var context = RunContext()
    assert_false(Bool(future.poll(context)))
    var ready = future.poll(context)
    assert_equal(ready.take().take(), 42)
    _ = future^
    assert_equal(stats.value().calls.load(), 1)
    assert_equal(stats.value().inputs.load(), 1)
    assert_equal(stats.value().captures.load(), 1)
    assert_equal(stats.value().pin_violations.load(), 0)
    comptime Direct = TransportFuture[
        NoneType, Immediate, immediate, cancelled, lost
    ]
    var direct = Direct.prepare(memory)
    var completed = direct.poll(context)
    assert_equal(completed.take().take(), 43)
    _ = direct^
    assert_equal(memory.usage().active, 0)


def main() raises:
    thin_admission_and_pin()
    owned_once_admission_drop_and_loss()
    interrupt_before_first_poll()
    native_await()
    no_input_factories()
    print(
        "transport cold admission, pinned once-factory ownership and native"
        " await: PASS"
    )
