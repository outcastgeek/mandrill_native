from std.atomic import Atomic
from std.runtime import parallelism_level
from std.time import monotonic, sleep
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_true
from max.gpu.host import DeviceContext
from effect import Effect, HasMemory, ScopeOwner
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.outcome import (
    Outcome,
    FailureReason,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    PrimaryOutcome,
    CleanupRecord,
    CleanupFailure,
    ReadyCleanup,
    classify,
)
from effect.memory.storage import (
    PreparedMemory,
    SharedSlot,
    Reservation,
    MemoryError,
    MemoryPlan,
    Partition,
    RegionKey,
)
from effect.memory.frames import RunFrames
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.max_cpu import (
    MAXCPUProvider,
    EffectFiberOperation,
    fork_effect,
    fork_effect_recipe,
    fork_effect_owned,
    RawEffectFiberOperation,
    HasMAXTaskProvider,
)
from effect.scope import ScopedFiber, ScopeFinalization, HasScope
from effect.scope.owner import OwnedFiber
from effect.concurrent.deferred import SharedExit


@fieldwise_init
struct Gate(Movable):
    var entered: Atomic[Int64]
    var releasing: Atomic[Int64]
    var open: Atomic[Int64]
    var dropped: Atomic[Int64]


@fieldwise_init
struct ChildEnvironment(HasMemory):
    var storage: PreparedMemory
    var gate: SharedSlot[Gate]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def __deinit__(deinit self):
        _ = self.gate._unsafe_mut_pointer()[].dropped.fetch_add(1)
        _ = self.gate^


struct Policy(Copyable, FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return 90 + reason.code

    def interruption(self) -> Int:
        return 91

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return 100 + reason.code

    def defect(self, var reason: Defect) -> Int:
        return 200 + reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return 300 + reason.cleanups.count()


def on_memory(error: MemoryError) -> Int:
    return 90 + error.code


def body(input: Int, mut env: ChildEnvironment) -> Outcome[Int, Int]:
    var gate = env.gate._unsafe_mut_pointer()
    _ = gate[].entered.fetch_add(1)
    while gate[].open.load() == 0:
        sleep(0.000001)
    if input != 0:
        return Outcome[Int, Int].failure(input)
    return Outcome[Int, Int].success(42)


@fieldwise_init
struct Releasing(PendingOperation, UnsafeAuditedCapture):
    comptime A = Int
    comptime E = FailureReason[Int]
    var gate: Optional[SharedSlot[Gate]]
    var slot: Optional[Reservation[CleanupRecord[Int]]]
    var entered: Bool
    var releasing: Bool

    @staticmethod
    def audit_capture():
        # Only typed admitted ownership is retained; the Optional slot has no
        # borrowed payload and the graph cursor owns the operation exclusively.
        require_owned_capture[SharedSlot[Gate]]()
        require_owned_capture[Reservation[CleanupRecord[Int]]]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        if not self.gate:
            return Outcome[Int, Self.E].failure(
                Self.E.refused(Refusal(0, 0, 0, MemoryError.NoSlot))
            )
        var gate = self.gate.value()._unsafe_mut_pointer()
        if not self.entered:
            _ = gate[].entered.fetch_add(1)
            self.entered = True
        if not context.interrupted():
            return None
        if not self.releasing:
            _ = gate[].releasing.fetch_add(1)
            self.releasing = True
        if gate[].open.load() == 0:
            return None
        if not self.slot:
            return Outcome[Int, Self.E].failure(
                Self.E.refused(Refusal(0, 0, 0, MemoryError.NoSlot))
            )
        return Outcome[Int, Self.E].failure(
            Self.E.finalization_failed(
                Finalization(
                    PrimaryOutcome[Int].interrupted(),
                    ReadyCleanup(
                        self.slot.take(), CleanupFailure[Int].failure(66)
                    ),
                )
            )
        )

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(1, "child lost"))


def make_releasing(input: NoneType, mut env: ChildEnvironment) -> Releasing:
    var slot: Optional[Reservation[CleanupRecord[Int]]] = None
    try:
        slot = env.memory().reserve[CleanupRecord[Int]]()
    except:
        pass
    try:
        return Releasing(env.gate.try_clone(), slot^, False, False)
    except:
        return Releasing(None, slot^, False, False)


def wait_entered(gate: SharedSlot[Gate]) -> Bool:
    var deadline = monotonic() + 5_000_000_000
    while (
        gate._unsafe_mut_pointer()[].entered.load() == 0
        and monotonic() < deadline
    ):
        sleep(0.000001)
    return gate._unsafe_mut_pointer()[].entered.load() == 1


__async def open_gate(mut gate: SharedSlot[Gate]) raises -> NoneType:
    gate._unsafe_mut_pointer()[].open.store(1)
    return None


