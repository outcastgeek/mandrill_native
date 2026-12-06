"""Per-tenant requests using ordinary growth and an optional prepared bound."""
from effect.concurrent.partitioned_semaphore import PreparedPartitionedSemaphore
from effect.concurrent.partitioned_effect import PartitionedSemaphore
from effect.concurrent.semaphore import (
    PositiveWeight,
    SemaphoreError,
    SemaphoreMemory,
)
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Defect,
    Refusal,
    ProviderFailure,
    Finalization,
)
from effect.memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    Partition,
)
from effect.runtime.async_run import start_effect


@fieldwise_init
struct Tenant(Movable):
    var id: Int


def tenant_before(left: Tenant, right: Tenant) -> Bool:
    return left.id < right.id


comptime TenantPermits = PartitionedSemaphore[Tenant, tenant_before]
comptime TenantEngine = PreparedPartitionedSemaphore[Tenant, tenant_before]


struct Instances:
    pass


@fieldwise_init
struct Application(HasMemory):
    var work: PreparedMemory
    var states: PreparedMemory
    var indexes: PreparedMemory
    var instances: SemaphoreMemory
    var selected_tenant: Int
    var key_calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work


def provision(
    capacity: PositiveWeight, mut app: Application
) -> Outcome[TenantEngine, SemaphoreError]:
    # This callback runs when make is interpreted, after R is supplied.
    try:
        return Outcome[TenantEngine, SemaphoreError].success(
            TenantEngine.prepare(
                app.states,
                app.indexes,
                app.instances.try_clone(),
                capacity,
                2,
            )
        )
    except error:
        return Outcome[TenantEngine, SemaphoreError].failure(
            SemaphoreError(SemaphoreError.memory_refused, error^)
        )


def choose_tenant(mut app: Application) -> Outcome[Tenant, SemaphoreError]:
    app.key_calls += 1
    return Outcome[Tenant, SemaphoreError].success(Tenant(app.selected_tenant))


struct Errors(FailurePolicy):
    comptime E = SemaphoreError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return Self.E(Self.E.memory_refused, MemoryError(reason.code))

    def interruption(self) -> Self.E:
        return Self.E(Self.E.interrupted, None)

    def defect(self, var reason: Defect) -> Self.E:
        return Self.E(Self.E.driver_lost, None)

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return Self.E(Self.E.driver_lost, None)

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        return Self.E(Self.E.accounting_violation, None)


def main() raises:
    # One physical backing supplies R, ordinary growth, optional prepared
    # inventory, per-tenant queues, recipes and invocation frames.
    var backing = PreparedMemory(128, 65536)
    var plan = MemoryPlan(32768, backing=backing)
    var rows = plan.partition(Partition[Instances](2, 256))
    var one = PositiveWeight(1)
    var instances = SemaphoreMemory.prepare(rows^, backing, one, 2, backing)
    var sealed = plan^.seal()
    var app = Application(
        backing.try_clone(),
        backing.try_clone(),
        backing.try_clone(),
        instances^,
        10,
        0,
    )
    var making = TenantPermits.make[Application](one, backing)
    var tenants = making.run(app, Errors()).take()
    var request = tenants.acquire_with[Application, choose_tenant](one, backing)
    print("Key factories called before interpretation:", app.key_calls)  # 0.
    var first = request.run(app, Errors()).take()

    # The reusable factory reads the current R on each interpretation. Holding
    # tenant 10 does not consume tenant 20's independent permit.
    app.selected_tenant = 20
    var other = request.run(app, Errors()).take()
    print("Independent tenants admitted; factory calls:", app.key_calls)  # 2.

    # Ordinary admission creates another key from R's budget. There is no
    # application-selected partition quota on this path.
    var third = (
        tenants.acquire[Application](Tenant(30), one, backing)
        .run(app, Errors())
        .take()
    )
    print("Third ordinary tenant admitted")
    _ = third^

    # Passing a move-only key makes this recipe affine. Its first run queues
    # behind tenant 10 while tenant 20 remains independently held.
    var queued = tenants.acquire[Application](Tenant(10), one, backing)
    var driver, observer = start_effect(
        Errors(),
        queued^,
        Application(
            backing.try_clone(),
            backing.try_clone(),
            backing.try_clone(),
            app.instances.try_clone(),
            10,
            0,
        ),
    ).take()
    if driver.poll():
        raise Error("same-tenant request should queue")
    _ = first^
    if not driver.poll():
        raise Error("returned permit should admit queued request")
    var ready = observer.poll()
    var next = ready.take().take()
    print("Same-tenant request admitted after prior permit returned")
    _ = next^
    _ = other^
    _ = driver^
    _ = observer^

    var affine = tenants.acquire[Application](Tenant(10), one, backing)
    var held = affine.run(app, Errors()).take()
    _ = held^
    var consumed = False
    try:
        _ = affine.run(app, Errors()).take()
    except error:
        consumed = error.code == SemaphoreError.partition_key_consumed
        print("Moved-key recipe replay refused:", error.code)
    if not consumed:
        raise Error("expected consumed-key refusal")

    # Prune returns idle tenant entries and their instance leases explicitly.
    print(
        "Idle tenants pruned:",
        tenants.prune_idle[Application](backing).run(app, Errors()).take(),
    )
    print(
        "Closed:", tenants.close[Application](backing).run(app, Errors()).take()
    )

    # Optional prepared mode selects a fixed two-partition inventory in R.
    # Its explicit quota is separate from the ordinary mode above.
    var bounded = (
        TenantPermits.make[Application, provision](one, backing)
        .run(app, Errors())
        .take()
    )
    var left = (
        bounded.acquire[Application](Tenant(10), one, backing)
        .run(app, Errors())
        .take()
    )
    var right = (
        bounded.acquire[Application](Tenant(20), one, backing)
        .run(app, Errors())
        .take()
    )
    var refused = False
    try:
        _ = (
            bounded.acquire[Application](Tenant(30), one, backing)
            .run(app, Errors())
            .take()
        )
    except error:
        if case .some(memory) = error.memory:
            refused = (
                error.code == SemaphoreError.memory_refused
                and memory.code == MemoryError.NoSlot
            )
        print("Prepared third tenant refused:", error.code)
    if not refused:
        raise Error("expected prepared partition refusal")
    _ = left^
    _ = right^
    print(
        "Prepared idle tenants pruned:",
        bounded.prune_idle[Application](backing).run(app, Errors()).take(),
    )
    print(
        "Prepared closed:",
        bounded.close[Application](backing).run(app, Errors()).take(),
    )
    _ = sealed
