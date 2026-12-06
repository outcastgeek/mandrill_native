"""Final service destruction awaits native disposal with retained typed custody."""
from lifecycle import Stats, Resource, LifeEnv, Creating, creating, validating
from native_lifecycle import Services, make_environment
from prepared import Env, Errors, map_memory
from effect.pool.native import NativePoolTasks
from effect.pool.native_lifecycle import _prepare_native_lifecycle
from effect.pool.lifecycle import _Entry
from effect.pool.resource import Pool, PoolLease, acquire, _PoolState
from effect.core.computation import Effect, _GraphState
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.outcome import (
    Outcome,
    PrimaryOutcome,
    Finalization,
    Defect,
    Refusal,
    ProviderFailure,
)
from effect.memory.storage import (
    PreparedMemory,
    SharedSlot,
    SlotPool,
    MemoryError,
)
from effect.core.outcome import CleanupRecord
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.wake import _RunWake, _schedule_resume
from effect.runtime.max_cpu import MAXCPUProvider
from effect.scope.owner import ScopeOwner
from effect.time.clock import MonotonicClock
from max.gpu.host import DeviceContext
from std.time import sleep, monotonic
from std.os import abort
from std.atomic import Atomic
from std.utils.lock import BlockingSpinLock
from std.builtin._coroutine import _suspend_async
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_true


struct Gate(Movable, UnsafeAuditedCapture):
    var lock: BlockingSpinLock
    var waiter: Optional[_RunWake]
    var entered: Atomic[Int64]
    var released: Atomic[Int64]

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        self.lock = BlockingSpinLock()
        self.waiter = None
        self.entered = Atomic(Int64(0))
        self.released = Atomic(Int64(0))


@fieldwise_init
struct Disposal(Movable, UnsafeAuditedCapture):
    var value: Optional[Resource]
    var gate: SharedSlot[Gate]

    @staticmethod
    def audit_capture():
        require_owned_capture[Resource]()


@fieldwise_init
struct AwaitDisposal(PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = Int
    var cell: SharedSlot[Disposal]

    @staticmethod
    def audit_capture():
        require_owned_capture[Resource]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Int]]:
        var cell = self.cell._unsafe_mut_pointer()
        var gate = cell[].gate._unsafe_mut_pointer()
        var poll_marker = 0
        var poll_key = Int(Pointer(to=poll_marker)) | 1
        gate[].lock.lock(poll_key)
        if gate[].released.load() == 0:
            try:
                context._arm_wake(gate[].waiter)
            except:
                _ = gate[].lock.unlock(poll_key)
                return Outcome[NoneType, Int].failure(-7)
            gate[].entered.store(1)
            _ = gate[].lock.unlock(poll_key)
            return None
        _ = gate[].lock.unlock(poll_key)
        guard case .some(resource) = cell[].value else:
            return Outcome[NoneType, Int].success(None)
        var code = Int(resource.stats.value().disposal_error.load())
        _ = resource.stats._unsafe_mut_pointer()[].disposes.fetch_add(1)
        _ = cell[].value.take()
        if code != 0:
            return Outcome[NoneType, Int].failure(code)
        return Outcome[NoneType, Int].success(None)

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


def start_disposal(
    cell: SharedSlot[Disposal], mut env: LifeEnv
) -> AwaitDisposal:
    try:
        return AwaitDisposal(cell.try_clone())
    except:
        abort("disposal capture clone refused")


__async def release_after_entry(
    gate: SharedSlot[Gate],
    metadata: SharedSlot[_PoolState[Resource, Int]],
    stats: SharedSlot[Stats],
) raises -> Tuple[Bool, Bool, Bool, Bool, Bool]:
    var pointer = gate._unsafe_mut_pointer()
    var deadline = monotonic() + 5_000_000_000
    var native_waiter = False
    while not native_waiter and monotonic() < deadline:
        var wait_marker = 0
        var wait_key = Int(Pointer(to=wait_marker)) | 1
        pointer[].lock.lock(wait_key)
        if case .some(ref wake) = pointer[].waiter:
            var cell = wake._owner._unsafe_mut_pointer()
            var cell_marker = 0
            var cell_key = Int(Pointer(to=cell_marker)) | 1
            cell[].gate.lock(cell_key)
            native_waiter = Bool(cell[].waiter)
            _ = cell[].gate.unlock(cell_key)
        _ = pointer[].lock.unlock(wait_key)
        if not native_waiter:
            _suspend_async(_schedule_resume)
    var rel_marker = 0
    var rel_key = Int(Pointer(to=rel_marker)) | 1
    pointer[].lock.lock(rel_key)
    var armed = Bool(pointer[].waiter)
    var held_resource = stats.value().drops.load() == 0
    var retained_pointer = Bool(metadata.value().lifecycle)
    var not_finished = not metadata._unsafe_mut_pointer()[].settled()
    pointer[].released.store(1)
    var wake: Optional[_RunWake] = None
    if pointer[].waiter:
        wake = pointer[].waiter.take()
    _ = pointer[].lock.unlock(rel_key)
    if case .some(ref selected) = wake:
        selected.notify()
    return (armed, held_resource, retained_pointer, not_finished, native_waiter)


