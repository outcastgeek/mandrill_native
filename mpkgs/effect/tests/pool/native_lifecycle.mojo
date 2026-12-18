"""Native per-command exit custody survives observer loss before host polling."""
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
)
from prepared import map_memory
from effect.pool.native import NativePoolTasks
from effect.pool.native_lifecycle import _prepare_native_lifecycle
from effect.pool.lifecycle import _Lifecycle, _AdmittedDisposal
from effect.core.computation import Effect, HasMemory, Exit
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    ErasedLease,
)
from effect.runtime.max_cpu import HasMAXTaskProvider, MAXCPUProvider
from effect.runtime.poll import RunContext
from effect.time.schedule import HasClock
from effect.time.clock import MonotonicClock
from max.gpu.host import DeviceContext
from std.time import monotonic, sleep
from std.testing import assert_equal, assert_true


@fieldwise_init
struct Services(HasClock, HasMAXTaskProvider, HasMemory):
    comptime ClockType = MonotonicClock
    comptime task_width = 2
    var storage: PreparedMemory
    var selected_clock: MonotonicClock
    var tasks: MAXCPUProvider[2]
    var stats: SharedSlot[Stats]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def clock(ref self) -> ref[self] MonotonicClock:
        return self.selected_clock

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.tasks


def make_environment(services: Services) raises MemoryError -> LifeEnv:
    # A late service factory would refuse after the work authority closes.
    # The disposer must establish this independent R before its resource exists.
    var service_admission = services.storage.reserve[UInt8]()
    _ = service_admission^
    return LifeEnv(services.storage.try_clone(), services.stats.try_clone())


def prepare_policy(
    memory: PreparedMemory,
    mut construction: PreparedMemory,
    stats: SharedSlot[Stats],
    var provider: MAXCPUProvider[2],
    resources: Int,
) raises -> _Lifecycle[Resource, Int]:
    var launcher = NativePoolTasks[Services, Int].prepare(
        Services(
            memory.try_clone(),
            MonotonicClock(),
            provider^,
            stats.try_clone(),
        )
    )
    var validation_storage = construction.try_clone()
    var disposal_storage = construction.try_clone()

    def validate(
        value: Resource,
    ) {var validation_storage^} -> Effect[Bool, Int, LifeEnv]:
        try:
            var selected = validation_storage.try_clone()
            return Effect[Bool, Int, LifeEnv].leaf[Int, validating, map_memory](
                value.number, selected
            )
        except error:
            return Effect[Bool, Int, LifeEnv].refused(error^, map_memory)

    def dispose(
        var value: Resource,
    ) {var disposal_storage^} -> Effect[NoneType, Int, LifeEnv]:
        try:
            var selected = disposal_storage.try_clone()
            var cell = (
                selected.reserve[DisposeCell]()
                .initialize(DisposeCell(value^))
                .share()
            )
            return Effect[NoneType, Int, LifeEnv].pending[
                SharedSlot[DisposeCell], Disposing, disposing, map_memory
            ](cell^, selected)
        except error:
            return Effect[NoneType, Int, LifeEnv].refused(error^, map_memory)

    var creating_recipe = Effect[Resource, Int, LifeEnv].pending[
        Int, Creating, creating, map_memory
    ](0, construction)
    var create = (
        memory.reserve[Effect[Resource, Int, LifeEnv]]()
        .initialize(creating_recipe^)
        .share()
    )
    var policy = _prepare_native_lifecycle[
        Resource,
        Int,
        Services,
        LifeEnv,
        type_of(validate),
        type_of(dispose),
        make_environment,
        map_memory,
    ](memory, launcher^, create^, validate^, dispose^, resources)
    return policy^


def main() raises:
    var memory = PreparedMemory(128, 16384)
    var construction = PreparedMemory(64, 4096)
    var stats = memory.reserve[Stats]().initialize(Stats()).share()
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var provider = MAXCPUProvider[2](contexts^, memory)
    provider.close()
    var policy = prepare_policy(memory, construction, stats, provider^, 1)
    var context = RunContext()
    var baseline = memory.usage().active
    var unused_disposal = policy.admit_independent_disposal(context)
    try:
        var unused = unused_disposal^.take()
        _ = unused^
    except:
        raise Error("cold disposal admission failed")
    assert_equal(memory.usage().active, baseline)
    var disposal_frame = policy.admit_independent_disposal(context)
    assert_equal(stats.value().creates.load(), 0)
    var frame: _AdmittedDisposal[Resource, Int]
    try:
        frame = disposal_frame^.take()
    except:
        raise Error("disposal admission failed before create")
    var first = policy.poll_create(17, context)
    assert_true(not first)
    var deadline = monotonic() + 5_000_000_000
    while stats.value().creates.load() == 0 and monotonic() < deadline:
        sleep(0.000001)
    var entered = stats.value().creates.load() == 1
    context.request_cancel()
    _ = policy.driver_lost(17)
    stats._unsafe_mut_pointer()[].allow_create.store(1)
    var held = stats.value().drops.load() == 0
    var protected = RunContext()
    protected.mask_depth = 1
    var created: Optional[Exit[Resource, Int]] = None
    while not created:
        created = policy.poll_create(17, protected)
        if not created:
            sleep(0.000001)
    var resource: Resource
    try:
        resource = created.take().take()
    except:
        raise Error("native creation failed")
    var value = (
        memory.reserve[DisposeCell]().initialize(DisposeCell(resource^)).share()
    )
    var pointer = Pointer[Resource, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=Int(
            Pointer(to=value._unsafe_mut_pointer()[].value.value())
        )
    )
    var valid: Optional[Exit[Bool, Int]] = None
    while not valid:
        valid = policy.poll_validate(29, pointer, protected)
        if not valid:
            sleep(0.000001)
    var accepted_validation = False
    try:
        accepted_validation = valid.take().take()
    except:
        pass
    stats._unsafe_mut_pointer()[].allow_dispose.store(0)
    _ = policy^
    memory.close()
    var disposal = frame.poll(value._unsafe_mut_pointer()[].value, protected)
    var pending_disposal = not disposal
    var before_release = stats.value().drops.load() == 0
    stats._unsafe_mut_pointer()[].allow_dispose.store(1)
    while not disposal:
        disposal = frame.poll(value._unsafe_mut_pointer()[].value, protected)
        if not disposal:
            sleep(0.000001)
    var disposed = False
    try:
        _ = disposal.take().take()
        disposed = True
    except:
        pass
    assert_true(entered)
    assert_true(held)
    assert_true(accepted_validation)
    assert_true(pending_disposal)
    assert_true(before_release)
    assert_true(disposed)
    assert_equal(stats.value().disposes.load(), 1)
    assert_equal(stats.value().drops.load(), 1)
    _ = value^
    _ = frame^
    _ = stats^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)
    print(
        "inline lifecycle works with a closed spawner, admits disposal before"
        " T, and settles independent disposal after lifecycle and work close:"
        " PASS"
    )
