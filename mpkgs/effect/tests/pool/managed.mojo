"""Owning pool installation, zero-TTL replacement and reusable R-backed entries."""
from lifecycle import (
    Stats,
    Resource,
    LifeEnv,
    Creating,
    creating,
    validating,
    DisposeCell,
    Disposing,
    disposing,
    number,
)
from prepared import Env, Errors, map_memory
from effect.pool.managed import make
from effect.pool.resource import (
    Pool,
    PoolCapacity,
    PoolEndStatus,
    HasPoolScope,
    acquire,
    set_capacity,
)
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import PrimaryOutcome
from effect.memory.storage import (
    MemoryPlan,
    PreparedMemory,
    Partition,
    RegionKey,
    SharedSlot,
    MemoryError,
)
from effect.runtime.max_cpu import HasMAXTaskProvider, MAXCPUProvider
from effect.runtime.poll import RunContext
from effect.scope.owner import ScopeOwner, ScopeFinalization
from effect.time.schedule import HasClock, Duration
from effect.time.clock import MonotonicClock
from max.gpu.host import DeviceContext
from std.testing import assert_equal, assert_true


struct Controls:
    pass


struct ServiceFrames:
    pass


struct BusinessFrames:
    pass


struct Recipes:
    pass


struct Resources:
    pass


@fieldwise_init
struct Services(HasClock, HasMAXTaskProvider, HasMemory):
    comptime ClockType = MonotonicClock
    comptime task_width = 2
    var storage: PreparedMemory
    var business: PreparedMemory
    var selected_clock: MonotonicClock
    var selected_tasks: MAXCPUProvider[2]
    var stats: SharedSlot[Stats]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def clock(ref self) -> ref[self] MonotonicClock:
        return self.selected_clock

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.selected_tasks


def make_business(services: Services) raises MemoryError -> LifeEnv:
    return LifeEnv(services.business.try_clone(), services.stats.try_clone())


struct OrdinaryResources:
    pass


@fieldwise_init
struct OrdinaryEnv(HasClock, HasMAXTaskProvider, HasPoolScope):
    comptime E = Int
    comptime ClockType = MonotonicClock
    comptime task_width = 2
    var frames: PreparedMemory
    var owner: ScopeOwner[Int]
    var service: PreparedMemory
    var business: PreparedMemory
    var resources: PreparedMemory
    var selected_tasks: MAXCPUProvider[2]
    var selected_clock: MonotonicClock
    var stats: SharedSlot[Stats]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def scope(ref self) -> ref[self] ScopeOwner[Int]:
        return self.owner

    def clock(ref self) -> ref[self] MonotonicClock:
        return self.selected_clock

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.selected_tasks


def retain_services(env: OrdinaryEnv) raises MemoryError -> Services:
    # MonotonicClock is a stateless token for the same host monotonic domain.
    return Services(
        env.service.try_clone(),
        env.business.try_clone(),
        MonotonicClock(),
        env.task_provider().try_clone(),
        env.stats.try_clone(),
    )


def select_resources(env: OrdinaryEnv) raises MemoryError -> PreparedMemory:
    return env.resources.try_clone()