def exercise[
    cleanup: Bool = False, loss: Bool = False, parent_cancel: Bool = False
](memory: PreparedMemory, mut construction: PreparedMemory) raises:
    var slot = memory.reserve[Gate]()
    var gate = (
        slot
        ^.initialize(
            Gate(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
            )
        ).share()
    )
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var provider = MAXCPUProvider[1](contexts^, memory)
    var recipe: Effect[Int, Int, ChildEnvironment]
    comptime if cleanup:
        recipe = Effect[Int, Int, ChildEnvironment].pending_reason[
            NoneType, Releasing, make_releasing, on_memory
        ](None, construction)
    else:
        recipe = Effect[Int, Int, ChildEnvironment].leaf[Int, body, on_memory](
            55, construction
        )
    assert_equal(gate._unsafe_mut_pointer()[].entered.load(), 0)
    var scope = ScopeOwner[Int](suspending_releases=True)
    var context = RunContext()
    var holder: Optional[
        ScopedFiber[
            EffectFiberOperation[Int, ChildEnvironment, Policy, 1],
            origin_of(scope),
        ]
    ]
    var child_environment = ChildEnvironment(
        memory.try_clone(), gate.try_clone()
    )
    try:
        holder = fork_effect[Int, ChildEnvironment, Policy, 1](
            recipe^, child_environment^, provider, scope, context
        )
    except:
        raise Error("Effect fork was refused")
    var fiber = holder.take()
    var entered = wait_entered(gate)
    var pending = not fiber.poll()
    comptime if cleanup:
        comptime if loss:
            gate._unsafe_mut_pointer()[].open.store(1)
            _ = fiber^
            var report = scope.close_collect(PrimaryOutcome[Int].succeeded())
            assert_true(report.has_failures())
            assert_equal(report.cleanups.count(), 2)
        else:
            comptime if parent_cancel:
                context.request_cancel()
            else:
                fiber.request_interrupt()
            var deadline = monotonic() + 5_000_000_000
            while (
                gate._unsafe_mut_pointer()[].releasing.load() == 0
                and monotonic() < deadline
            ):
                sleep(0.000001)
            var received_interruption = (
                gate._unsafe_mut_pointer()[].releasing.load() == 1
            )
            var held = not fiber.poll()
            var still_owned = gate._unsafe_mut_pointer()[].dropped.load() == 0
            # Use the supported native wait entry point for the producer;
            # library work does not assume progress from a sleeping host.
            var producer = create_raising_task(open_gate(gate))
            _ = producer^.wait()
            var producer_progressed = (
                gate._unsafe_mut_pointer()[].open.load() == 1
            )
            gate._unsafe_mut_pointer()[].open.store(1)
            var joined = fiber.join()
            var result = joined.take()
            var code = 0
            try:
                _ = result^.take()
            except reason:
                code = classify[Policy](reason^, Policy())
            assert_true(held)
            assert_true(still_owned)
            assert_true(producer_progressed)
            assert_true(received_interruption)
            assert_equal(code, 301)
    else:
        gate._unsafe_mut_pointer()[].open.store(1)
        var joined = fiber.join()
        var result = joined.take()
        var code = 0
        try:
            _ = result^.take()
        except reason:
            code = classify[Policy](reason^, Policy())
        assert_true(code == 55)
        assert_equal(code, 55)
    assert_true(entered)
    assert_true(pending)
    var report = ScopeFinalization[Int](PrimaryOutcome[Int].succeeded())
    while not scope.poll_close(report, context):
        sleep(0.000001)
    assert_equal(gate._unsafe_mut_pointer()[].dropped.load(), 1)
    assert_true(not provider.is_busy())


@fieldwise_init
struct ParentEnvironment(HasMAXTaskProvider, HasMemory, HasScope):
    comptime E = Int
    comptime task_width = 1
    var storage: PreparedMemory
    var tasks: MAXCPUProvider[1]
    var resources: ScopeOwner[Int]
    var gate: SharedSlot[Gate]
    var factories: SharedSlot[Atomic[Int64]]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def task_provider(ref self) -> ref[self] MAXCPUProvider[1]:
        return self.tasks

    def scope(ref self) -> ref[self] ScopeOwner[Int]:
        return self.resources


def make_child(
    input: Int, parent: ParentEnvironment
) -> Outcome[ChildEnvironment, Int]:
    _ = parent.factories._unsafe_mut_pointer()[].fetch_add(1)
    try:
        return Outcome[ChildEnvironment, Int].success(
            ChildEnvironment(
                parent.storage.try_clone(), parent.gate.try_clone()
            )
        )
    except error:
        return Outcome[ChildEnvironment, Int].failure(on_memory(error))


def shared_value(value: Int) -> Int:
    return value


def shared_failure(reason: FailureReason[Int]) -> Int:
    return -1