def exercise[prepared: Bool](cleanup_code: Int) raises:
    var memory = PreparedMemory(320, 16384)
    var construction = PreparedMemory(64, 4096)
    var resources = PreparedMemory(1, 1024)
    var stats = memory.reserve[Stats]().initialize(Stats()).share()
    var gate = memory.reserve[Gate]().initialize(Gate()).share()
    stats._unsafe_mut_pointer()[].allow_create.store(1)
    stats._unsafe_mut_pointer()[].disposal_error.store(Int64(cleanup_code))
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var launcher = NativePoolTasks[Services, Int].prepare(
        Services(
            memory.try_clone(),
            MonotonicClock(),
            MAXCPUProvider[2](contexts^, memory),
            stats.try_clone(),
        )
    )
    var validation_storage = construction.try_clone()
    var disposal_storage = construction.try_clone()
    var disposal_gate = gate.try_clone()

    def validate(
        value: Resource,
    ) {var validation_storage^} -> Effect[Bool, Int, LifeEnv]:
        return Effect[Bool, Int, LifeEnv].leaf[Int, validating, map_memory](
            value.number, validation_storage
        )

    def dispose(
        var value: Resource,
    ) {var disposal_storage^, var disposal_gate^} -> Effect[
        NoneType, Int, LifeEnv
    ]:
        try:
            var cell = (
                disposal_storage.reserve[Disposal]()
                .initialize(Disposal(value^, disposal_gate.try_clone()))
                .share()
            )
            return Effect[NoneType, Int, LifeEnv].pending[
                SharedSlot[Disposal], AwaitDisposal, start_disposal, map_memory
            ](cell^, disposal_storage)
        except error:
            return Effect[NoneType, Int, LifeEnv].refused(error^, map_memory)

    var recipe = Effect[Resource, Int, LifeEnv].pending[
        Int, Creating, creating, map_memory
    ](0, construction)
    var create = (
        memory.reserve[Effect[Resource, Int, LifeEnv]]()
        .initialize(recipe^)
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
    ](memory, launcher^, create^, validate^, dispose^, 1)
    var selected_pool: Optional[Pool[Resource, Int]]
    comptime if prepared:

        def empty(
            index: Int,
        ) raises MemoryError {memory} -> _Entry[Resource, Int]:
            return _Entry[Resource, Int](
                memory.reserve[CleanupRecord[Int]](),
                memory.reserve[CleanupRecord[Int]](),
            )

        var inventory = SlotPool[_Entry[Resource, Int]](
            unsafe_memory=resources^, factory=empty
        )
        selected_pool = Pool[Resource, Int]._prepare_lazy_policy(
            inventory^, memory, policy^
        )
    else:
        selected_pool = Pool[Resource, Int]._prepare_dynamic_policy(
            resources, memory, policy^
        )
    var pool = selected_pool.take()
    var metadata = pool._unsafe_state.try_clone()
    var env = Env(memory.try_clone(), ScopeOwner[Int](suspending_releases=True))
    var acquiring = acquire[Resource, Env, map_memory](pool, construction)
    var cursor = _GraphState[PoolLease[Resource, Int], Int, Env]()
    var acquisition_context = RunContext()
    acquisition_context._wake = _RunWake.prepare(memory)
    var acquired = cursor._unsafe_poll(acquiring, env, acquisition_context)
    while not acquired:
        sleep(0.000001)
        acquired = cursor._unsafe_poll(acquiring, env, acquisition_context)
    var held: PoolLease[Resource, Int]
    try:
        held = acquired.take().take()
    except:
        raise Error("native pool acquisition failed")
    _ = cursor^
    _ = acquisition_context^
    assert_true(held.release().is_clean())
    _ = held^
    _ = acquiring^
    _ = env.owner.close_collect(PrimaryOutcome[Int].succeeded())
    _ = env^
    # Only the last facade owns services; metadata alone cannot keep them alive.
    var task = create_raising_task(release_after_entry(gate, metadata, stats))
    _ = pool^
    var armed, held_resource, retained_pointer, not_finished, native_waiter = (
        task^.wait()
    )
    assert_true(armed)
    assert_true(native_waiter)
    assert_true(held_resource)
    assert_true(retained_pointer)
    assert_true(not_finished)
    assert_true(metadata._unsafe_mut_pointer()[].settled())
    assert_equal(stats.value().disposes.load(), 1)
    assert_equal(stats.value().drops.load(), 1)
    var failure = metadata._unsafe_mut_pointer()[].take_shutdown_reason()
    assert_equal(Bool(failure), cleanup_code != 0)
    if case .some(ref reason) = failure:
        assert_equal(reason.cleanup_count(), 1)
    if failure:
        var details: Optional[Finalization[Int]] = None
        try:
            _ = failure.take().into_primary()
        except report:
            details = report^
        guard case .some(var report) = details^ else:
            raise Error("shutdown cleanup custody missing")
        assert_true(report.primary.is_success())
        var cleanup = report.cleanups.pop()
        assert_equal(
            cleanup.take().visit[Int](
                lambda (value: Int) -> Int: value,
                lambda (value: Defect) -> Int: value.code,
                lambda () -> Int: -1,
                lambda (value: Refusal) -> Int: value.code,
                lambda (value: ProviderFailure) -> Int: value.code,
            ),
            cleanup_code,
        )
    _ = failure^
    _ = metadata^
    _ = gate^
    _ = stats^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)


def main() raises:
    exercise[True](0)
    exercise[True](23)
    exercise[False](0)
    exercise[False](23)
