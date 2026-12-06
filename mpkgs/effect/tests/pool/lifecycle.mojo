"""Lazy resource creation, idle validation and owning-scope disposal."""
from prepared import (
    Controls,
    Frames,
    Recipes,
    Resources,
    Env,
    Errors,
    map_memory,
)
from effect.pool.inspection import (
    PreparedPoolSnapshot,
    PreparedPoolSnapshots,
    exists_idle_prepared,
    exists_idle,
)
from effect.pool.resource import (
    PoolEndStatus,
    PoolCapacity,
    PoolLease,
    make,
    acquire,
    set_capacity,
    discard,
)
from effect.memory.storage import (
    MemoryError,
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    SharedSlot,
)
from effect.core.computation import Effect, HasMemory, _GraphState
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.outcome import (
    Outcome,
    PrimaryOutcome,
    FailureReason,
    Finalization,
    Defect,
    Refusal,
    ProviderFailure,
)
from effect.scope.owner import ScopeOwner, ScopeFinalization
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.async_run import start_effect
from std.atomic import Atomic
from std.testing import assert_equal, assert_true


struct RecoveryResources:
    pass


struct SnapshotSlots:
    pass


struct LostCreateResources:
    pass


struct Stats(Movable):
    var creates: Atomic[Int64]
    var validates: Atomic[Int64]
    var disposes: Atomic[Int64]
    var drops: Atomic[Int64]
    var allow_create: Atomic[Int64]
    var valid: Atomic[Int64]
    var validation_error: Atomic[Int64]
    var disposal_error: Atomic[Int64]
    var allow_dispose: Atomic[Int64]

    def __init__(out self):
        self.creates = Atomic[Int64](0)
        self.validates = Atomic[Int64](0)
        self.disposes = Atomic[Int64](0)
        self.drops = Atomic[Int64](0)
        self.allow_create = Atomic[Int64](0)
        self.valid = Atomic[Int64](1)
        self.validation_error = Atomic[Int64](0)
        self.disposal_error = Atomic[Int64](0)
        self.allow_dispose = Atomic[Int64](1)


@fieldwise_init
struct Resource(Movable):
    var stats: SharedSlot[Stats]
    var number: Int

    def __deinit__(deinit self):
        _ = self.stats._unsafe_mut_pointer()[].drops.fetch_add(1)


@fieldwise_init
struct LifeEnv(HasMemory):
    var memory_owner: PreparedMemory
    var stats: SharedSlot[Stats]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_owner


struct Creating(PendingOperation):
    comptime A = Resource
    comptime E = Int
    var stats: Optional[SharedSlot[Stats]]
    var started: Bool

    def __init__(out self, var stats: Optional[SharedSlot[Stats]]):
        self.stats = stats^
        self.started = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Resource, Int]]:
        guard case .some(stats) = self.stats else:
            return Outcome[Resource, Int].failure(-7)
        var pointer = stats._unsafe_mut_pointer()
        if not self.started:
            _ = pointer[].creates.fetch_add(1)
            self.started = True
        if pointer[].allow_create.load() == 0:
            return None
        try:
            return Outcome[Resource, Int].success(
                Resource(stats.try_clone(), Int(pointer[].creates.load()))
            )
        except _:
            return Outcome[Resource, Int].failure(-7)

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


def creating(value: Int, mut env: LifeEnv) -> Creating:
    try:
        return Creating(env.stats.try_clone())
    except _:
        return Creating(None)


def validating(value: Int, mut env: LifeEnv) -> Outcome[Bool, Int]:
    _ = env.stats._unsafe_mut_pointer()[].validates.fetch_add(1)
    var error = env.stats.value().validation_error.load()
    if error != 0:
        return Outcome[Bool, Int].failure(Int(error))
    return Outcome[Bool, Int].success(env.stats.value().valid.load() != 0)


@fieldwise_init
struct DisposeCell(Movable, UnsafeAuditedCapture):
    var value: Optional[Resource]

    @staticmethod
    def audit_capture():
        require_owned_capture[Resource]()


