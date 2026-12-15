from effect.runtime.async_run import start_effect
from effect import drive_run
from effect.concurrent.latch import (
    Latch,
    HasLatch,
    PreparedLatch,
    await_latch,
    open_latch,
)
from effect.memory.storage import MemoryError, PreparedMemory
from effect.core.outcome import (
    Defect,
    FailurePolicy,
    Finalization,
    ProviderFailure,
    Refusal,
)
from effect.core.computation import HasMemory
from std.testing import assert_equal
from std.runtime._asyncrt import create_raising_task
from std.time import monotonic, sleep
from std.utils.lock import BlockingScopedLock


def refused(error: MemoryError) -> Int:
    return error.code


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return reason.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -3

    def defect(self, var reason: Defect) -> Int:
        return -2

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -4


@fieldwise_init
struct Env(HasLatch):
    var work: PreparedMemory
    var listeners: PreparedMemory
    var selected: PreparedLatch

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work

    def latch(ref self) -> ref[self] PreparedLatch:
        return self.selected

    def latch_listeners(ref self) -> ref[self] PreparedMemory:
        return self.listeners


def main() raises:
    verify_ordinary()
    verify_driver_wake()
    verify_opening()
    verify_listener_refusal()
    var construction = PreparedMemory(2, 1024)
    var flags = PreparedMemory(1, 512)
    var environment = Env(
        PreparedMemory(8, 1024), PreparedMemory(1, 512), PreparedLatch(flags)
    )
    var recipe = await_latch[Env, Int, refused](construction)
    var started = start_effect(Errors(), recipe^, environment^)
    var (driver, observer) = started^.take()
    assert_equal(driver.poll(), False)
    assert_equal(observer.is_ready(), False)
    driver.request_cancel()
    assert_equal(driver.poll(), True)

    var observed = observer.poll()
    var error_code = 0
    if case .some(var result) = observed^:
        try:
            _ = result^.take()
        except error:
            error_code = error
    assert_equal(error_code, -1)
    assert_equal(observer.publication_count(), 1)


def verify_driver_wake() raises:
    var memory = PreparedMemory(12, 1024)
    var construction = PreparedMemory(2, 512)
    var latch = PreparedLatch(memory)
    var environment = Env(
        memory.try_clone(), memory.try_clone(), latch.try_clone()
    )
    var recipe = await_latch[Env, Int, refused](construction)
    var driver, observer = start_effect(
        Errors(), recipe^, environment^, wake=True
    ).take()
    var event = driver._context.value().value()._wake.value().try_clone()
    var cell = event._owner._unsafe_mut_pointer()
    var task = create_raising_task(drive_run(driver))
    var registered = False
    var deadline = monotonic() + 5_000_000_000
    while not registered and monotonic() < deadline:
        with BlockingScopedLock(cell[].gate):
            registered = Bool(cell[].waiter)
        if not registered:
            sleep(0.000001)
    var opened = latch.open()
    _ = task^.wait()
    assert_equal(registered, True)
    assert_equal(opened, True)
    var result = observer.poll()
    _ = result.take().take()
    _ = observer^
    _ = event^
    _ = latch^
    assert_equal(memory.usage().active, 0)


def verify_opening() raises:
    var construction = PreparedMemory(2, 512)
    var flags = PreparedMemory(1, 512)
    var recipe = open_latch[Env, Int, refused](construction)
    var latch = PreparedLatch(flags)
    assert_equal(latch.is_open(), False)
    var insufficient = Env(
        PreparedMemory(0, 512), PreparedMemory(1, 512), latch.try_clone()
    )
    var error_code = 0
    try:
        _ = recipe.run(insufficient, Errors()).take()
    except error:
        error_code = error
    assert_equal(error_code, MemoryError.NoSlot)
    assert_equal(latch.is_open(), False)
    var ready = Env(
        PreparedMemory(1, 512), PreparedMemory(1, 512), latch.try_clone()
    )
    var first: Bool
    var repeated: Bool
    try:
        first = recipe.run(ready, Errors()).take()
        repeated = recipe.run(ready, Errors()).take()
    except error:
        raise Error("opening a funded latch failed")
    assert_equal(first, True)
    assert_equal(repeated, False)
    assert_equal(latch.is_open(), True)


@fieldwise_init
struct BasicEnv(HasMemory):
    var work: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work


def verify_ordinary() raises:
    var construction = PreparedMemory(12, 1024)
    var memory = PreparedMemory(32, 1024)
    var env = BasicEnv(memory.try_clone())
    var make = Latch.make[Int, BasicEnv, refused](construction)
    var first: Latch
    var second: Latch
    try:
        first = make.run(env, Errors()).take()
        second = make.run(env, Errors()).take()
    except:
        raise Error("funded ordinary latch creation refused")
    var opening = first.open[Int, BasicEnv, refused](construction)
    var waiting = first.await_open[Int, BasicEnv, refused](construction)
    var driver, observer = start_effect(
        Errors(), waiting^, BasicEnv(memory.try_clone())
    ).take()
    assert_equal(driver.poll(), False)
    try:
        assert_equal(opening.run(env, Errors()).take(), True)
        assert_equal(opening.run(env, Errors()).take(), False)
    except:
        raise Error("funded ordinary opening refused")
    assert_equal(first.is_open(), True)
    assert_equal(second.is_open(), False)
    assert_equal(driver.poll(), True)
    var delivered = observer.poll()
    try:
        _ = delivered.take().take()
    except:
        raise Error("ordinary latch did not deliver opening")
    _ = observer^
    _ = driver^
    var cancelled = second.await_open[Int, BasicEnv, refused](construction)
    var cancel_driver, cancel_observer = start_effect(
        Errors(), cancelled^, BasicEnv(memory.try_clone())
    ).take()
    assert_equal(cancel_driver.poll(), False)
    cancel_driver.request_cancel()
    assert_equal(cancel_driver.poll(), True)
    var cancellation = 0
    var cancelled_result = cancel_observer.poll()
    try:
        _ = cancelled_result.take().take()
    except error:
        cancellation = error
    assert_equal(cancellation, -1)
    assert_equal(second.is_open(), False)
    _ = cancel_observer^
    _ = cancel_driver^
    _ = opening^
    _ = first^
    _ = second^
    _ = make^
    assert_equal(memory.usage().active, 0)


def verify_listener_refusal() raises:
    var construction = PreparedMemory(2, 512)
    var flags = PreparedMemory(1, 512)
    var environment = Env(
        PreparedMemory(8, 1024), PreparedMemory(0, 512), PreparedLatch(flags)
    )
    var recipe = await_latch[Env, Int, refused](construction)
    var error_code = 0
    try:
        _ = recipe.run(environment, Errors()).take()
    except error:
        error_code = error
    assert_equal(error_code, MemoryError.NoSlot)
