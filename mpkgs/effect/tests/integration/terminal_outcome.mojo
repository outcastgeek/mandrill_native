from effect import (
    Defect,
    Effect,
    FailurePolicy,
    Finalization,
    HasMemory,
    MemoryError,
    Outcome,
    PreparedMemory,
    ProviderFailure,
    Refusal,
)
from std.testing import assert_equal


@fieldwise_init
struct Receipt(Movable):
    var amount: Int


@fieldwise_init
struct Refused(Movable):
    var requested: Int
    var available: Int


@fieldwise_init
struct ReceiptError(Movable):
    var code: Int


@fieldwise_init
struct ReceiptPolicy(FailurePolicy):
    comptime E = ReceiptError

    def refusal(self, var reason: Refusal) -> ReceiptError:
        return ReceiptError(reason.code)

    def interruption(self) -> ReceiptError:
        return ReceiptError(-1)

    def provider_failure(self, reason: ProviderFailure) -> ReceiptError:
        return ReceiptError(-2)

    def defect(self, var reason: Defect) -> ReceiptError:
        return ReceiptError(-3)

    def finalization(
        self, var reason: Finalization[ReceiptError]
    ) -> ReceiptError:
        return ReceiptError(-4)


@fieldwise_init
struct Checkout(HasMemory):
    var storage: PreparedMemory
    var calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def issue(total: Int, mut checkout: Checkout) -> Outcome[Receipt, ReceiptError]:
    checkout.calls += 1
    return Outcome[Receipt, ReceiptError].success(Receipt(total))


def no_memory(error: MemoryError) -> ReceiptError:
    return ReceiptError(error.code)


def verify_inline_refusal() raises:
    var construction = PreparedMemory(2, 512)
    var recipe = Effect[Receipt, ReceiptError, Checkout].leaf[
        Int, issue, no_memory
    ](42, construction)
    var checkout = Checkout(PreparedMemory(0, 512), 0)
    var result = recipe.run(checkout, ReceiptPolicy())
    var code = 0
    try:
        _ = result^.take()
    except error:
        code = error.code
    assert_equal(code, MemoryError.NoSlot)
    assert_equal(checkout.calls, 0)
    assert_equal(checkout.storage.usage().active, 0)
    assert_equal(checkout.storage.usage().rejected(MemoryError.NoSlot), 1)

    var funded = Checkout(PreparedMemory(1, 512), 0)
    var replayed = recipe.run(funded, ReceiptPolicy())
    var total: Int
    try:
        total = replayed^.take().amount
    except error:
        raise Error("funded receipt returned failure")
    assert_equal(total, 42)
    assert_equal(funded.calls, 1)


def inspect(var result: Outcome[Receipt, Refused]) -> Int:
    try:
        var receipt = result^.take()
        return receipt.amount
    except refusal:
        return refusal.available - refusal.requested


def main() raises:
    assert_equal(inspect(Outcome[Receipt, Refused].success(Receipt(42))), 42)
    assert_equal(inspect(Outcome[Receipt, Refused].failure(Refused(10, 3))), -7)
    verify_inline_refusal()
