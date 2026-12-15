from std.atomic import Atomic
from runtime import Probe, Item, probe, on_memory, number
from effect.stream.pull import (
    PreparedStreamPull,
    collect_stream,
    take_stream,
    StreamBatch,
)
from effect.core.computation import HasMemory, Exit
from effect.runtime.async_run import start_effect
from effect.memory.storage import PreparedMemory, SharedSlot
from effect.core.outcome import (
    FailureReason,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    CleanupFailure,
)
from effect.runtime.poll import RunContext
from effect.core.capture import require_owned_capture, UnsafeAuditedCapture
from std.testing import assert_equal


@fieldwise_init
struct Gate(Movable):
    var close_started: Atomic[Int64]
    var close_ready: Atomic[Int64]
    var classified: Atomic[Int64]


@fieldwise_init
struct HeldSource(PreparedStreamPull, UnsafeAuditedCapture):
    comptime Item = Item
    comptime Error = Int
    var probe: SharedSlot[Probe]
    var gate: SharedSlot[Gate]
    var payloads: PreparedMemory
    var held: Optional[Self.Item]
    var fail: Bool
    var close_failure: Bool

    @staticmethod
    def audit_capture():
        # Reviewed fixture owner: Optional holds only owned Item, and both
        # control handles and backing are retained by checked constructors.
        require_owned_capture[Self.Item]()
        require_owned_capture[Self.Error]()
        require_owned_capture[SharedSlot[Probe]]()
        require_owned_capture[SharedSlot[Gate]]()
        require_owned_capture[PreparedMemory]()

    def __deinit__(deinit self):
        _ = self.probe._unsafe_mut_pointer()[].sources.fetch_add(1)

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.Item], Int]]:
        if not self.held:
            try:
                var payload = self.payloads.reserve[Int]().initialize(41)
                self.held = Item(41, payload^, self.probe.try_clone())
                _ = self.probe._unsafe_mut_pointer()[].items.fetch_add(1)
            except error:
                return Exit[Optional[Self.Item], Int].failure(
                    FailureReason[Int].refused(
                        Refusal(error.requested, error.available, 0, error.code)
                    )
                )
        if self.fail:
            return Exit[Optional[Self.Item], Int].failure(
                FailureReason[Int].expected(7)
            )
        return None

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Int]]:
        self.gate._unsafe_mut_pointer()[].close_started.store(1)
        if self.gate._unsafe_mut_pointer()[].close_ready.load() == 0:
            return None
        self.held = None
        if self.close_failure:
            return Exit[NoneType, Int].failure(FailureReason[Int].expected(9))
        return Exit[NoneType, Int].success(None)


@fieldwise_init
struct Env(HasMemory):
    var working: PreparedMemory
    var payloads: PreparedMemory
    var probe: SharedSlot[Probe]
    var gate: SharedSlot[Gate]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.working


def source(mode: Int, mut env: Env) -> Exit[HeldSource, Int]:
    _ = env.probe._unsafe_mut_pointer()[].factories.fetch_add(1)
    try:
        return Exit[HeldSource, Int].success(
            HeldSource(
                env.probe.try_clone(),
                env.gate.try_clone(),
                env.payloads.try_clone(),
                None,
                mode == 1,
                True,
            )
        )
    except error:
        return Exit[HeldSource, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


def cleanup(value: CleanupFailure[Int]) -> Int:
    return value.visit(
        lambda (error: Int) -> Int: error,
        lambda (error: Defect) -> Int: -error.code,
        lambda () -> Int: -1,
        lambda (error: Refusal) -> Int: -error.code,
        lambda (error: ProviderFailure) -> Int: -error.code,
    )


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int
    var gate: SharedSlot[Gate]

    def refusal(self, var value: Refusal) -> Int:
        return -100 - value.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, value: ProviderFailure) -> Int:
        return -200

    def defect(self, var value: Defect) -> Int:
        return -value.code

    def finalization(self, var value: Finalization[Int]) -> Int:
        self.gate._unsafe_mut_pointer()[].classified.store(1)
        var primary = value.primary.visit(
            lambda () -> Int: 0,
            lambda (error: Int) -> Int: error,
            lambda (error: Defect) -> Int: -error.code,
            lambda () -> Int: -1,
            lambda (error: Refusal) -> Int: -error.code,
            lambda (error: ProviderFailure) -> Int: -error.code,
        )
        var ordered = 0

        def inspect(value: CleanupFailure[Int]) {mut ordered}:
            ordered = ordered * 10 + cleanup(value)

        value.cleanups.visit(inspect)
        return primary * 100 + ordered