def main() raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var controls = plan.partition(Partition[Controls](128, 16384))
    var service_frames = plan.partition(Partition[ServiceFrames](256, 16384))
    var business_frames = plan.partition(Partition[BusinessFrames](256, 16384))
    var recipes = plan.partition(Partition[Recipes](128, 16384))
    var resources = plan.partition(Partition[Resources](2, 256, bounded=False))
    var ordinary_region = plan.partition(Partition[OrdinaryResources](4, 512))
    ref selected = controls.select(RegionKey[Controls]())
    ref service = service_frames.select(RegionKey[ServiceFrames]())
    ref business = business_frames.select(RegionKey[BusinessFrames]())
    ref construction = recipes.select(RegionKey[Recipes]())
    var ordinary_memory = ordinary_region.select(
        RegionKey[OrdinaryResources]()
    ).try_clone()
    var stats = selected.reserve[Stats]().initialize(Stats()).share()
    stats._unsafe_mut_pointer()[].allow_create.store(1)
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var services = Services(
        service.try_clone(),
        business.try_clone(),
        MonotonicClock(),
        MAXCPUProvider[2](contexts^, service),
        stats.try_clone(),
    )
    # Only background population uses task submission. Ordinary lifecycle work
    # must remain available after the selected task provider closes.
    services.selected_tasks.close()
    var validation_storage = construction.try_clone()
    var disposal_storage = construction.try_clone()

    def validate(
        value: Resource,
    ) {var validation_storage^} -> Effect[Bool, Int, LifeEnv]:
        try:
            var memory = validation_storage.try_clone()
            return Effect[Bool, Int, LifeEnv].leaf[Int, validating, map_memory](
                value.number, memory
            )
        except error:
            return Effect[Bool, Int, LifeEnv].refused(error^, map_memory)

    def dispose(
        var value: Resource,
    ) {var disposal_storage^} -> Effect[NoneType, Int, LifeEnv]:
        try:
            var memory = disposal_storage.try_clone()
            var cell = (
                memory.reserve[DisposeCell]()
                .initialize(DisposeCell(value^))
                .share()
            )
            return Effect[NoneType, Int, LifeEnv].pending[
                SharedSlot[DisposeCell], Disposing, disposing, map_memory
            ](cell^, memory)
        except error:
            return Effect[NoneType, Int, LifeEnv].refused(error^, map_memory)

    var create = Effect[Resource, Int, LifeEnv].pending[
        Int, Creating, creating, map_memory
    ](0, construction)
    var installing = make[
        Resource,
        Services,
        LifeEnv,
        Env,
        Resources,
        type_of(validate),
        type_of(dispose),
        make_business,
        map_memory,
    ](
        resources^,
        selected,
        services^,
        PoolCapacity.unbounded(),
        Duration(),
        create^,
        validate^,
        dispose^,
        construction,
    )
    var env = Env(
        business.try_clone(), ScopeOwner[Int](suspending_releases=True)
    )
    var sealed = plan^.seal()
    assert_equal(stats.value().creates.load(), 0)
    var pool: Pool[Resource, Int]
    try:
        pool = installing.run(env, Errors()).take()
    except error:
        print("native pool installation error", error)
        raise Error("native pool installation refused")
    assert_true(not pool.capacity_policy().bound)
    var acquiring = acquire[Resource, Env, map_memory](pool, construction)
    var first: type_of(acquiring).A
    try:
        first = acquiring.run(env, Errors()).take()
    except error:
        print(
            "native pool first acquire error",
            error,
            "creates",
            stats.value().creates.load(),
        )
        raise Error("native pool first acquisition failed")
    assert_equal(first.with_value(number).or_else(-1), 1)
    assert_true(first.release().is_clean())
    var second = acquiring.run(env, Errors()).take()
    assert_equal(second.with_value(number).or_else(-1), 2)
    assert_equal(stats.value().validates.load(), 0)
    assert_equal(stats.value().disposes.load(), 1)
    assert_equal(stats.value().drops.load(), 1)
    var third = acquiring.run(env, Errors()).take()
    assert_equal(third.with_value(number).or_else(-1), 3)
    assert_true(third.release().is_clean())
    assert_true(second.release().is_clean())
    var shrinking = set_capacity[Resource, Int, Env, map_memory](
        pool, PoolCapacity.bounded(1), construction
    )
    _ = shrinking.run(env, Errors()).take()
    # Both old idle values expire. Reselection must dispose the second one
    # instead of waiting forever to create while population still equals1.
    var after_shrink = acquiring.run(env, Errors()).take()
    assert_equal(after_shrink.with_value(number).or_else(-1), 4)
    assert_true(after_shrink.release().is_clean())
    var report = ScopeFinalization[Int](PrimaryOutcome[Int].succeeded())
    var context = RunContext()
    while not env.owner.poll_close(report, context):
        pass
    assert_true(not report.has_failures())
    assert_equal(stats.value().creates.load(), 4)
    assert_equal(stats.value().disposes.load(), 4)
    assert_equal(stats.value().drops.load(), 4)
    assert_equal(pool.active(), 0)
    assert_true(pool.shutdown_settled())
    verify_reusable(selected, service, business, construction, ordinary_memory)
    _ = sealed
    print(
        "managed pools retain one-budget services, reuse construction, expire"
        " idle values and settle shutdown"
    )


