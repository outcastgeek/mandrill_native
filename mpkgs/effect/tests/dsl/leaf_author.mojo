"""Named raising leaf authors reuse owned captures and compose through Plan."""
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from effect.core.dsl import Leaf, RaisingLeaf, leaf
from effect.core.computation import Effect, HasMemory, _GraphState
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotLease,
)
from effect.runtime.cancellation import Cancellation
from effect.runtime.poll import RunContext


@fieldwise_init
struct Probe(Movable):
    var calls: Atomic[Int64]
    var continuations: Atomic[Int64]
    var recoveries: Atomic[Int64]


@fieldwise_init
struct Item(Movable):
    var number: Int


@fieldwise_init
struct Domain(Movable):
    var code: Int
    var probe: Optional[SharedSlot[Probe]]
    var cancellation: Optional[Cancellation]
    var cancel_recovery: Bool


@fieldwise_init
struct Environment(HasMemory):
    var working: PreparedMemory
    var probe: SharedSlot[Probe]
    var cancellation: Cancellation

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.working


struct Errors(FailurePolicy):
    comptime E = Domain

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Domain:
        return Domain(-100 - reason.code, None, None, False)

    def interruption(self) -> Domain:
        return Domain(-2, None, None, False)

    def provider_failure(self, reason: ProviderFailure) -> Domain:
        return Domain(-3, None, None, False)

    def defect(self, var reason: Defect) -> Domain:
        return Domain(-4, None, None, False)

    def finalization(self, var reason: Finalization[Domain]) -> Domain:
        return Domain(-5, None, None, False)


def on_memory(error: MemoryError) -> Domain:
    return Domain(-100 - error.code, None, None, False)


@fieldwise_init
struct ReadOwned(RaisingLeaf):
    comptime A = Item
    comptime E = Domain
    comptime R = Environment
    var seed: SlotLease[Int]
    var mode: Int

    def apply(self, mut env: Self.R) raises Self.E -> Self.A:
        _ = env.probe._unsafe_mut_pointer()[].calls.fetch_add(1)
        if self.mode == 0:
            return Item(self.seed.value())
        if self.mode == 2:
            _ = env.cancellation.request()
        var observed: SharedSlot[Probe]
        var cancellation: Cancellation
        try:
            observed = env.probe.try_clone()
            cancellation = env.cancellation.try_clone()
        except error:
            raise on_memory(error)
        raise Domain(13, observed^, cancellation^, self.mode == 3)


@fieldwise_init
struct OutcomeAuthor(Leaf):
    comptime A = Int
    comptime E = Domain
    comptime R = Environment
    var value: Int

    def apply(self, mut env: Self.R) -> Outcome[Self.A, Self.E]:
        return Outcome[Self.A, Self.E].success(self.value)


def author(
    env: Environment, number: Int, mode: Int = 0
) raises MemoryError -> ReadOwned:
    return ReadOwned(env.working.reserve[Int]().initialize(number), mode)


def finish(var item: Item, mut env: Environment) -> Outcome[Int, Domain]:
    _ = env.probe._unsafe_mut_pointer()[].continuations.fetch_add(1)
    return Outcome[Int, Domain].success(item.number + 1)


def recover(var error: Domain) -> Outcome[Item, Domain]:
    if case .some(ref probe) = error.probe:
        _ = probe._unsafe_mut_pointer()[].recoveries.fetch_add(1)
    if error.cancel_recovery:
        if case .some(ref cancellation) = error.cancellation:
            _ = cancellation.request()
    return Outcome[Item, Domain].success(Item(99))


def take_item(var result: Outcome[Item, Domain]) raises -> Item:
    try:
        return result^.take()
    except error:
        raise Error("unexpected author failure")


def cancellation_case(
    controls: PreparedMemory, probe: SharedSlot[Probe], mode: Int
) raises:
    var env = Environment(
        PreparedMemory(32, 2048),
        probe.try_clone(),
        Cancellation.prepare(controls),
    )
    var storage = PreparedMemory(8, 2048)
    var plan = ReadOwned.plan().recover[recover]()
    var recipe = plan.bind_input_once[on_memory](author(env, 1, mode), storage)
    var context = RunContext()
    context._external_cancellation = env.cancellation.try_clone()
    var state = _GraphState[Item, Domain, Environment]()
    var polled = state._unsafe_poll(recipe, env, context)
    while not polled:
        polled = state._unsafe_poll(recipe, env, context)
    var result = polled.take()
    var interrupted = False
    try:
        _ = result^.take()
    except reason:
        interrupted = reason.is_interrupted()
    assert_true(interrupted)


def main() raises:
    var controls = PreparedMemory(8, 2048)
    var probe = (
        controls.reserve[Probe]()
        .initialize(Probe(Atomic[Int64](0), Atomic[Int64](0), Atomic[Int64](0)))
        .share()
    )
    var env = Environment(
        PreparedMemory(32, 2048),
        probe.try_clone(),
        Cancellation.prepare(controls),
    )
    var storage = PreparedMemory(16, 2048)

    var operation = author(env, 40)
    var reusable = operation^.effect[on_memory](storage)
    assert_equal(probe.value().calls.load(), 0)
    var first = take_item(reusable.run(env, Errors()))
    var second = take_item(reusable.run(env, Errors()))
    assert_equal(first.number, 40)
    assert_equal(second.number, 40)
    assert_equal(probe.value().calls.load(), 2)

    var composed = leaf[ReadOwned]().bind[Int, finish]()
    var once = composed.bind_input_once[on_memory](author(env, 40), storage)
    var result = once.run(env, Errors())
    var number: Int
    try:
        number = result^.take()
    except error:
        raise Error("raising author did not compose with Plan")
    assert_equal(number, 41)
    assert_equal(probe.value().continuations.load(), 1)

    var recovered = (
        ReadOwned.plan()
        .recover[recover]()
        .bind_input_once[on_memory](author(env, 0, 1), storage)
    )
    var recovery = take_item(recovered.run(env, Errors()))
    assert_equal(recovery.number, 99)
    assert_equal(probe.value().recoveries.load(), 1)

    var failing_author = author(env, 0, 1)
    var failed = failing_author^.effect[on_memory](storage)
    var failure = failed.run(env, Errors())
    var code = failure.visit(
        lambda (value: Item) -> Int: 0,
        lambda (error: Domain) -> Int: error.code,
    )
    assert_equal(code, 13)

    var before = probe.value().calls.load()
    var empty = PreparedMemory(0, 2048)
    var refused_author = author(env, 1)
    var refused = refused_author^.effect[on_memory](empty)
    assert_true(refused.run(env, Errors()).is_failure())
    assert_equal(probe.value().calls.load(), before)

    var old = OutcomeAuthor(7).effect[on_memory](storage)
    assert_true(old.run(env, Errors()).is_success())
    cancellation_case(controls, probe, 2)
    assert_equal(probe.value().recoveries.load(), 1)
    cancellation_case(controls, probe, 3)
    assert_equal(probe.value().recoveries.load(), 2)
