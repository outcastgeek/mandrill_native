"""Infer serial, race, borrowed concurrent and owned queue Effect roles."""
from std.collections import Array
from std.testing import assert_equal
from max.gpu.host import DeviceContext
from effect.authoring.concurrent import (
    all,
    for_each,
    for_each_sequential,
    race,
    all_concurrent,
    all_concurrent_shared,
    for_each_concurrent,
    for_each_concurrent_shared,
    for_each_concurrent_queue,
)
from effect.core.computation import (
    Effect,
    EffectConstruction,
    EffectIterator,
    HasMemory,
)
from effect.memory.storage import PreparedMemory, MemoryError, MemoryPlan
from effect.memory.buffer import PreparedValues
from effect.memory.frames import RunFrames
from effect.runtime.max_cpu import HasMAXTaskProvider, MAXCPUProvider
from effect.runtime.parallel import PositiveWidth
from effect.runtime.shared_fork import HasTaskEnvironment
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution


@fieldwise_init
struct Env(HasMAXTaskProvider, HasMemory, HasTaskEnvironment):
    comptime task_width = 1
    var frames: PreparedMemory
    var provider: MAXCPUProvider[1]
    var calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def task_provider(ref self) -> ref[self] MAXCPUProvider[1]:
        return self.provider

    def task_environment(self) raises MemoryError -> Self:
        return Self(self.frames.try_clone(), self.provider.try_clone(), 0)


def capacity(error: MemoryError) -> Int:
    return -error.code


def project(env: Env) raises MemoryError -> Env:
    return env.task_environment()


def serial_body(var item: Int, mut env: Env) -> Effect[Int, Int, Env]:
    env.calls += 1
    return Effect[Int, Int, Env].succeed[on_memory=capacity](
        item + 1, env.frames
    )


def identity(value: Int) -> Int:
    return value


def transform(
    offset: Int, item: Int, construction: EffectConstruction[Int, Env]
) -> Effect[Int, Int, Env]:
    return Effect[Int, Int, Env].sync_with_storage[Int, identity](
        construction, offset + item
    )


def transform_owned(
    offset: Int, var item: Int, construction: EffectConstruction[Int, Env]
) -> Effect[Int, Int, Env]:
    return transform(offset, item, construction)


@fieldwise_init
struct Inputs(EffectIterator):
    comptime Item = Int
    var next_value: Int
    var end: Int

    def next(mut self) -> Optional[Int]:
        if self.next_value == self.end:
            return None
        var item = self.next_value
        self.next_value += 1
        return item


def produce(count: Int, env: Env) -> Inputs:
    return Inputs(0, count)


def unit(capture: NoneType) -> NoneType:
    return None


def consume(
    offset: Int, var item: Int, mut env: Env
) -> Effect[NoneType, Int, Env]:
    env.calls += 1
    return Effect[NoneType, Int, Env].sync[NoneType, unit, capacity](
        None, env.frames
    )


def main() raises:
    var records = PreparedMemory(512, 8192)
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var env = Env(records.try_clone(), MAXCPUProvider[1](contexts^, records), 0)
    var construction = EffectConstruction[Int, Env](
        records.try_clone(), capacity
    )
    var plan = MemoryPlan(1024 * 1024)
    var scopes = PreparedScopePool[Int].prepare(
        plan, 2, PreparedScopeLimits(1, 0), records
    )
    var frames = RunFrames(records.try_clone(), PreparedMemory(16, 4096))
    var execution = PreparedScopedExecution[Int].try_new(scopes, frames)
    var width = PositiveWidth(1)

    var first = Effect[Int, Int, Env].succeed[on_memory=capacity](1, records)
    var second = Effect[Int, Int, Env].succeed[on_memory=capacity](2, records)
    var ordered = all[capacity]([first^, second^], records)
    var serial = for_each[serial_body, capacity]([1, 2], records)
    var producer = for_each_sequential[produce, consume, capacity](2, records)

    var children = PreparedValues[Effect[Int, Int, Env]](records, 1)
    children.append(
        Effect[Int, Int, Env].succeed[on_memory=capacity](3, records)
    )
    var concurrent = all_concurrent[project](
        construction, execution, width, children^
    )
    var shared_children = PreparedValues[Effect[Int, Int, Env]](records, 1)
    shared_children.append(
        Effect[Int, Int, Env].succeed[on_memory=capacity](4, records)
    )
    var descriptions = (
        records.reserve[PreparedValues[Effect[Int, Int, Env]]]()
        .initialize(shared_children^)
        .share()
    )
    var shared_all = all_concurrent_shared[project](
        construction, execution, width, descriptions^
    )

    var inputs = PreparedValues[Int](records, 2)
    inputs.append(5)
    inputs.append(6)
    var borrowed = for_each_concurrent[transform, project](
        construction, execution, width, inputs^, 10
    )
    var shared_inputs = PreparedValues[Int](records, 1)
    shared_inputs.append(7)
    var shared = (
        records.reserve[PreparedValues[Int]]()
        .initialize(shared_inputs^)
        .share()
    )
    var borrowed_shared = for_each_concurrent_shared[transform, project](
        construction, execution, width, shared^, 20
    )
    var queue = for_each_concurrent_queue[transform_owned, project](
        construction, execution, width, 2, Inputs(0, 2), 30
    )

    var checked = scopes.checkout(application=records)
    var scope = checked.handle()
    var owner = checked^.into_owner()
    var left = Effect[Int, Int, Env].succeed[on_memory=capacity](8, records)
    var right = Effect[Int, Int, Env].succeed[on_memory=capacity](9, records)
    var raced = race(construction, scope, left^, right^)
    assert_equal(env.calls, 0)
    assert_equal(env.provider.submitted(), 0)
    _ = ordered^
    _ = serial^
    _ = producer^
    _ = concurrent^
    _ = shared_all^
    _ = borrowed^
    _ = borrowed_shared^
    _ = queue^
    _ = raced^
    _ = owner^