def verify_reusable(
    controls: PreparedMemory,
    service: PreparedMemory,
    business: PreparedMemory,
    mut construction: PreparedMemory,
    resources: PreparedMemory,
) raises:
    var stats = controls.reserve[Stats]().initialize(Stats()).share()
    stats._unsafe_mut_pointer()[].allow_create.store(1)
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var env = OrdinaryEnv(
        controls.try_clone(),
        ScopeOwner[Int](suspending_releases=True),
        service.try_clone(),
        business.try_clone(),
        resources.try_clone(),
        MAXCPUProvider[2](contexts^, service),
        MonotonicClock(),
        stats.try_clone(),
    )
    env.selected_tasks.close()
    var validation_storage = construction.try_clone()
    var disposal_storage = construction.try_clone()

    def validate(
        value: Resource,
    ) {var validation_storage^} -> Effect[Bool, Int, LifeEnv]:
        try:
            var memory = validation_storage.try_clone()
            return Effect[Bool, Int, LifeEnv].leaf[Int, validating, map_memory](
                value.number, memory
            )
        except error:
            return Effect[Bool, Int, LifeEnv].refused(error^, map_memory)

    def dispose(
        var value: Resource,
    ) {var disposal_storage^} -> Effect[NoneType, Int, LifeEnv]:
        try:
            var memory = disposal_storage.try_clone()
            var cell = (
                memory.reserve[DisposeCell]()
                .initialize(DisposeCell(value^))
                .share()
            )
            return Effect[NoneType, Int, LifeEnv].pending[
                SharedSlot[DisposeCell], Disposing, disposing, map_memory
            ](cell^, memory)
        except error:
            return Effect[NoneType, Int, LifeEnv].refused(error^, map_memory)

    var create = Effect[Resource, Int, LifeEnv].pending[
        Int, Creating, creating, map_memory
    ](0, construction)
    var installing = make[
        Resource,
        Services,
        LifeEnv,
        OrdinaryEnv,
        type_of(validate),
        type_of(dispose),
        retain_services,
        select_resources,
        make_business,
        map_memory,
    ](
        PoolCapacity.unbounded(),
        None,
        create^,
        validate^,
        dispose^,
        construction,
    )
    var first_pool = installing.run(env, Errors()).take()
    var second_pool = installing.run(env, Errors()).take()
    assert_equal(stats.value().creates.load(), 0)
    assert_equal(resources.usage().active, 0)
    var acquiring_first = acquire[Resource, OrdinaryEnv, map_memory](
        first_pool, construction
    )
    var acquiring_second = acquire[Resource, OrdinaryEnv, map_memory](
        second_pool, construction
    )
    var first = acquiring_first.run(env, Errors()).take()
    var second = acquiring_second.run(env, Errors()).take()
    assert_equal(first.with_value(number).or_else(-1), 1)
    assert_equal(second.with_value(number).or_else(-1), 2)
    assert_equal(resources.usage().active, 2)
    assert_true(first.release().is_clean())
    assert_true(second.release().is_clean())
    var reused = acquiring_first.run(env, Errors()).take()
    assert_equal(reused.with_value(number).or_else(-1), 1)
    assert_true(reused.release().is_clean())
    var ending_first = first_pool.shutdown_operation()
    var closing_context = RunContext()
    var closed_first = ending_first.poll(closing_context)
    while not closed_first:
        closed_first = ending_first.poll(closing_context)
    var first_status: PoolEndStatus
    try:
        first_status = closed_first.take().take()
    except _:
        raise Error("first reusable pool shutdown failed")
    assert_true(first_status.is_clean())
    assert_equal(stats.value().drops.load(), 1)
    assert_true(not second_pool.is_closed())
    assert_true(not resources.usage().closed)
    var still_live = acquiring_second.run(env, Errors()).take()
    assert_equal(still_live.with_value(number).or_else(-1), 2)
    assert_true(still_live.release().is_clean())
    var report = ScopeFinalization[Int](PrimaryOutcome[Int].succeeded())
    var context = RunContext()
    while not env.owner.poll_close(report, context):
        pass
    assert_true(not report.has_failures())
    assert_equal(stats.value().creates.load(), 2)
    assert_equal(stats.value().disposes.load(), 2)
    assert_equal(stats.value().drops.load(), 2)
    assert_equal(resources.usage().active, 0)
    assert_true(not resources.usage().closed)
    assert_true(first_pool.shutdown_settled())
    assert_true(second_pool.shutdown_settled())