@fieldwise_init
struct Disposing(PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = Int
    var cell: Optional[SharedSlot[DisposeCell]]

    @staticmethod
    def audit_capture():
        require_owned_capture[Resource]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Int]]:
        guard case .some(cell) = self.cell else:
            return Outcome[NoneType, Int].failure(-7)
        var pointer = cell._unsafe_mut_pointer()
        if case .some(value) = pointer[].value:
            if value.stats.value().allow_dispose.load() == 0:
                return None
            var error = value.stats.value().disposal_error.load()
            _ = value.stats._unsafe_mut_pointer()[].disposes.fetch_add(1)
            _ = pointer[].value.take()
            if error != 0:
                return Outcome[NoneType, Int].failure(Int(error))
        return Outcome[NoneType, Int].success(None)

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


def disposing(cell: SharedSlot[DisposeCell], mut env: LifeEnv) -> Disposing:
    try:
        return Disposing(cell.try_clone())
    except _:
        return Disposing(None)


def number(value: Resource) -> Int:
    return value.number


def main() raises:
    verify_idle_fifo()
    var plan = MemoryPlan(2 * 1024 * 1024)
    var controls = plan.partition(Partition[Controls](64, 4096))
    var frames = plan.partition(Partition[Frames](128, 4096))
    var recipes = plan.partition(Partition[Recipes](48, 4096))
    var resources = plan.partition(Partition[Resources](2, 256, bounded=False))
    var recovery_resources = plan.partition(
        Partition[RecoveryResources](1, 256, bounded=False)
    )
    var lost_resources = plan.partition(
        Partition[LostCreateResources](1, 256, bounded=False)
    )
    ref control_memory = controls.select(RegionKey[Controls]())
    ref frame_memory = frames.select(RegionKey[Frames]())
    ref recipe_memory = recipes.select(RegionKey[Recipes]())
    var stats = control_memory.reserve[Stats]().initialize(Stats()).share()
    var lifecycle_env = LifeEnv(frame_memory.try_clone(), stats.try_clone())
    var create = Effect[Resource, Int, LifeEnv].pending[
        Int, Creating, creating, map_memory
    ](0, recipe_memory)
    var validation_storage = recipe_memory.try_clone()
    var disposal_storage = recipe_memory.try_clone()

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

    var installing = make[
        Resource,
        LifeEnv,
        Env,
        Resources,
        type_of(validate),
        type_of(dispose),
        map_memory,
    ](
        resources^,
        control_memory,
        lifecycle_env^,
        create^,
        validate^,
        dispose^,
        recipe_memory,
    )
    var validation_storage_b = recipe_memory.try_clone()
    var disposal_storage_b = recipe_memory.try_clone()

    def validate_recovery(
        value: Resource,
    ) {var validation_storage_b^} -> Effect[Bool, Int, LifeEnv]:
        try:
            var memory = validation_storage_b.try_clone()
            return Effect[Bool, Int, LifeEnv].leaf[Int, validating, map_memory](
                value.number, memory
            )
        except error:
            return Effect[Bool, Int, LifeEnv].refused(error^, map_memory)

    def dispose_recovery(
        var value: Resource,
    ) {var disposal_storage_b^} -> Effect[NoneType, Int, LifeEnv]:
        try:
            var memory = disposal_storage_b.try_clone()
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

    var create_b = Effect[Resource, Int, LifeEnv].pending[
        Int, Creating, creating, map_memory
    ](0, recipe_memory)
    var installing_b = make[
        Resource,
        LifeEnv,
        Env,
        RecoveryResources,
        type_of(validate_recovery),
        type_of(dispose_recovery),
        map_memory,
    ](
        recovery_resources^,
        control_memory,
        LifeEnv(frame_memory.try_clone(), stats.try_clone()),
        create_b^,
        validate_recovery^,
        dispose_recovery^,
        recipe_memory,
    )
    var validation_storage_c = recipe_memory.try_clone()
    var disposal_storage_c = recipe_memory.try_clone()

    def validate_lost(
        value: Resource,
    ) {var validation_storage_c^} -> Effect[Bool, Int, LifeEnv]:
        try:
            var memory = validation_storage_c.try_clone()
            return Effect[Bool, Int, LifeEnv].leaf[Int, validating, map_memory](
                value.number, memory
            )
        except error:
            return Effect[Bool, Int, LifeEnv].refused(error^, map_memory)

    def dispose_lost(
        var value: Resource,
    ) {var disposal_storage_c^} -> Effect[NoneType, Int, LifeEnv]:
        try:
            var memory = disposal_storage_c.try_clone()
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

    var create_c = Effect[Resource, Int, LifeEnv].pending[
        Int, Creating, creating, map_memory
    ](0, recipe_memory)
    var installing_c = make[
        Resource,
        LifeEnv,
        Env,
        LostCreateResources,
        type_of(validate_lost),
        type_of(dispose_lost),
        map_memory,
    ](
        lost_resources^,
        control_memory,
        LifeEnv(frame_memory.try_clone(), stats.try_clone()),
        create_c^,
        validate_lost^,
        dispose_lost^,
        recipe_memory,
    )
    var env = Env(
        frame_memory.try_clone(), ScopeOwner[Int](suspending_releases=True)
    )
    var sealed = plan^.seal()
    assert_equal(stats.value().creates.load(), 0)
    var pool = installing.run(env, Errors()).take()
    assert_equal(stats.value().creates.load(), 0)
    var resizing = set_capacity[Resource, Int, Env, map_memory](
        pool, 1, recipe_memory
    )
    _ = resizing.run(env, Errors()).take()
    assert_equal(pool.capacity(), 1)
    var oversized = set_capacity[Resource, Int, Env, map_memory](
        pool, 3, recipe_memory
    )
    var capacity_refused = False
    try:
        _ = oversized.run(env, Errors()).take()
    except error:
        assert_equal(error, MemoryError.CapacityExceeded)
        capacity_refused = True
    assert_true(capacity_refused)
    assert_equal(pool.capacity(), 1)
    var unbounded_change = set_capacity[Resource, Int, Env, map_memory](
        pool, PoolCapacity.unbounded(), recipe_memory
    )
    capacity_refused = False
    try:
        _ = unbounded_change.run(env, Errors()).take()
    except error:
        assert_equal(error, MemoryError.CapacityExceeded)
        capacity_refused = True
    assert_true(capacity_refused)
    assert_equal(pool.capacity_policy().bound.or_else(-1), 1)
    var recipe = acquire[Resource, Env, map_memory](pool, recipe_memory)
    var cursor = _GraphState[PoolLease[Resource, Int], Int, Env]()
    var run_context = RunContext()
    assert_true(not cursor._unsafe_poll(recipe, env, run_context))
    assert_equal(stats.value().creates.load(), 1)
    stats._unsafe_mut_pointer()[].allow_create.store(1)
    var completed = cursor._unsafe_poll(recipe, env, run_context)
    assert_true(Bool(completed))
    var lease: PoolLease[Resource, Int]
    try:
        lease = completed.take().take()
    except _:
        raise Error("pool acquisition failed")
    assert_equal(lease.with_value(number).or_else(-1), 1)
    var first_waiter = _GraphState[PoolLease[Resource, Int], Int, Env]()
    var second_waiter = _GraphState[PoolLease[Resource, Int], Int, Env]()
    assert_true(not first_waiter._unsafe_poll(recipe, env, run_context))
    assert_true(not second_waiter._unsafe_poll(recipe, env, run_context))
    assert_equal(pool.waiting(), 2)
    assert_equal(pool.active(), 1)
    assert_true(lease.release().is_clean())
    # A later waiter cannot take an available resource before the FIFO head.
    assert_true(not second_waiter._unsafe_poll(recipe, env, run_context))
    var first_ready = first_waiter._unsafe_poll(recipe, env, run_context)
    var first_lease: PoolLease[Resource, Int]
    try:
        first_lease = first_ready.take().take()
    except _:
        raise Error("first queued acquisition failed")
    assert_equal(pool.waiting(), 1)
    assert_true(first_lease.release().is_clean())
    var second_ready = second_waiter._unsafe_poll(recipe, env, run_context)
    var second_lease: PoolLease[Resource, Int]
    try:
        second_lease = second_ready.take().take()
    except _:
        raise Error("second queued acquisition failed")
    assert_equal(pool.waiting(), 0)
    var cancelled_waiter = _GraphState[PoolLease[Resource, Int], Int, Env]()
    var cancellation = RunContext()
    assert_true(not cancelled_waiter._unsafe_poll(recipe, env, cancellation))
    assert_equal(pool.waiting(), 1)
    cancellation.request_cancel()
    var cancelled = cancelled_waiter._unsafe_poll(recipe, env, cancellation)
    assert_true(Bool(cancelled))
    var interrupted = False
    try:
        _ = cancelled.take().take()
    except reason:
        interrupted = reason.is_interrupted()
    assert_true(interrupted)
    assert_equal(pool.waiting(), 0)
    assert_equal(pool.active(), 1)
    assert_true(second_lease.release().is_clean())
    assert_equal(stats.value().creates.load(), 1)
    var again_recipe = acquire[Resource, Env, map_memory](pool, recipe_memory)
    var again = again_recipe.run(env, Errors()).take()
    assert_equal(again.with_value(number).or_else(-1), 1)
    assert_equal(stats.value().creates.load(), 1)
    assert_equal(stats.value().validates.load(), 3)
    assert_true(again.release().is_clean())
    stats._unsafe_mut_pointer()[].valid.store(0)
    var replacement = again_recipe.run(env, Errors()).take()
    assert_equal(replacement.with_value(number).or_else(-1), 2)
    assert_equal(stats.value().disposes.load(), 1)
    assert_true(replacement.release().is_clean())
    stats._unsafe_mut_pointer()[].validation_error.store(17)
    stats._unsafe_mut_pointer()[].disposal_error.store(19)
    var failed_cursor = _GraphState[PoolLease[Resource, Int], Int, Env]()
    var failed_exit = failed_cursor._unsafe_poll(again_recipe, env, run_context)
    assert_true(Bool(failed_exit))
    var reason: Optional[FailureReason[Int]] = None
    try:
        _ = failed_exit.take().take()
    except failure:
        reason = failure^
    assert_true(Bool(reason))
    assert_equal(reason.value().cleanup_count(), 1)
    var compound: Optional[Finalization[Int]] = None
    try:
        _ = reason.take().into_primary()
    except details:
        compound = details^
    assert_true(Bool(compound))
    var details = compound.take()
    var primary = details.primary.visit[Int](
        lambda () -> Int: 0,
        lambda (value: Int) -> Int: value,
        lambda (value: Defect) -> Int: value.code,
        lambda () -> Int: -1,
        lambda (value: Refusal) -> Int: value.code,
        lambda (value: ProviderFailure) -> Int: value.code,
    )
    var cleanup = details.cleanups.pop()
    var cleanup_code = cleanup.take().visit[Int](
        lambda (value: Int) -> Int: value,
        lambda (value: Defect) -> Int: value.code,
        lambda () -> Int: -1,
        lambda (value: Refusal) -> Int: value.code,
        lambda (value: ProviderFailure) -> Int: value.code,
    )
    assert_equal(primary, 17)
    assert_equal(cleanup_code, 19)
    assert_equal(pool.size(), 0)
    assert_equal(pool.active(), 0)
    stats._unsafe_mut_pointer()[].validation_error.store(0)
    stats._unsafe_mut_pointer()[].disposal_error.store(0)
    stats._unsafe_mut_pointer()[].valid.store(1)
    stats._unsafe_mut_pointer()[].allow_create.store(0)
    var cancelling_create = _GraphState[PoolLease[Resource, Int], Int, Env]()
    var cancelling_context = RunContext()
    assert_true(
        not cancelling_create._unsafe_poll(
            again_recipe, env, cancelling_context
        )
    )
    assert_equal(stats.value().creates.load(), 3)
    cancelling_context.request_cancel()
    assert_true(
        not cancelling_create._unsafe_poll(
            again_recipe, env, cancelling_context
        )
    )
    assert_equal(stats.value().drops.load(), 2)
    stats._unsafe_mut_pointer()[].allow_create.store(1)
    var interrupted_create = cancelling_create._unsafe_poll(
        again_recipe, env, cancelling_context
    )
    assert_true(Bool(interrupted_create))
    var creation_interrupted = False
    try:
        _ = interrupted_create.take().take()
    except failure:
        creation_interrupted = failure.is_interrupted()
    assert_true(creation_interrupted)
    assert_equal(stats.value().disposes.load(), 3)
    assert_equal(stats.value().drops.load(), 3)
    assert_equal(pool.active(), 0)
    var final = again_recipe.run(env, Errors()).take()
    assert_equal(final.with_value(number).or_else(-1), 4)
    var discarded_alias = final.try_clone()
    var discarding = discard[Resource, Int, Env, map_memory](
        final, recipe_memory
    )
    assert_true(discarding.run(env, Errors()).take().is_clean())
    assert_true(not discarded_alias.is_open())
    assert_equal(pool.size(), 0)
    assert_equal(pool.active(), 0)
    var after_discard = again_recipe.run(env, Errors()).take()
    assert_equal(after_discard.with_value(number).or_else(-1), 5)
    assert_true(after_discard.release().is_clean())
    stats._unsafe_mut_pointer()[].allow_dispose.store(0)
    var context = RunContext()
    var report = ScopeFinalization[Int](PrimaryOutcome[Int].succeeded())
    assert_true(not env.owner.poll_close(report, context))
    assert_equal(stats.value().disposes.load(), 4)
    assert_equal(stats.value().drops.load(), 4)
    stats._unsafe_mut_pointer()[].allow_dispose.store(1)
    while not env.owner.poll_close(report, context):
        pass
    assert_equal(stats.value().disposes.load(), 5)
    assert_equal(stats.value().drops.load(), 5)
    assert_equal(report.cleanups.count(), 0)
    assert_true(pool.is_closed())
    assert_equal(pool.active(), 0)
    var recovery_env = Env(
        frame_memory.try_clone(), ScopeOwner[Int](suspending_releases=True)
    )
    var recovery_pool = installing_b.run(recovery_env, Errors()).take()
    var recovery_recipe = acquire[Resource, Env, map_memory](
        recovery_pool, recipe_memory
    )
    var recovery_lease = recovery_recipe.run(recovery_env, Errors()).take()
    var recovering = recovery_pool.shutdown_operation()
    assert_true(not recovering.poll(context))
    stats._unsafe_mut_pointer()[].allow_dispose.store(0)
    stats._unsafe_mut_pointer()[].disposal_error.store(23)
    assert_true(recovery_lease.release().is_pending())
    var lost = recovery_env.owner.close_collect(PrimaryOutcome[Int].succeeded())
    assert_equal(lost.cleanups.count(), 2)
    assert_equal(stats.value().disposes.load(), 5)
    assert_equal(stats.value().drops.load(), 5)
    assert_equal(recovery_pool.active(), 1)
    assert_true(not recovering.poll(context))
    stats._unsafe_mut_pointer()[].allow_dispose.store(1)
    var recovered = recovering.poll(context)
    while not recovered:
        recovered = recovering.poll(context)
    var recovered_status: PoolEndStatus
    try:
        recovered_status = recovered.take().take()
    except _:
        raise Error("recovery observer unexpectedly failed")
    assert_true(not recovered_status.is_clean())
    assert_equal(recovery_pool.active(), 0)
    assert_equal(stats.value().disposes.load(), 6)
    assert_equal(stats.value().drops.load(), 6)
    var retained_reason = (
        recovery_pool._unsafe_state._unsafe_mut_pointer()[].take_shutdown_reason()
    )
    _ = recovery_pool^
    assert_true(Bool(retained_reason))
    assert_equal(retained_reason.value().cleanup_count(), 1)
    var recovered_details: Optional[Finalization[Int]] = None
    try:
        _ = retained_reason.take().into_primary()
    except details:
        recovered_details = details^
    var retained_details = recovered_details.take()
    var actual_failure = retained_details.cleanups.pop()
    assert_equal(
        actual_failure.take().visit[Int](
            lambda (value: Int) -> Int: value,
            lambda (value: Defect) -> Int: value.code,
            lambda () -> Int: -1,
            lambda (value: Refusal) -> Int: value.code,
            lambda (value: ProviderFailure) -> Int: value.code,
        ),
        23,
    )
    stats._unsafe_mut_pointer()[].allow_create.store(0)
    stats._unsafe_mut_pointer()[].disposal_error.store(0)
    var lost_env = Env(
        frame_memory.try_clone(), ScopeOwner[Int](suspending_releases=True)
    )
    var lost_pool = installing_c.run(lost_env, Errors()).take()
    var lost_recipe = acquire[Resource, Env, map_memory](
        lost_pool, recipe_memory
    )
    var lost_cursor = _GraphState[PoolLease[Resource, Int], Int, Env]()
    var lost_context = RunContext()
    assert_true(
        not lost_cursor._unsafe_poll(lost_recipe, lost_env, lost_context)
    )
    assert_equal(stats.value().creates.load(), 7)
    var abandoned_create = lost_cursor._unsafe_settle_driver_loss(
        lost_recipe, lost_env
    )
    assert_true(Bool(abandoned_create))
    var drain_create = lost_pool.shutdown_operation()
    assert_true(not drain_create.poll(context))
    assert_equal(stats.value().drops.load(), 6)
    stats._unsafe_mut_pointer()[].allow_create.store(1)
    var drained_create = drain_create.poll(context)
    while not drained_create:
        drained_create = drain_create.poll(context)
    var ended_create: PoolEndStatus
    try:
        ended_create = drained_create.take().take()
    except _:
        raise Error("lost creation recovery observer failed")
    assert_true(not ended_create.is_clean())
    assert_equal(lost_pool.active(), 0)
    assert_equal(stats.value().disposes.load(), 7)
    assert_equal(stats.value().drops.load(), 7)
    _ = lost_env.owner.close_collect(PrimaryOutcome[Int].succeeded())
    _ = sealed
    print(
        "lazy pool: creation suspends, idle validation replaces, owning scope"
        " disposes"
    )