def exercise_cold(
    memory: PreparedMemory, mut construction: PreparedMemory
) raises:
    var slot = memory.reserve[Gate]()
    var gate = (
        slot
        ^.initialize(
            Gate(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(1)),
                Atomic(Int64(0)),
            )
        ).share()
    )
    var factories_slot = memory.reserve[Atomic[Int64]]()
    var factories = factories_slot^.initialize(Atomic(Int64(0))).share()
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var env = ParentEnvironment(
        memory.try_clone(),
        MAXCPUProvider[1](contexts^, memory),
        ScopeOwner[Int](suspending_releases=True),
        gate.try_clone(),
        factories.try_clone(),
    )
    var child = Effect[Int, Int, ChildEnvironment].leaf[Int, body, on_memory](
        0, construction
    )
    var cold = fork_effect_recipe[
        Int,
        Int,
        ParentEnvironment,
        ChildEnvironment,
        Policy,
        make_child,
        on_memory,
    ](0, child^, construction)
    assert_equal(factories._unsafe_mut_pointer()[].load(), 0)
    assert_equal(gate._unsafe_mut_pointer()[].entered.load(), 0)
    assert_equal(env.tasks.submitted(), 0)
    for _ in range(2):
        var started = cold.run(env, Policy())
        var failed: Bool
        try:
            var fiber = started^.take()
            var joined = fiber.join()
            if case .some(var result) = joined^:
                try:
                    failed = result^.take() != 42
                except:
                    failed = True
            else:
                failed = True
        except:
            failed = True
        assert_true(not failed)
    assert_equal(factories._unsafe_mut_pointer()[].load(), 2)
    assert_equal(gate._unsafe_mut_pointer()[].entered.load(), 2)
    var extra = cold.run(env, Policy())
    var retained: Optional[SharedExit[Int, Int]] = None
    try:
        var fiber = extra^.take()
        # Wait the selected stream through its supported entry point before
        # observing the child coroutine's immutable completion.
        env.tasks.synchronize()
        var context = RunContext()
        var deadline = monotonic() + 5_000_000_000
        while not retained and monotonic() < deadline:
            retained = fiber.await_exit_shared(context)
            if not retained:
                sleep(0.000001)
    except:
        raise Error("shared cold fork observation failed")
    var report = env.resources.close_collect(PrimaryOutcome[Int].succeeded())
    assert_true(not report.has_failures())
    assert_equal(gate._unsafe_mut_pointer()[].dropped.load(), 3)
    assert_true(Bool(retained))
    assert_equal(retained.value().visit[Int](shared_value, shared_failure), 42)
    var refused = cold.run(env, Policy())
    assert_true(refused.is_failure())
    assert_equal(factories._unsafe_mut_pointer()[].load(), 3)
    assert_equal(env.tasks.submitted(), 3)
    print(
        "cold Effect fork selects parent R scope/provider, constructs owned"
        " child R per run, replays twice and refuses a closed scope before"
        " factory: PASS"
    )


def exercise_raw_owned(
    memory: PreparedMemory, mut construction: PreparedMemory
) raises:
    var slot = memory.reserve[Gate]()
    var gate = (
        slot
        ^.initialize(
            Gate(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(1)),
                Atomic(Int64(0)),
            )
        ).share()
    )
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var provider = MAXCPUProvider[1](contexts^, memory)
    var scope = ScopeOwner[Int](suspending_releases=True)
    var context = RunContext()
    var recipe = Effect[Int, Int, ChildEnvironment].leaf[Int, body, on_memory](
        55, construction
    )
    var child = ChildEnvironment(memory.try_clone(), gate.try_clone())
    var fiber: OwnedFiber[
        RawEffectFiberOperation[Int, Int, ChildEnvironment, 1], Int
    ]
    try:
        fiber = fork_effect_owned[Int, Int, ChildEnvironment, 1](
            recipe^, child^, provider, scope, context
        )
    except:
        raise Error("raw owned Effect fork refused")
    var joined: Optional[Outcome[Int, FailureReason[Int]]]
    try:
        joined = fiber.join()
    except:
        raise Error("raw owned Effect join failed")
    var code = 0
    try:
        _ = joined.take().take()
    except reason:
        try:
            var primary = reason^.into_primary()
            code = primary.visit[Int](
                lambda () -> Int: 0,
                lambda (value: Int) -> Int: value,
                lambda (value: Defect) -> Int: 0,
                lambda () -> Int: 0,
                lambda (value: Refusal) -> Int: 0,
                lambda (value: ProviderFailure) -> Int: 0,
            )
        except:
            code = 0
    assert_equal(code, 55)
    var report = scope.close_collect(PrimaryOutcome[Int].succeeded())
    assert_true(not report.has_failures())
    assert_equal(gate._unsafe_mut_pointer()[].dropped.load(), 1)
    print(
        "owned MAX Effect child exposes raw Expected(55) with no FailurePolicy:"
        " PASS"
    )


