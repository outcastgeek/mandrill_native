"""One application region supplies a scoped timer and two MAX worker lanes."""

from max.gpu.host import DeviceContext
from std.atomic import Atomic
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_false, assert_true
from std.time import monotonic, sleep

from effect import (
    Effect,
    EffectOperation,
    RunDriver,
    RunObserver,
    observe_run,
    start_effect,
    prepared,
    Exit,
    HasMemory,
    Layer,
    provide_layer,
    MAXCPUProvider,
    HasMAXCPUProvider,
    parallel_pending_effect,
    empty_cleanup,
    ProgramAllocator,
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionKey,
    Reservation,
    SharedSlot,
    SlotLease,
    Defect,
    FailurePolicy,
    FailureReason,
    Finalization,
    Outcome,
    ProviderFailure,
    Refusal,
    RunContext,
    Duration,
    ScopeOwner,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.time import ClockTick, HasPreparedClock, PreparedClock, sleep_tick
from effect.runtime import (
    CancellationView,
    ParallelJob,
    ParallelReport,
    TaskStatus,
)


@fieldwise_init
struct Signals(Movable, UnsafeAuditedCapture):
    var entered: Atomic[Int64]
    var finished: Atomic[Int64]
    var release: Atomic[Int64]
    var closed: Atomic[Int64]

    @staticmethod
    def audit_capture():
        # The fixture stores only inline Int64 counters. The surrounding
        # SharedSlot keeps the whole initialized record alive for each job.
        pass


@fieldwise_init
struct Application(HasMemory):
    var region: PreparedMemory
    var receipts: PreparedMemory
    var clock: PreparedClock
    var signals: SharedSlot[Signals]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.region


@fieldwise_init
struct Services(HasMAXCPUProvider, HasMemory, HasPreparedClock):
    comptime cpu_width = 2

    var application: Application
    var workers: MAXCPUProvider[2]
    var total: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.application.region

    def wait_clock(ref self) -> ref[self] PreparedClock:
        return self.application.clock

    def cpu_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.workers


struct Errors(Copyable, FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return reason.code

    def interruption(self) -> Int:
        return 91

    def defect(self, var reason: Defect) -> Int:
        return 200 + reason.code

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return 100 + reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return 300


def on_memory(error: MemoryError) -> Int:
    return error.code


def wrong_region() -> Int:
    return 301


@fieldwise_init
struct Resource(Movable):
    var signals: SharedSlot[Signals]
    var number: Int
    var position: Int64


def open_resource(
    signals: SharedSlot[Signals], number: Int, position: Int64
) raises FailureReason[Int] -> Resource:
    try:
        return Resource(signals.try_clone(), number, position)
    except error:
        raise FailureReason[Int].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


def close_resource(var resource: Resource) raises FailureReason[Int]:
    var shared = resource.signals._unsafe_mut_pointer()
    shared[].closed.store(shared[].closed.load() * 10 + resource.position)
    _ = resource^


def read(resource: Resource) -> Int:
    return resource.number


def build_services(
    unused: NoneType,
    mut scope: ScopeOwner[Int],
    mut input: Application,
    mut context: RunContext,
) -> Exit[Services, Int]:
    var contexts: Array[DeviceContext.CPU, 2]
    try:
        contexts = [DeviceContext.CPU(api="cpu"), DeviceContext.CPU(api="cpu")]
    except:
        return Exit[Services, Int].failure(
            FailureReason[Int].provider_failed(ProviderFailure(1, 1))
        )
    var clock: PreparedClock
    try:
        clock = input.clock.try_clone()
    except error:
        return Exit[Services, Int].failure(
            FailureReason[Int].defected(
                Defect(error.code, "clock retention failed")
            )
        )
    var region: PreparedMemory
    var receipts: PreparedMemory
    var signals: SharedSlot[Signals]
    var workers: MAXCPUProvider[2]
    try:
        region = input.region.try_clone()
        receipts = input.receipts.try_clone()
        signals = input.signals.try_clone()
        workers = MAXCPUProvider[2](contexts^, input.region)
    except error:
        return Exit[Services, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )

    def open_left() raises FailureReason[Int] {input} -> Resource:
        return open_resource(input.signals, 19, 1)

    def open_right() raises FailureReason[Int] {input} -> Resource:
        return open_resource(input.signals, 23, 2)

    try:
        var left = scope.acquire_reason(input.region, open_left, close_resource)
        var first = left.with_value(read).or_else(0)
        _ = left^
        var right = scope.acquire_reason(
            input.region, open_right, close_resource
        )
        var second = right.with_value(read).or_else(0)
        return Exit[Services, Int].success(
            Services(
                Application(region^, receipts^, clock^, signals^),
                workers^,
                first + second,
            )
        )
    except reason:
        return Exit[Services, Int].failure(reason^)


@fieldwise_init
struct Job(ParallelJob):
    var signals: SharedSlot[Signals]
    var lane: Int64
    var answer: Int

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        var shared = self.signals._unsafe_mut_pointer()
        _ = shared[].entered.fetch_add(1)
        # Lane 1 can finish before lane 0 even though both started together.
        while shared[].release.load() < Int64(2) - self.lane:
            sleep(0.000001)
        _ = shared[].finished.fetch_add(1)
        return .interrupted if cancellation.is_requested() else .success


def prepare(
    unused: NoneType, mut services: Services
) -> Outcome[SlotLease[Array[Job, 2]], Int]:
    try:
        var slot = services.memory().reserve[Array[Job, 2]]()
        var jobs: Array[Job, 2] = [
            Job(services.application.signals.try_clone(), 0, services.total),
            Job(
                services.application.signals.try_clone(), 1, services.total + 1
            ),
        ]
        return Outcome[SlotLease[Array[Job, 2]], Int].success(
            slot^.initialize(jobs^)
        )
    except error:
        return Outcome[SlotLease[Array[Job, 2]], Int].failure(error.code)


def collect(
    var jobs: SlotLease[Array[Job, 2]], report: ParallelReport
) -> Outcome[Int, Int]:
    if report.status != .success:
        return Outcome[Int, Int].failure(302)
    return Outcome[Int, Int].success(
        jobs.value()[0].answer * 100 + jobs.value()[1].answer
    )


def after_tick(
    var tick: ClockTick, mut services: Services
) -> Effect[Int, Int, Services]:
    _ = tick^
    return parallel_pending_effect[
        NoneType,
        Job,
        Int,
        Errors,
        Services,
        2,
        prepare,
        collect,
        empty_cleanup[Job, Int, 2],
        on_memory,
    ](None, Errors(), services.memory())


comptime slots = 64
comptime Receipt = SlotLease[Int]
comptime ReceiptObserver = RunObserver[Receipt, Int]
comptime ReceiptDriver = RunDriver[
    EffectOperation[Receipt, Application, Errors]
]


@fieldwise_init
struct Settlement:
    var work_pending: Bool
    var overlapped: Bool
    var resources_held: Bool
    var result_pending: Bool
    var cancellation_pending: Bool
    var out_of_order: Bool
    var settled: Bool


struct WorkRegion:
    pass


struct DeliveryRegion:
    pass


def store_receipt(total: Int, mut services: Services) -> Exit[Receipt, Int]:
    try:
        var storage = services.application.receipts.reserve[Int]()
        return Exit[Receipt, Int].success(storage^.initialize(total))
    except error:
        return Exit[Receipt, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


def deliver(
    var total: Int, mut services: Services
) -> Effect[Receipt, Int, Services]:
    return Effect[Receipt, Int, Services].leaf_reason[
        Int, store_receipt, on_memory
    ](total, services.memory())


def retained_tick(
    var tick: ClockTick, mut services: Services
) -> Outcome[ClockTick, Int]:
    return Outcome[ClockTick, Int].success(tick^)


def after_tick_dsl(
    var tick: ClockTick, mut services: Services
) -> Effect[Receipt, Int, Services]:
    comptime plan = prepared[factory=after_tick]()
    return plan.bind_effect[next_step=deliver]().bind_input_once[on_memory](
        tick^, services.memory()
    )


def receipt_recipe[
    use_dsl: Bool = False
](mut region: PreparedMemory) -> Effect[Receipt, Int, Application]:
    var layer = Layer[Application, Int, Services].make_context[
        build=build_services, on_memory=on_memory
    ](None, region)
    var timer = sleep_tick[Services, Int, on_memory](Duration(1), region)
    var body: Effect[Receipt, Int, Services]
    comptime if use_dsl:
        body = timer^.bind[Receipt, after_tick_dsl, on_memory](region)
    else:
        var compute = timer^.bind[Int, after_tick, on_memory](region)
        body = compute^.bind[Receipt, deliver, on_memory](region)
    return provide_layer[
        Receipt, Int, Application, Services, on_memory, wrong_region
    ](layer^, body^, region)


def exercise[
    hold_in_observer: Bool = False
](
    region: PreparedMemory,
    receipts: PreparedMemory,
    var program: Effect[Receipt, Int, Application],
    baseline: Int,
    cancelled: Bool,
    exhaust_after_timer: Bool = False,
    exhaust_delivery: Bool = False,
) raises -> Optional[ReceiptObserver]:
    var slot = region.reserve[Signals]()
    var signals = (
        slot
        ^.initialize(
            Signals(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
            )
        ).share()
    )
    var clock = PreparedClock(region)
    var application = Application(
        region.try_clone(),
        receipts.try_clone(),
        clock.try_clone(),
        signals.try_clone(),
    )
    assert_equal(clock.pending(), 0)

    var admitted = start_effect(Errors(), program^, application^)
    var running: Tuple[
        RunDriver[EffectOperation[Receipt, Application, Errors]],
        RunObserver[Receipt, Int],
    ]
    try:
        running = admitted^.take()
    except error:
        raise Error("integrated run could not be admitted")
    var driver, observer = running^
    assert_false(driver.poll())
    assert_equal(clock.pending(), 1)
    var shared = signals._unsafe_mut_pointer()
    assert_equal(shared[].entered.load(), 0)
    assert_equal(shared[].closed.load(), 0)

    var advance = clock.advance(region, Duration(1))
    var advance_waited = not advance.poll()
    var held = Array[Optional[Reservation[Int]], slots](
        fill_with=lambda (index: Int) -> Optional[Reservation[Int]]: None
    )
    var injected = 0
    if exhaust_after_timer:
        for index in range(slots):
            try:
                held[index] = region.reserve[Int]()
            except error:
                injected = error.code
                break
    var delivery_before = receipts.usage()
    var occupied_receipts = delivery_before.active
    assert_equal(occupied_receipts, Int(exhaust_delivery))
    var delivery_refusals = receipts.usage().rejected(MemoryError.NoSlot)
    var observed: Optional[Outcome[Receipt, Int]] = None
    var registered = True
    var checks: Settlement
    comptime if hold_in_observer:
        checks = settle_workers(
            driver, observer, signals, cancelled, exhaust_after_timer
        )
        _ = driver^
    else:
        var task = create_raising_task(observe_run(observer))
        registered = False
        var deadline = monotonic() + 5_000_000_000
        while not registered and monotonic() < deadline:
            registered = observer.is_waiting()
            if not registered:
                sleep(0.000001)
        checks = settle_workers(
            driver, observer, signals, cancelled, exhaust_after_timer
        )
        _ = driver^
        observed = task^.wait()

    assert_true(checks.settled)
    assert_true(advance_waited)
    assert_true(advance.poll())
    assert_true(registered)
    if exhaust_after_timer:
        assert_equal(injected, MemoryError.NoSlot)
        assert_equal(shared[].entered.load(), 0)
        assert_equal(shared[].finished.load(), 0)
    else:
        assert_true(checks.work_pending)
        assert_true(checks.overlapped)
        assert_true(checks.out_of_order)
        assert_true(checks.resources_held)
        assert_true(checks.result_pending)
        assert_true(checks.cancellation_pending)
        assert_equal(shared[].finished.load(), 2)
    assert_equal(shared[].closed.load(), 21)
    assert_equal(observer.publication_count(), 1)
    _ = advance^
    _ = clock^
    _ = signals^
    _ = held^
    comptime if hold_in_observer:
        assert_true(observer.is_ready())
        assert_equal(receipts.usage().active, 1)
        # The retained completion record is the observer's sole work cell.
        assert_equal(region.usage().active, baseline + 1)
        return observer^
    _ = observer^
    if case .some(var result) = observed^:
        var answer = 0
        var failure = 0
        var delivery_active = 0
        try:
            var delivered = result^.take()
            answer = delivered.value()
            delivery_active = receipts.usage().active
            _ = delivered^
        except error:
            failure = error
        if exhaust_after_timer:
            assert_equal(failure, MemoryError.NoSlot)
        elif exhaust_delivery:
            assert_equal(failure, MemoryError.NoSlot)
            assert_equal(
                receipts.usage().rejected(MemoryError.NoSlot),
                delivery_refusals + 1,
            )
        elif cancelled:
            assert_equal(failure, 91)
            assert_equal(receipts.usage().attempts, delivery_before.attempts)
        else:
            assert_equal(failure, 0)
            assert_equal(answer, 4243)
            assert_equal(delivery_active, 1)
    else:
        raise Error("integrated native observer lost its result")

    assert_equal(region.usage().active, baseline)
    assert_equal(receipts.usage().active, occupied_receipts)
    return None


def settle_workers(
    mut driver: ReceiptDriver,
    observer: ReceiptObserver,
    signals: SharedSlot[Signals],
    cancelled: Bool,
    exhaust_after_timer: Bool,
) -> Settlement:
    var shared = signals._unsafe_mut_pointer()
    var work_pending = not driver.poll()
    var deadline = monotonic() + 5_000_000_000
    while (
        not exhaust_after_timer
        and shared[].entered.load() != 2
        and monotonic() < deadline
    ):
        sleep(0.000001)
    var overlapped = shared[].entered.load() == 2
    var resources_held = shared[].closed.load() == 0
    var result_pending = not observer.is_ready()
    var cancellation_pending = True
    if cancelled:
        driver.request_cancel()
        cancellation_pending = not driver.poll() and not observer.is_ready()
    shared[].release.store(1)
    deadline = monotonic() + 5_000_000_000
    while (
        not exhaust_after_timer
        and shared[].finished.load() == 0
        and monotonic() < deadline
    ):
        sleep(0.000001)
    var out_of_order = shared[].finished.load() == 1
    shared[].release.store(2)
    deadline = monotonic() + 5_000_000_000
    var settled = driver.poll()
    while not settled and monotonic() < deadline:
        sleep(0.000001)
        settled = driver.poll()
    return Settlement(
        work_pending,
        overlapped,
        resources_held,
        result_pending,
        cancellation_pending,
        out_of_order,
        settled,
    )


def exercise_application(var plan: MemoryPlan, backing: PreparedMemory) raises:
    var work = plan.partition(Partition[WorkRegion](slots, 4096))
    var results = plan.partition(Partition[DeliveryRegion](1, 256))
    var sealed = plan^.seal()
    assert_equal(sealed.report().native_blocks, 0)
    var region = work.select(RegionKey[WorkRegion]()).try_clone()
    var receipts = results.select(RegionKey[DeliveryRegion]()).try_clone()
    var recipe = receipt_recipe(region)
    var dsl = receipt_recipe[True](region)
    _ = dsl.try_clone_recipe(region)
    var first = recipe.try_clone_recipe(region)
    var baseline = region.usage().active
    var first_result = exercise[hold_in_observer=True](
        region, receipts, first^, baseline, False
    )
    guard case .some(var observer) = first_result^ else:
        raise Error("missing observer holding the first receipt")
    assert_equal(backing.usage().active_payload, 300_064)
    _ = exercise(
        region,
        receipts,
        recipe.try_clone_shared(),
        baseline + 1,
        False,
        exhaust_delivery=True,
    )
    _ = exercise(
        region,
        receipts,
        dsl.try_clone_shared(),
        baseline + 1,
        False,
        exhaust_delivery=True,
    )
    guard case .some(var outcome) = observer.poll() else:
        raise Error("missing first receipt after the second run")
    try:
        var receipt = outcome^.take()
        assert_equal(receipt.value(), 4243)
        assert_equal(receipts.usage().active, 1)
        _ = receipt^
    except code:
        raise Error("first receipt did not succeed: " + String(code))
    _ = observer^
    assert_equal(receipts.usage().active, 0)
    _ = exercise(region, receipts, recipe.try_clone_shared(), baseline, False)
    _ = exercise(region, receipts, recipe.try_clone_shared(), baseline, True)
    _ = exercise(region, receipts, dsl.try_clone_shared(), baseline, False)
    _ = exercise(region, receipts, dsl.try_clone_shared(), baseline, True)
    _ = exercise(
        region,
        receipts,
        recipe.try_clone_shared(),
        baseline,
        False,
        exhaust_after_timer=True,
    )
    _ = recipe^
    _ = dsl^
    assert_equal(region.usage().active, 0)
    _ = sealed^


def main() raises:
    var process = PreparedMemory(2, 300_000)
    process.seal()
    var allocator = ProgramAllocator(process)
    guard case .some(var backing) = allocator.active_region() else:
        raise Error("missing process region")
    var control = backing.allocate_bytes(64)
    var plan = MemoryPlan(300_000, backing=backing)
    exercise_application(plan^, backing)
    assert_equal(backing.usage().active_payload, 64)
    _ = control^
    assert_equal(backing.usage().active, 0)
    print(
        "scope, timer, MAX workers, owned delivery, cancellation and physical"
        " refusal: PASS"
    )