def run_case(mode: Int, expected: Int) raises:
    var records = PreparedMemory(2, 512)
    var seen = probe(records)
    var gate = (
        records.reserve[Gate]()
        .initialize(Gate(Atomic[Int64](0), Atomic[Int64](0), Atomic[Int64](0)))
        .share()
    )
    var payloads = PreparedMemory(1, 512)
    var env = Env(
        PreparedMemory(16, 1024),
        payloads.try_clone(),
        seen.try_clone(),
        gate.try_clone(),
    )
    var construction = PreparedMemory(2, 1024)
    var recipe = collect_stream[Int, HeldSource, Env, 1, source, on_memory](
        mode, construction
    )
    var admitted = start_effect(Policy(gate.try_clone()), recipe^, env^)
    var (driver, observer) = admitted^.take()
    assert_equal(driver.poll(), False)
    assert_equal(payloads.usage().active, 1)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 0)
    driver.request_cancel()
    assert_equal(driver.poll(), False)
    assert_equal(gate._unsafe_mut_pointer()[].close_started.load(), 1)
    assert_equal(observer.is_ready(), False)
    assert_equal(gate._unsafe_mut_pointer()[].classified.load(), 0)
    assert_equal(payloads.usage().active, 1)
    gate._unsafe_mut_pointer()[].close_ready.store(1)
    assert_equal(driver.poll(), True)
    var result = observer.poll()
    var terminal = result.take()
    var code = terminal.visit(
        lambda (batch: StreamBatch[Item, 1]) -> Int: 0,
        lambda (error: Int) -> Int: error,
    )
    assert_equal(code, expected)
    assert_equal(payloads.usage().active, 0)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 1)
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 1)
    assert_equal(gate._unsafe_mut_pointer()[].classified.load(), 1)


@fieldwise_init
struct YieldSource(PreparedStreamPull):
    comptime Item = Item
    comptime Error = Int
    var source: HeldSource
    var yielded: Bool

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.Item], Int]]:
        if self.yielded:
            return Exit[Optional[Self.Item], Int].success(None)
        var attempted = self.source.poll_next(context)
        if attempted:
            return attempted.take()
        if self.source.held:
            self.yielded = True
            return Exit[Optional[Self.Item], Int].success(
                self.source.held.take()
            )
        return None

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Int]]:
        return self.source.poll_close(context)


def yielding(mode: Int, mut env: Env) -> Exit[YieldSource, Int]:
    var created = source(0, env)
    try:
        var value = created^.take()
        value.close_failure = False
        return Exit[YieldSource, Int].success(YieldSource(value^, False))
    except error:
        return Exit[YieldSource, Int].failure(error^)


def run_early() raises:
    var records = PreparedMemory(2, 512)
    var seen = probe(records)
    var gate = (
        records.reserve[Gate]()
        .initialize(Gate(Atomic[Int64](0), Atomic[Int64](0), Atomic[Int64](0)))
        .share()
    )
    var payloads = PreparedMemory(1, 512)
    var env = Env(
        PreparedMemory(16, 1024),
        payloads.try_clone(),
        seen.try_clone(),
        gate.try_clone(),
    )
    var construction = PreparedMemory(2, 1024)
    var recipe = take_stream[Int, YieldSource, Env, 1, yielding, on_memory](
        0, construction
    )
    var admitted = start_effect(Policy(gate.try_clone()), recipe^, env^)
    var (driver, observer) = admitted^.take()
    assert_equal(driver.poll(), False)
    assert_equal(driver.poll(), False)
    assert_equal(observer.is_ready(), False)
    assert_equal(payloads.usage().active, 1)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 0)
    gate._unsafe_mut_pointer()[].close_ready.store(1)
    assert_equal(driver.poll(), True)
    var delivered = observer.poll()
    var terminal = delivered.take()
    var batch = terminal^.take()
    assert_equal(batch.with_item(0, number).or_else(-1), 41)
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 1)
    assert_equal(payloads.usage().active, 1)
    _ = batch^
    assert_equal(payloads.usage().active, 0)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 1)


def run_precancel() raises:
    var records = PreparedMemory(2, 512)
    var seen = probe(records)
    var gate = (
        records.reserve[Gate]()
        .initialize(Gate(Atomic[Int64](0), Atomic[Int64](0), Atomic[Int64](0)))
        .share()
    )
    var payloads = PreparedMemory(1, 512)
    var env = Env(
        PreparedMemory(16, 1024),
        payloads.try_clone(),
        seen.try_clone(),
        gate.try_clone(),
    )
    var construction = PreparedMemory(2, 1024)
    var recipe = collect_stream[Int, HeldSource, Env, 1, source, on_memory](
        0, construction
    )
    var admitted = start_effect(Policy(gate.try_clone()), recipe^, env^)
    var (driver, observer) = admitted^.take()
    driver.request_cancel()
    assert_equal(driver.poll(), True)
    var result = observer.poll()
    var terminal = result.take()
    var code = terminal.visit(
        lambda (batch: StreamBatch[Item, 1]) -> Int: 0,
        lambda (error: Int) -> Int: error,
    )
    assert_equal(code, -1)
    assert_equal(seen._unsafe_mut_pointer()[].factories.load(), 0)
    assert_equal(gate._unsafe_mut_pointer()[].close_started.load(), 0)
    assert_equal(payloads.usage().active, 0)


def main() raises:
    run_precancel()
    run_case(0, -91)
    run_case(1, 709)
    run_early()
    print(
        "Stream: suspended payload survives cancellation; publication waits for"
        " close and preserves primary plus cleanup"
    )