struct ForkControls:
    pass


struct ForkApplication:
    pass


struct ForkWork:
    pass


struct ForkCleanup:
    pass


@fieldwise_init
struct SelectedFrames(PendingOperation, UnsafeAuditedCapture):
    comptime A = Int
    comptime E = FailureReason[Int]
    var work: Reservation[Int]
    var cleanup: Reservation[CleanupRecord[Int]]

    @staticmethod
    def audit_capture():
        require_owned_capture[Reservation[Int]]()
        require_owned_capture[Reservation[CleanupRecord[Int]]]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        return Outcome[Int, Self.E].success(42)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(1, "selected frame child lost"))


def make_selected_frames(
    input: NoneType,
    mut env: ChildEnvironment,
    context: RunContext,
) raises MemoryError -> SelectedFrames:
    # The application region has no cells; both authorities must reach MAX's
    # native child context from the caller-selected RunFrames.
    var work = context.work_memory(env.memory()).reserve[Int]()
    var cleanup = context.cleanup_memory(env.memory()).reserve[
        CleanupRecord[Int]
    ]()
    _ = env.gate._unsafe_mut_pointer()[].entered.fetch_add(1)
    return SelectedFrames(work^, cleanup^)


def make_selected_child(
    app: PreparedMemory,
    parent: ParentEnvironment,
) -> Outcome[ChildEnvironment, Int]:
    _ = parent.factories._unsafe_mut_pointer()[].fetch_add(1)
    try:
        return Outcome[ChildEnvironment, Int].success(
            ChildEnvironment(app.try_clone(), parent.gate.try_clone())
        )
    except error:
        return Outcome[ChildEnvironment, Int].failure(on_memory(error))


def exercise_selected_frames() raises:
    var plan = MemoryPlan(8 * 1024 * 1024)
    var controls = plan.partition(Partition[ForkControls](64, 8192))
    var application = plan.partition(Partition[ForkApplication](0, 8192))
    var work_region = plan.partition(Partition[ForkWork](64, 8192))
    var cleanup_region = plan.partition(Partition[ForkCleanup](16, 8192))
    ref memory = controls.select(RegionKey[ForkControls]())
    ref app = application.select(RegionKey[ForkApplication]())
    ref work = work_region.select(RegionKey[ForkWork]())
    ref cleanup = cleanup_region.select(RegionKey[ForkCleanup]())
    var frames = RunFrames(work.try_clone(), cleanup.try_clone())
    var gate = (
        memory.reserve[Gate]()
        .initialize(
            Gate(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(1)),
                Atomic(Int64(0)),
            )
        )
        .share()
    )
    var factories = (
        memory.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var env = ParentEnvironment(
        memory.try_clone(),
        MAXCPUProvider[1](contexts^, memory),
        ScopeOwner[Int](suspending_releases=True),
        gate.try_clone(),
        factories.try_clone(),
    )
    var child = Effect[Int, Int, ChildEnvironment].pending_reason_fallible[
        NoneType, SelectedFrames, make_selected_frames, on_memory
    ](None, memory)
    var recipe = fork_effect_recipe[
        PreparedMemory,
        Int,
        ParentEnvironment,
        ChildEnvironment,
        Policy,
        make_selected_child,
        on_memory,
    ](app.try_clone(), child^, memory)
    var started = recipe.run_with_frames(env, frames, Policy())
    var fiber = started^.take()
    var joined = fiber.join()
    var value = 0
    try:
        value = joined.take().take()
    except:
        raise Error("selected frame child failed")
    assert_equal(value, 42)
    _ = fiber^
    var report = env.resources.close_collect(PrimaryOutcome[Int].succeeded())
    assert_true(not report.has_failures())
    assert_equal(factories.value().load(), 1)
    assert_equal(gate.value().entered.load(), 1)
    assert_equal(gate.value().dropped.load(), 1)
    assert_equal(app.usage().active, 0)
    assert_equal(app.usage().attempts, 0)
    assert_true(work.usage().attempts > 0)
    assert_true(cleanup.usage().attempts > 0)
    assert_equal(work.usage().active, 0)
    assert_equal(cleanup.usage().active, 0)


def main() raises:
    exercise_selected_frames()
    var memory = PreparedMemory(48, 4096)
    var construction = PreparedMemory(16, 4096)
    exercise(memory, construction)
    exercise[True](memory, construction)
    exercise[True, True](memory, construction)
    exercise[True, parent_cancel=True](memory, construction)
    exercise_cold(memory, construction)
    exercise_raw_owned(memory, construction)
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)
    print(
        "Effect fork owns child R through MAX settlement, preserves raw failure"
        " and cleanup, and reports scope owner loss: PASS"
    )
