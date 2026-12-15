"""Drive reusable work across distinct construction and execution regions."""

from effect.memory.admission import BoundedExit, BoundedFailureReason
from effect.runtime.async_run import (
    EffectOperation,
    RunDriver,
    RunObserver,
    start_effect,
)
from effect.core.computation import Effect, HasMemory
from effect.memory.storage import (
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionKey,
    SlotLease,
)
from effect.core.outcome import (
    Defect,
    FailurePolicy,
    Finalization,
    Outcome,
    ProviderFailure,
    Refusal,
)
from std.testing import assert_equal


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory
    var invocations: Int
    var offset: Int
    var receipts: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def read_offset(capture: Int, mut env: Environment) -> Outcome[Int, Int]:
    env.invocations += 1
    return Outcome[Int, Int].success(capture + env.offset)


def double(var value: Int) -> Int:
    return value * 2


def classify(error: MemoryError) -> Int:
    return error.code


def build_recipe() raises MemoryError -> Effect[Int, Int, Environment]:
    var construction = PreparedMemory(4, 512)
    var first = Effect[Int, Int, Environment].leaf[Int, read_offset, classify](
        20, construction
    )
    return first^.map[Int, double, classify](construction)


def main() raises:
    construction_refusal()
    var recipe = build_recipe()
    var first = Environment(
        PreparedMemory(2, 512), 0, 1, PreparedMemory(0, 512)
    )
    var second = Environment(
        PreparedMemory(2, 512), 0, 6, PreparedMemory(0, 512)
    )
    var held1 = first.frames.reserve[Int]()
    var held2 = first.frames.reserve[Int]()
    var refused = recipe.run(first, Errors())
    assert_equal(refused.is_failure(), True)
    assert_equal(first.invocations, 0)
    _ = held2^
    _ = held1^
    var delivered: Int
    var other_delivery: Int
    try:
        delivered = recipe.run(first, Errors()).take()
        other_delivery = recipe.run(second, Errors()).take()
    except error:
        raise Error("unexpected execution refusal after returning reservations")
    assert_equal(delivered, 42)
    assert_equal(other_delivery, 52)
    assert_equal(first.invocations, 1)
    assert_equal(second.invocations, 1)
    retained_output()
    owned_receipts()
    synchronous_root_switch()
    sibling_region_switch()


def switch_root(capture: Int, mut env: Environment) -> Outcome[Int, Int]:
    env.invocations += 1
    try:
        env.frames = env.receipts.try_clone()
    except error:
        return Outcome[Int, Int].failure(error.code)
    return Outcome[Int, Int].success(capture)


def checked_root_recipe(
    mut construction: PreparedMemory,
) -> Effect[Int, Int, Environment]:
    var first = Effect[Int, Int, Environment].leaf[Int, switch_root, classify](
        20, construction
    )
    return first^.map[Int, double, classify](construction)


def synchronous_root_switch() raises:
    var original = PreparedMemory(12, 2048)
    var foreign = PreparedMemory(8, 2048)
    var construction = PreparedMemory(8, 2048)
    var env = Environment(original.try_clone(), 0, 0, foreign.try_clone())
    var recipe = checked_root_recipe(construction)
    var error = 0
    try:
        _ = recipe.run(env, Errors()).take()
    except reason:
        error = reason
    assert_equal(error, MemoryError.InvalidLayout)
    assert_equal(foreign.usage().attempts, 0)
    assert_equal(env.invocations, 1)
    assert_equal(original.usage().active, 0)

    env.frames = original.try_clone()
    var driver, observer = start_effect(Errors(), recipe^, env^).take()
    assert_equal(driver.poll(), True)
    guard case .some(var result) = observer.poll() else:
        raise Error("missing owned run outcome")
    error = 0
    try:
        _ = result^.take()
    except reason:
        error = reason
    assert_equal(error, MemoryError.InvalidLayout)
    assert_equal(foreign.usage().attempts, 0)
    _ = driver^
    _ = observer^
    assert_equal(original.usage().active, 0)


def construction_refusal() raises:
    var construction = PreparedMemory(1, 512)
    var refused = Effect[Int, Int, Environment].leaf[
        Int, read_offset, classify
    ](20, construction)
    assert_equal(construction.usage().rejected(MemoryError.NoSlot), 1)
    assert_equal(construction.usage().active, 0)
    var env = Environment(PreparedMemory(2, 512), 0, 1, PreparedMemory(0, 512))
    var failure = 0
    try:
        _ = refused.run(env, Errors()).take()
    except error:
        failure = error
    assert_equal(failure, MemoryError.NoSlot)
    assert_equal(env.invocations, 0)
    assert_equal(env.frames.usage().active, 0)


comptime Receipt = SlotLease[Int]


def render(capture: Int, mut env: Environment) -> BoundedExit[Receipt, Int, 0]:
    try:
        var ticket = env.receipts.reserve[Int]()
        env.invocations += 1
        return BoundedExit[Receipt, Int, 0].success(ticket^.initialize(capture))
    except refused:
        return BoundedExit[Receipt, Int, 0].failure(
            BoundedFailureReason[Int, 0].refused(
                Refusal(refused.requested, refused.available, 0, refused.code)
            )
        )


