"""Lazy external cancellation keeps independently published host handles usable."""
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import (
    FailurePolicy,
    Defect,
    Refusal,
    ProviderFailure,
    Finalization,
)
from effect.runtime.async_run import (
    RunCancellation,
    HasCancellation,
    start_effect_cancellable,
    drive_run,
)
from effect.concurrent.latch import Latch
from effect.runtime.wake import _RunWake
from effect.memory.storage import MemoryError, PreparedMemory, SharedSlot
from std.atomic import Atomic
from std.runtime._asyncrt import create_raising_task, RaisingTask
from std.time import monotonic, sleep
from std.utils.lock import BlockingScopedLock
from std.testing import assert_equal, assert_true


def refused(error: MemoryError) -> Int:
    return error.code


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var error: Refusal) -> Int:
        return error.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, error: ProviderFailure) -> Int:
        return -2

    def defect(self, var error: Defect) -> Int:
        return -3

    def finalization(self, var error: Finalization[Int]) -> Int:
        return -4


@fieldwise_init
struct Env(HasCancellation, HasMemory):
    var work: PreparedMemory
    var source: RunCancellation
    var calls: SharedSlot[Atomic[Int64]]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work

    def cancellation(ref self) -> ref[self] RunCancellation:
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(Int64(1))
        _ = self.calls
        return self.source


def parked(handle: _RunWake) -> Bool:
    var cell = handle._owner._unsafe_mut_pointer()
    var waiting = False
    var deadline = monotonic() + 5_000_000_000
    while not waiting and monotonic() < deadline:
        with BlockingScopedLock(cell[].gate):
            waiting = Bool(cell[].waiter)
        if not waiting:
            sleep(0.000001)
    _ = handle
    return waiting


def join(var task: RaisingTask[NoneType, ...]) -> Bool:
    try:
        _ = task^.wait()
        return True
    except:
        return False


def main() raises:
    var controls = PreparedMemory(8, 1024)
    var work = PreparedMemory(32, 2048)
    var construction = PreparedMemory(8, 2048)
    var calls = (
        controls.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var flag = Latch.new(controls)
    var source = RunCancellation.prepare(controls)
    var recipe = flag.await_open[Int, Env, refused](construction)
    var first, observed_first = start_effect_cancellable(
        Errors(),
        recipe.try_clone_recipe(construction),
        Env(work.try_clone(), source.try_clone(), calls.try_clone()),
    ).take()
    var second, observed_second = start_effect_cancellable(
        Errors(),
        recipe.try_clone_shared(),
        Env(work.try_clone(), source.try_clone(), calls.try_clone()),
    ).take()
    var first_handle = first.cancellation_handle()
    var second_handle = second.cancellation_handle()
    assert_equal(Int(calls.value().load()), 0)
    var first_readiness = (
        first._context.value().value()._wake.value().try_clone()
    )
    var second_readiness = (
        second._context.value().value()._wake.value().try_clone()
    )
    var first_task = create_raising_task(drive_run(first))
    var second_task = create_raising_task(drive_run(second))
    var first_parked = parked(first_readiness)
    var second_parked = parked(second_readiness)
    var selected_calls = Int(calls.value().load())
    var first_request = source.request()
    var repeated_request = source.request()
    var first_joined = join(first_task^)
    var second_joined = join(second_task^)
    assert_true(first_parked and second_parked)
    assert_equal(selected_calls, 2)
    assert_true(first_request and not repeated_request)
    assert_true(first_joined and second_joined)
    var result = observed_first.poll()
    var error_code = 0
    try:
        _ = result.take().take()
    except error:
        error_code = error
    assert_equal(error_code, -1)
    result = observed_second.poll()
    error_code = 0
    try:
        _ = result.take().take()
    except error:
        error_code = error
    assert_equal(error_code, -1)
    assert_equal(flag.is_open(), False)
    _ = observed_first^
    _ = observed_second^
    _ = first^
    _ = second^
    _ = first_readiness^
    _ = second_readiness^
    _ = first_handle^
    _ = second_handle^
    assert_equal(work.usage().active, 0)

    var pre_cancelled, pre_observer = start_effect_cancellable(
        Errors(),
        recipe.try_clone_shared(),
        Env(work.try_clone(), source.try_clone(), calls.try_clone()),
    ).take()
    assert_equal(pre_cancelled.poll(), True)
    result = pre_observer.poll()
    error_code = 0
    try:
        _ = result.take().take()
    except error:
        error_code = error
    assert_equal(error_code, -1)
    _ = pre_cancelled^
    _ = pre_observer^
    assert_equal(work.usage().active, 0)

    var internal_source = RunCancellation.prepare(controls)
    var driver, observer = start_effect_cancellable(
        Errors(),
        recipe.try_clone_shared(),
        Env(work.try_clone(), internal_source.try_clone(), calls.try_clone()),
    ).take()
    var internal = driver.cancellation_handle()
    assert_equal(driver.poll(), False)
    assert_equal(internal.request(), True)
    assert_equal(driver.poll(), True)
    assert_equal(internal_source.is_requested(), False)
    result = observer.poll()
    error_code = 0
    try:
        _ = result.take().take()
    except error:
        error_code = error
    assert_equal(error_code, -1)
    _ = driver^
    _ = observer^
    _ = internal^
    assert_equal(work.usage().active, 0)

    var before = calls.value().load()
    var rejected = Effect[NoneType, Int, Env].refused(
        MemoryError(MemoryError.NoSlot), refused
    )
    var failed = start_effect_cancellable(
        Errors(),
        rejected^,
        Env(work.try_clone(), internal_source.try_clone(), calls.try_clone()),
    )
    assert_equal(failed.is_failure(), True)
    assert_equal(calls.value().load(), before)
    _ = failed^

    # Six cells admit driver/completion/context, readiness, independent token
    # and its preheld forwarding record. External forwarding needs a seventh.
    var limited = PreparedMemory(6, 2048)
    var limited_driver, limited_observer = start_effect_cancellable(
        Errors(),
        recipe.try_clone_shared(),
        Env(
            limited.try_clone(), internal_source.try_clone(), calls.try_clone()
        ),
    ).take()
    assert_equal(limited_driver.poll(), True)
    result = limited_observer.poll()
    error_code = 0
    try:
        _ = result.take().take()
    except error:
        error_code = error
    assert_equal(error_code, MemoryError.NoSlot)
    assert_equal(flag.is_open(), False)
    _ = limited_observer^
    _ = limited_driver^
    assert_equal(limited.usage().active, 0)
    print(
        "external cancellation: lazy source, broadcast wake, preserved host"
        " handle and typed admission: PASS"
    )
