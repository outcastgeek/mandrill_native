"""Raw pending cache recipes preserve allocation failure without a domain mapper."""
from std.testing import assert_equal, assert_true
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import Outcome, FailureReason, Refusal
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import PendingOperation, RunContext


@fieldwise_init
struct Environment(HasMemory):
    var storage: PreparedMemory
    var refuse_factory: Bool

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


struct Operation(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[String]

    def __init__(out self):
        pass

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.interrupted()

    def settle_driver_loss(mut self) -> Self.E:
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        return Outcome[Int, Self.E].success(42)


def make(
    unused: NoneType, mut environment: Environment, context: RunContext
) raises MemoryError -> Operation:
    if environment.refuse_factory:
        raise MemoryError(MemoryError.NoSlot, 3, 0)
    return Operation()


def legacy_memory(error: MemoryError) -> String:
    return "legacy capacity"


def main() raises:
    var construction = PreparedMemory(8, 4096)
    var environment = Environment(PreparedMemory(16, 4096), False)
    var recipe = Effect[Int, String, Environment].pending_reason_unclassified[
        NoneType, Operation, make
    ](None, construction)
    var result = recipe._unsafe_run_exit(environment)
    var success = 0
    try:
        success = result^.take()
    except reason:
        pass
    assert_equal(success, 42)
    environment.refuse_factory = True
    var refusal = False
    try:
        _ = recipe._unsafe_run_exit(environment).take()
    except reason:
        refusal = reason._arm.isa[Refusal]()
    assert_true(refusal)
    var empty = PreparedMemory(0, 4096)
    var refused = Effect[Int, String, Environment].pending_reason_unclassified[
        NoneType, Operation, make
    ](None, empty)
    assert_true(Bool(refused.construction_error()))
    refusal = False
    try:
        _ = refused._unsafe_run_exit(environment).take()
    except reason:
        refusal = reason._arm.isa[Refusal]()
    assert_true(refusal)
    var legacy = Effect[Int, String, Environment].pending_reason_fallible[
        NoneType, Operation, make, legacy_memory
    ](None, construction)
    var mapped = False
    try:
        _ = legacy._unsafe_run_exit(environment).take()
    except reason:
        mapped = reason.is_expected()
    assert_true(mapped)
    print(
        "cache raw pending: success, factory/construction refusal and legacy"
        " mapping: PASS"
    )