def retained_output() raises:
    var construction = PreparedMemory(2, 512)
    var environment = Environment(
        PreparedMemory(1, 512), 0, 0, PreparedMemory(1, 512)
    )
    var receipt = Effect[Receipt, Int, Environment].leaf_bounded[
        Int, 0, render, classify
    ](42, construction)
    var held: SlotLease[Int]
    try:
        held = receipt.run(environment, Errors()).take()
    except error:
        raise Error("initial receipt admission failed")
    var refused = receipt.run(environment, Errors())
    assert_equal(held.value(), 42)
    assert_equal(refused.is_failure(), True)
    var refusal_code = 0
    try:
        _ = refused^.take()
    except error:
        refusal_code = error
    assert_equal(refusal_code, MemoryError.NoSlot)
    assert_equal(environment.invocations, 1)
    _ = held^
    var recovered: SlotLease[Int]
    try:
        recovered = receipt.run(environment, Errors()).take()
    except error:
        raise Error("receipt admission failed after returning the lease")
    assert_equal(recovered.value(), 42)
    assert_equal(environment.invocations, 2)


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return reason.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -3

    def defect(self, var reason: Defect) -> Int:
        return -2

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -4


comptime ReceiptRunner = EffectOperation[SlotLease[Int], Environment, Errors]


def receipt_recipe() raises MemoryError -> (
    Effect[SlotLease[Int], Int, Environment]
):
    var construction = PreparedMemory(2, 512)
    return Effect[Receipt, Int, Environment].leaf_bounded[
        Int, 0, render, classify
    ](42, construction)


def owned_receipts() raises:
    var too_small = Environment(
        PreparedMemory(2, 1024), 0, 0, PreparedMemory(1, 512)
    )
    var rejected = start_effect(Errors(), receipt_recipe(), too_small^)
    var admission_error = 0
    try:
        _ = rejected^.take()
    except error:
        admission_error = error
    assert_equal(admission_error, MemoryError.NoSlot)

    var receipt = receipt_from_one_budget()
    assert_equal(receipt.value(), 42)


struct Recipes:
    pass


struct Execution:
    pass


struct Payloads:
    pass


def sibling_region_switch() raises:
    var plan = MemoryPlan(8192)
    var first = plan.partition(Partition[Execution](2, 1024))
    var next = plan.partition(Partition[Payloads](2, 1024))
    var sealed = plan^.seal()
    var source = first.select(RegionKey[Execution]()).try_clone()
    var target = next.select(RegionKey[Payloads]()).try_clone()
    var construction = PreparedMemory(4, 1024)
    var env = Environment(source.try_clone(), 0, 0, target.try_clone())
    var result = checked_root_recipe(construction).run(env, Errors())
    var value: Int
    try:
        value = result^.take()
    except:
        raise Error("sibling region should share the execution root")
    assert_equal(value, 40)
    assert_equal(source.usage().active, 0)
    assert_equal(source.usage().attempts, 1)
    assert_equal(target.usage().active, 0)
    sealed.close()


def receipt_from_one_budget() raises -> SlotLease[Int]:
    var memory = MemoryPlan(16_384)
    var recipes = memory.partition(Partition[Recipes](2, 512))
    var execution = memory.partition(Partition[Execution](4, 1024))
    var payloads = memory.partition(Partition[Payloads](1, 64))
    var report = memory.report()
    assert_equal(report.native_blocks, 1)
    assert_equal(
        report.root_control
        + report.partition_storage
        + report.padding
        + report.unassigned,
        16_384,
    )
    var sealed = memory^.seal()

    var construction = recipes.select(RegionKey[Recipes]()).try_clone()
    var recipe = Effect[Receipt, Int, Environment].leaf_bounded[
        Int, 0, render, classify
    ](42, construction)
    var environment = Environment(
        execution.select(RegionKey[Execution]()).try_clone(),
        0,
        0,
        payloads.select(RegionKey[Payloads]()).try_clone(),
    )
    var receipt = receive_owned(start_effect(Errors(), recipe^, environment^))
    sealed.close()
    _ = sealed^
    _ = recipes^
    _ = execution^
    _ = payloads^
    _ = construction^
    return receipt^


def receive_owned(
    var admitted: Outcome[
        Tuple[RunDriver[ReceiptRunner], RunObserver[SlotLease[Int], Int]], Int
    ],
) raises -> SlotLease[Int]:
    var (driver, observer) = admitted^.take()
    assert_equal(observer.is_ready(), False)
    assert_equal(driver.poll(), True)
    assert_equal(observer.publication_count(), 1)
    _ = driver^
    var result = observer.poll()
    _ = observer^
    if case .some(var terminal) = result^:
        return terminal^.take()
    raise Error("driver settled without a receipt")