def matches_second(value: Resource) -> Bool:
    _ = value.stats._unsafe_mut_pointer()[].validates.fetch_add(1)
    return value.number == 2


def verify_idle_fifo() raises:
    # Return the higher-index physical slot first: idle order must follow the
    # return history, rather than the fixed inventory's lowest vacant index.
    var plan = MemoryPlan(1024 * 1024)
    var controls = plan.partition(Partition[Controls](32, 4096))
    var frames = plan.partition(Partition[Frames](64, 4096))
    var recipes = plan.partition(Partition[Recipes](16, 4096))
    var resources = plan.partition(Partition[Resources](2, 256, bounded=False))
    var snapshot_region = plan.partition(
        Partition[SnapshotSlots](1, 256, bounded=False)
    )
    ref memory = controls.select(RegionKey[Controls]())
    ref execution = frames.select(RegionKey[Frames]())
    ref construction = recipes.select(RegionKey[Recipes]())
    var snapshots = PreparedPoolSnapshots[Resource, Int].prepare(
        snapshot_region^, memory, 2
    )
    assert_true(PreparedPoolSnapshots[Resource, Int].storage_bytes(1, 2) > 0)
    var stats = memory.reserve[Stats]().initialize(Stats()).share()
    stats._unsafe_mut_pointer()[].allow_create.store(1)
    var create = Effect[Resource, Int, LifeEnv].pending[
        Int, Creating, creating, map_memory
    ](0, construction)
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

    var installing = make[
        Resource,
        LifeEnv,
        Env,
        Resources,
        type_of(validate),
        type_of(dispose),
        map_memory,
    ](
        resources^,
        memory,
        LifeEnv(execution.try_clone(), stats.try_clone()),
        create^,
        validate^,
        dispose^,
        construction,
    )
    var env = Env(
        execution.try_clone(), ScopeOwner[Int](suspending_releases=True)
    )
    var sealed = plan^.seal()
    var pool = installing.run(env, Errors()).take()
    var acquiring = acquire[Resource, Env, map_memory](pool, construction)
    var first = acquiring.run(env, Errors()).take()
    var second = acquiring.run(env, Errors()).take()
    assert_equal(first.with_value(number).or_else(-1), 1)
    assert_equal(second.with_value(number).or_else(-1), 2)
    assert_true(second.release().is_clean())
    assert_true(first.release().is_clean())
    var too_small = PreparedPoolSnapshot[Resource, Int](memory, 1)
    var refused = False
    try:
        _ = too_small.inspect(pool, matches_second)
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    assert_equal(stats.value().validates.load(), 0)
    var snapshot = PreparedPoolSnapshot[Resource, Int](memory, 2)
    var inspecting = exists_idle_prepared[
        Resource, Int, Env, type_of(matches_second), map_memory
    ](pool, snapshot^, matches_second, construction)
    assert_true(inspecting.run(env, Errors()).take())
    assert_true(inspecting.run(env, Errors()).take())
    assert_equal(stats.value().validates.load(), 2)
    assert_equal(pool.active(), 0)
    var nested_refused = False

    def inspect_nested(
        value: Resource,
    ) {snapshots, pool, mut nested_refused} -> Bool:
        try:
            _ = snapshots.inspect(pool, matches_second)
        except error:
            nested_refused = error.code == MemoryError.NoSlot
        return value.number == 2

    assert_true(snapshots.inspect(pool, inspect_nested))
    assert_true(nested_refused)
    var pooled_inspection = exists_idle_prepared[
        Resource, Int, Env, type_of(matches_second), map_memory
    ](pool, snapshots, matches_second, construction)
    assert_true(pooled_inspection.run(env, Errors()).take())
    var ordinary_inspection = exists_idle[
        Resource, Int, Env, type_of(matches_second), map_memory
    ](pool, matches_second, construction)
    assert_true(ordinary_inspection.run(env, Errors()).take())
    assert_equal(pool.active(), 0)
    var older = acquiring.run(env, Errors()).take()
    var newer = acquiring.run(env, Errors()).take()
    assert_equal(older.with_value(number).or_else(-1), 2)
    assert_equal(newer.with_value(number).or_else(-1), 1)
    assert_true(older.release().is_clean())
    assert_true(newer.release().is_clean())
    # Closing the whole backing must not destroy idle resources behind the
    # facade. Its retained entry owners survive until configured disposal is
    # attempted; closed recipe R is then an explicit cleanup refusal.
    sealed.close()
    assert_equal(stats.value().drops.load(), 0)
    assert_equal(stats.value().disposes.load(), 0)
    var report = ScopeFinalization[Int](PrimaryOutcome[Int].succeeded())
    var context = RunContext()
    while not env.owner.poll_close(report, context):
        pass
    assert_true(report.has_failures())
    assert_equal(stats.value().disposes.load(), 0)
    assert_equal(stats.value().drops.load(), 2)
    assert_equal(pool.active(), 0)
    _ = sealed
