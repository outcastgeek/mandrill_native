"""A generic accepted work item retains its affine host owner until receipt."""
from gpu_vector_add import Environment, Errors, selected_context, memory_error
from effect.runtime.gpu import GPUWork, GPUProvider, GPUError, submit
from effect.runtime.async_run import start_effect, drive_run
from effect.memory.storage import PreparedMemory, SlotLease, MemoryError
from effect.core.outcome import Outcome
from max.gpu.host import DeviceContext
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_false, assert_true


def portable_noop():
    pass


@fieldwise_init
struct Capture(Movable):
    var memory: PreparedMemory


struct Work(GPUWork):
    comptime A = SlotLease[Int]
    comptime E = GPUError
    var result: Optional[SlotLease[Int]]

    def __init__(out self, var result: SlotLease[Int]):
        self.result = result^

    def enqueue(mut self, context: DeviceContext[]) raises:
        context.enqueue_function[portable_noop](grid_dim=1, block_dim=1)

    def finish(mut self) -> Outcome[Self.A, Self.E]:
        return Outcome[Self.A, Self.E].success(self.result.take())


def make(
    capture: Capture, mut env: Environment
) raises MemoryError -> Outcome[Work, GPUError]:
    return Outcome[Work, GPUError].success(
        Work(capture.memory.reserve[Int]().initialize(37))
    )


def gpu_error(error: GPUError) -> GPUError:
    return error.copy()


def run_case(context: DeviceContext[], cancel: Bool) raises:
    var construction = PreparedMemory(32, 16384)
    var host = PreparedMemory(1, 256)
    var state = PreparedMemory(8, 256)
    var provider = GPUProvider(context, state, 0)
    var program = submit[
        Capture, Work, Environment, make, gpu_error, memory_error
    ](Capture(host.try_clone()), 0, construction)
    assert_equal(host.usage().active, 0)
    var env = Environment(
        PreparedMemory(64, 16384), PreparedMemory(0, 512), provider.try_clone()
    )
    var driver, observer = start_effect(Errors(), program^, env^).take()
    assert_false(driver.poll())
    assert_equal(host.usage().active, 1)
    assert_equal(provider.active_count(), 1)
    assert_equal(provider.submissions(), 1)
    if cancel:
        driver.request_cancel()
        var task = create_raising_task(drive_run(driver))
        task^.wait()
    # Loss joins the preadmitted receipt before releasing the affine work.
    _ = driver^
    assert_equal(provider.active_count(), 0)
    assert_equal(host.usage().active, 0)
    var terminal = observer.poll()
    assert_true(Bool(terminal))
    var code = 0
    var outcome = terminal.take()
    try:
        _ = outcome^.take()
    except error:
        code = error.code
    assert_equal(code, 201 if cancel else 401)
    var retry = host.reserve[Int]().initialize(41)
    assert_equal(retry.value(), 41)


def successful(context: DeviceContext[]) raises:
    var construction = PreparedMemory(32, 16384)
    var host = PreparedMemory(1, 256)
    var state = PreparedMemory(8, 256)
    var provider = GPUProvider(context, state, 0)
    var program = submit[
        Capture, Work, Environment, make, gpu_error, memory_error
    ](Capture(host.try_clone()), 0, construction)
    var env = Environment(
        PreparedMemory(64, 16384), PreparedMemory(0, 512), provider.try_clone()
    )
    var driver, observer = start_effect(Errors(), program^, env^).take()
    assert_false(driver.poll())
    assert_false(observer.is_ready())
    assert_equal(host.usage().active, 1)
    assert_equal(provider.active_count(), 1)
    assert_equal(provider.submissions(), 1)
    var task = create_raising_task(drive_run(driver))
    task^.wait()
    assert_true(observer.is_ready())
    # Native acknowledgement precedes normal terminal publication and releases
    # the provider claim while the delivered affine host result stays owned.
    assert_equal(provider.active_count(), 0)
    assert_equal(host.usage().active, 1)
    _ = driver^
    var terminal = observer.poll()
    assert_true(Bool(terminal))
    var result: SlotLease[Int]
    try:
        result = terminal.take().take()
    except:
        raise Error("normal GPU completion failed")
    _ = observer^
    assert_equal(result.value(), 37)
    assert_equal(host.usage().active, 1)
    var refused = False
    try:
        _ = host.reserve[Int]()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    _ = result^
    assert_equal(host.usage().active, 0)


def main() raises:
    var context = selected_context()
    if context:
        successful(context.value())
        run_case(context.value(), False)
        run_case(context.value(), True)
