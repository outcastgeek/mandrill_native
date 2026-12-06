"""Named callbacks infer DSL types and match explicit Effect composition."""
from effect import (
    Effect,
    HasMemory,
    Leaf,
    leaf,
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    RegionKey,
    SlotLease,
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from std.testing import assert_equal
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture


@fieldwise_init
struct Order(Movable):
    var number: Int


@fieldwise_init
struct Quote(Movable):
    var total: Int


@fieldwise_init
struct Receipt(Movable):
    var total: Int


comptime Delivery = SlotLease[Receipt]


struct WorkSlots:
    pass


struct ReceiptSlots:
    pass


def regular_price(order_number: Int) -> Int:
    return order_number + 2


def discounted_price(order_number: Int) -> Int:
    return order_number


struct App(HasMemory, UnsafeAuditedCapture):
    var backing: PreparedMemory
    var deliveries: PreparedMemory
    var pricing: def(Int) thin -> Int
    var events: Int
    var fail_at: Int

    @staticmethod
    def audit_capture():
        # Both regions own counted backing. The remaining data is inline Int
        # or a thin code pointer, which cannot retain a closure environment.
        require_owned_capture[PreparedMemory]()
        require_owned_capture[Int]()

    def __init__(
        out self,
        fail_at: Int = 0,
        capacity: Int = 16,
        pricing: def(Int) thin -> Int = regular_price,
    ) raises MemoryError:
        var plan = MemoryPlan(32768)
        var work = plan.partition(Partition[WorkSlots](capacity, 1024))
        var receipts = plan.partition(Partition[ReceiptSlots](1, 128))
        _ = plan^.seal()
        self.backing = work.select(RegionKey[WorkSlots]()).try_clone()
        self.deliveries = receipts.select(RegionKey[ReceiptSlots]()).try_clone()
        self.pricing = pricing
        self.events = 0
        self.fail_at = fail_at

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


struct Policy(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var value: Refusal) -> Int:
        return 100 + value.code

    def interruption(self) -> Int:
        return 200

    def provider_failure(self, value: ProviderFailure) -> Int:
        return 300

    def defect(self, value: Defect) -> Int:
        return 400

    def finalization(self, var value: Finalization[Int]) -> Int:
        return 500


def on_memory(error: MemoryError) -> Int:
    return 100 + error.code


def lookup(var ticket: Int, mut app: App) -> Outcome[Order, Int]:
    app.events = app.events * 10 + 1
    if app.fail_at == 1:
        return Outcome[Order, Int].failure(11)
    return Outcome[Order, Int].success(Order(ticket))


def price(var order: Order, mut app: App) -> Outcome[Quote, Int]:
    app.events = app.events * 10 + 3
    if app.fail_at == 3:
        return Outcome[Quote, Int].failure(13)
    return Outcome[Quote, Int].success(Quote(app.pricing(order.number)))


def render(var quote: Quote, mut app: App) -> Outcome[Delivery, Int]:
    app.events = app.events * 10 + 4
    try:
        var slot = app.deliveries.reserve[Receipt]()
        return Outcome[Delivery, Int].success(
            slot^.initialize(Receipt(quote.total * 2))
        )
    except error:
        return Outcome[Delivery, Int].failure(on_memory(error))


def finish_receipt(
    var order: Order, mut app: App
) -> Effect[Delivery, Int, App]:
    app.events = app.events * 10 + 2
    comptime finish = leaf[operation=price]().bind[next_step=render]()
    return finish.bind_input_once[on_memory](order^, app.memory())


@fieldwise_init
struct LookupOrder(Leaf):
    comptime A = Order
    comptime E = Int
    comptime R = App

    var ticket: Int

    def apply(self, mut app: App) -> Outcome[Order, Int]:
        return lookup(self.ticket, app)


def explicit(
    ticket: Int, mut construction: PreparedMemory
) -> Effect[Delivery, Int, App]:
    var start = LookupOrder(ticket).effect[on_memory](construction)
    return start^.bind[next=finish_receipt, on_memory=on_memory](construction)


def result(var value: Outcome[Delivery, Int]) -> Int:
    return value.visit(
        lambda (receipt: Delivery) -> Int: receipt.value().total,
        lambda (error: Int) -> Int: -error,
    )


def compare(fail_at: Int, expected: Int, events: Int) raises:
    var construction = PreparedMemory(8, 1024)
    comptime recipe = leaf[operation=lookup]().bind_effect[
        next_step=finish_receipt
    ]()
    var dsl = recipe.bind_input[on_memory](7, construction)
    var direct = explicit(7, construction)
    var first = App(fail_at)
    var second = App(fail_at)
    assert_equal(first.events, 0)
    assert_equal(second.events, 0)
    assert_equal(result(dsl.run(first, Policy())), expected)
    assert_equal(result(direct.run(second, Policy())), expected)
    assert_equal(first.events, events)
    assert_equal(second.events, events)


def refusal() raises:
    var construction = PreparedMemory(8, 1024)
    comptime recipe = leaf[operation=lookup]().bind_effect[
        next_step=finish_receipt
    ]()
    var dsl = recipe.bind_input[on_memory](7, construction)
    var direct = explicit(7, construction)
    var empty_dsl = App(capacity=0)
    var empty_direct = App(capacity=0)
    assert_equal(
        result(dsl.run(empty_dsl, Policy())), -100 - MemoryError.NoSlot
    )
    assert_equal(
        result(direct.run(empty_direct, Policy())), -100 - MemoryError.NoSlot
    )
    assert_equal(empty_dsl.events, 0)
    assert_equal(empty_direct.events, 0)
    var first = App()
    var second = App()
    assert_equal(result(dsl.run(first, Policy())), 18)
    assert_equal(result(direct.run(second, Policy())), 18)
    assert_equal(first.events, 1234)
    assert_equal(second.events, 1234)


def receipt_capacity_with_substituted_pricing() raises:
    var construction = PreparedMemory(8, 1024)
    comptime recipe = leaf[operation=lookup]().bind_effect[
        next_step=finish_receipt
    ]()
    var dsl = recipe.bind_input[on_memory](7, construction)
    var direct = explicit(7, construction)
    var app = App(pricing=discounted_price)
    var held = dsl.run(app, Policy()).take()
    assert_equal(held.value().total, 14)
    assert_equal(result(direct.run(app, Policy())), -100 - MemoryError.NoSlot)
    assert_equal(held.value().total, 14)
    _ = held^
    var retried = direct.run(app, Policy()).take()
    assert_equal(retried.value().total, 14)
    assert_equal(result(dsl.run(app, Policy())), -100 - MemoryError.NoSlot)
    _ = retried^
    assert_equal(app.deliveries.usage().active, 0)
    assert_equal(app.backing.usage().active, 0)


def main() raises:
    compare(0, 18, 1234)
    compare(1, -11, 1)
    compare(3, -13, 123)
    refusal()
    receipt_capacity_with_substituted_pricing()
    print(
        "Core DSL: inferred named roles, cold factories, explicit parity,"
        " move-only values and refusal/retry"
    )
