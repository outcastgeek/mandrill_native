from effect.core.computation import Effect, HasMemory
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    SlotLease,
    SharedSlot,
)
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from std.testing import assert_equal
from std.utils import Variant


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -20

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -30

    def defect(self, var reason: Defect) -> Int:
        return -40

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -50


@fieldwise_init
struct Env(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def refusal(error: MemoryError) -> Int:
    return -error.code


def leased(value: SlotLease[Int], mut env: Env) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(value.value())


def shared(value: SharedSlot[Int], mut env: Env) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(value.value())


def tuple_with_optional_owner(
    value: Tuple[Int, Optional[SharedSlot[Int]]], mut env: Env
) -> Outcome[Int, Int]:
    if case .some(owner) = value[1]:
        return Outcome[Int, Int].success(value[0] + owner.value())
    return Outcome[Int, Int].failure(-1)


comptime OwnedArray = Array[SlotLease[Int], 2]
comptime OwnedChoice = Variant[Int, OwnedArray]


def read_choice(value: OwnedChoice, mut env: Env) -> Outcome[Int, Int]:
    if value.isa[OwnedArray]():
        ref items = value[OwnedArray]
        return Outcome[Int, Int].success(items[0].value() + items[1].value())
    return Outcome[Int, Int].success(value[Int])


def sum_leases(values: List[SlotLease[Int]], mut env: Env) -> Outcome[Int, Int]:
    var total = 0
    for index in range(len(values)):
        total += values[index].value()
    return Outcome[Int, Int].success(total)


def main() raises:
    var source = PreparedMemory(2, 512)
    var construction = PreparedMemory(4, 512)
    var env = Env(PreparedMemory(2, 512))
    var lease = source.reserve[Int]().initialize(17)
    var recipe = Effect[Int, Int, Env].leaf[SlotLease[Int], leased, refusal](
        lease^, construction
    )
    assert_equal(recipe.run(env, Policy()).take(), 17)
    _ = recipe^
    var first = source.reserve[Int]().initialize(23).share()
    var program = Effect[Int, Int, Env].leaf[SharedSlot[Int], shared, refusal](
        first^, construction
    )
    assert_equal(program.run(env, Policy()).take(), 23)
    _ = program^
    var retained = source.reserve[Int]().initialize(42).share()
    var captured = (1, Optional(retained^))
    var optional_program = Effect[Int, Int, Env].leaf[
        Tuple[Int, Optional[SharedSlot[Int]]],
        tuple_with_optional_owner,
        refusal,
    ](captured^, construction)
    assert_equal(optional_program.run(env, Policy()).take(), 43)
    _ = optional_program^
    var first_owned = source.reserve[Int]().initialize(19)
    var second_owned = source.reserve[Int]().initialize(23)
    var items: OwnedArray = [first_owned^, second_owned^]
    var choice = Effect[Int, Int, Env].leaf[OwnedChoice, read_choice, refusal](
        OwnedChoice(items^),
        construction,
    )
    assert_equal(choice.run(env, Policy()).take(), 42)
    assert_equal(source.usage().active, 2)
    _ = choice^
    assert_equal(source.usage().active, 0)
    var leases = List[SlotLease[Int]](capacity=2)
    leases.append(source.reserve[Int]().initialize(11))
    leases.append(source.reserve[Int]().initialize(31))
    var listed = Effect[Int, Int, Env].leaf[
        List[SlotLease[Int]], sum_leases, refusal
    ](
        leases^,
        construction,
    )
    assert_equal(listed.run(env, Policy()).take(), 42)
    assert_equal(listed.run(env, Policy()).take(), 42)
    assert_equal(source.usage().active, 2)
    _ = listed^
    assert_equal(source.usage().active, 0)
