from std.testing import assert_equal, assert_true, assert_false
from effect.runtime.cancellation import Cancellation
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.async_run import owned_run
from effect.runtime.poll import PendingOperation, RunContext
from effect.core.outcome import Outcome


struct Immediate(PendingOperation):
    comptime A = Int
    comptime E = Int

    def __init__(out self):
        pass

    def poll(mut self, mut context: RunContext) -> Optional[Outcome[Int, Int]]:
        _ = context
        return Outcome[Int, Int].success(42)

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


def main() raises:
    var memory = PreparedMemory(32, 2048)
    var root = Cancellation.prepare(memory)
    var child = root.try_child(memory)
    var sibling = root.try_child(memory)
    var grandchild = child.try_child(memory)
    var before = memory.usage().attempts
    assert_true(child.request())
    assert_false(child.request())
    assert_true(grandchild.is_requested())
    assert_false(root.is_requested())
    assert_false(sibling.is_requested())
    assert_true(root.request())
    assert_true(sibling.is_requested())
    assert_equal(memory.usage().attempts, before)
    var after = root.try_child(memory)
    assert_true(after.is_requested())
    _ = after^
    _ = grandchild^
    _ = child^
    _ = sibling^
    _ = root^
    assert_equal(memory.usage().active, 0)

    var deep = PreparedMemory(1100, 1024)
    var ancestor = Cancellation.prepare(deep)
    var weak = ancestor._unsafe_state.downgrade()
    var tip = ancestor.try_child(deep)
    for index in range(512):
        _ = index
        var next = tip.try_child(deep)
        tip = next^
    _ = ancestor^
    var live = weak.upgrade()
    assert_true(Bool(live))
    _ = live^
    _ = tip^
    assert_false(Bool(weak.upgrade()))
    assert_equal(deep.usage().active, 0)
    _ = weak^
    var controls = PreparedMemory(8, 2048)
    var driver, observer = owned_run(controls, Immediate())
    driver.enable_wakes(controls)
    var escaped_handle = driver.cancellation_handle()
    assert_true(driver.poll())
    var result = observer.poll()
    assert_equal(result.take().take(), 42)
    _ = driver^
    _ = observer^
    assert_false(escaped_handle.is_requested())
    assert_true(escaped_handle.request())
    assert_false(escaped_handle.request())
    assert_true(escaped_handle.is_requested())
    _ = escaped_handle^
    assert_equal(controls.usage().active, 0)
    var retry_controls = PreparedMemory(6, 2048)
    var occupied = retry_controls.reserve[Int]().initialize(7)
    var retry_driver, retry_observer = owned_run(retry_controls, Immediate())
    var unavailable = False
    try:
        retry_driver.enable_wakes(retry_controls)
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        unavailable = True
    assert_true(unavailable)
    assert_equal(retry_controls.usage().active, 4)
    _ = occupied^
    retry_driver.enable_wakes(retry_controls)
    assert_true(retry_driver.poll())
    var retried = retry_observer.poll()
    assert_equal(retried.take().take(), 42)
    _ = retry_driver^
    _ = retry_observer^
    assert_equal(retry_controls.usage().active, 0)
    print(
        "Cancellation: sticky isolated child/subtree propagation, no request"
        " admission and iterative 513-generation ancestor retirement passed"
    )
