"""Shared scope admission remains available while the lexical owner is lent."""
from std.atomic import Atomic
from std.builtin._coroutine import _suspend_async
from std.runtime._asyncrt import create_task
from std.testing import assert_equal, assert_false, assert_true
from max.gpu.host import DeviceContext
from effect.core.computation import Effect, Exit
from effect.memory.storage import PreparedMemory
from effect.pool.lifecycle import _Lifecycle
from effect.pool.native import (
    NativePoolTasks,
    NativePoolTask,
    PreparedNativePoolTask,
    NativeTaskObserver,
)
from effect.runtime.max_cpu import MAXCPUProvider
from effect.runtime.poll import RunContext
from effect.runtime.wake import _schedule_resume
from effect.time.clock import MonotonicClock
from native import Services, Child, Gate, Job, make_child, make_job, on_memory
from native_lifecycle import prepare_policy
from lifecycle import Stats, Resource


def expect_value(var result: Exit[Int, Int]) raises -> Int:
    try:
        return result^.take()
    except:
        raise Error("expected native pool value")


def scope_facade_admission() raises:
    var memory = PreparedMemory(128, 8192)
    var construction = PreparedMemory(32, 8192)
    var gate = (
        memory.reserve[Gate]()
        .initialize(
            Gate(
                Atomic[Int64](0),
                Atomic[Int64](1),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
            )
        )
        .share()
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
    var context = RunContext()
    var recipe = Effect[Int, Int, Child].pending_reason[
        NoneType, Job, make_job, on_memory
    ](None, construction)
    # This is a legal lexical checkout, not a fabricated busy flag. The checked
    # shared metadata still names the same scope while its host owner is lent.
    var checkout = root._checkout()
    assert_true(Bool(checkout))
    var direct: NativePoolTask[Int, Int, Child, 2]
    var direct_recipe = recipe.try_clone_recipe(construction)
    try:
        direct = root.launch[Int, Child, make_child](direct_recipe^, context)
    except:
        raise Error("shared-scope direct launch refused")
    var baseline = gate.value().factories.load()
    comptime Token = PreparedNativePoolTask[
        Int, Int, Services, Child, make_child
    ]
    var prepared: Token
    var queued_recipe = recipe.try_clone_recipe(construction)
    try:
        prepared = root.prepare_launch[Int, Child, make_child](
            queued_recipe^, context
        )
    except:
        raise Error("shared-scope preparation refused")
    assert_equal(gate.value().factories.load(), baseline)
    var queued: NativeTaskObserver[Token.Op, Int]
    try:
        queued = prepared^.commit(root)
    except:
        raise Error("shared-scope commit refused")
    var direct_result = direct.join()
    var queued_result = queued.join()
    assert_true(Bool(direct_result))
    assert_true(Bool(queued_result))
    assert_equal(expect_value(direct_result.take()), 42)
    assert_equal(expect_value(queued_result.take()), 42)
    assert_equal(gate.value().factories.load(), 2)
    assert_equal(gate.value().entered.load(), 2)
    # Retirement still respects the explicitly lent lexical owner and reports
    # pending rather than waiting inside a poll-facing metadata operation.
    assert_false(root.retire(direct))
    _ = checkout^
    assert_true(root.retire(direct))
    assert_true(root.retire(queued))
    assert_equal(gate.value().dropped.load(), 2)
    var report = root.shutdown()
    assert_false(report.has_failures())
    assert_true(root.is_closed())


__async def created(
    mut policy: _Lifecycle[Resource, Int],
    mut context: RunContext,
    mut output: Optional[Exit[Resource, Int]],
) -> NoneType:
    while True:
        if case .some(var result) = policy.poll_create(17, context):
            output = result^
            return None
        _suspend_async(_schedule_resume)


def wait_creation(
    mut policy: _Lifecycle[Resource, Int],
    mut context: RunContext,
    mut output: Optional[Exit[Resource, Int]],
):
    var task = create_task(created(policy, context, output))
    _ = task.wait()


def native_command_consumer() raises:
    var memory = PreparedMemory(128, 16384)
    var construction = PreparedMemory(64, 4096)
    var stats = memory.reserve[Stats]().initialize(Stats()).share()
    stats._unsafe_mut_pointer()[].allow_create.store(1)
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var policy = prepare_policy(
        memory, construction, stats, MAXCPUProvider[2](contexts^, memory), 1
    )
    assert_equal(stats.value().creates.load(), 0)
    var context = RunContext()
    # Explicitly synchronous consumer boundary. Only the borrowed native
    # coroutine polls cooperatively; Task.wait blocks the calling thread.
    var result: Optional[Exit[Resource, Int]] = None
    wait_creation(policy, context, result)
    var resource: Resource
    try:
        resource = result.take().take()
    except:
        raise Error("native command creation failed")
    assert_equal(stats.value().creates.load(), 1)
    _ = resource^
    _ = policy^
    assert_equal(stats.value().drops.load(), 1)


def main() raises:
    scope_facade_admission()
    native_command_consumer()
