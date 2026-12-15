from std.atomic import Atomic
from effect.stream.pull import (
    PreparedStreamPull,
    StreamAdmission,
    StreamBatch,
    collect_stream,
    take_stream,
)
from effect.core.computation import HasMemory, Exit
from effect.memory.storage import (
    PreparedMemory,
    SharedSlot,
    SlotLease,
    MemoryError,
)
from effect.core.outcome import (
    Outcome,
    FailureReason,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.runtime.poll import RunContext
from std.testing import assert_equal


@fieldwise_init
struct Probe(Movable):
    var factories: Atomic[Int64]
    var pulls: Atomic[Int64]
    var items: Atomic[Int64]
    var drops: Atomic[Int64]
    var closes: Atomic[Int64]
    var sources: Atomic[Int64]
    var initializations: Atomic[Int64]
    var transforms: Atomic[Int64]
    var predicates: Atomic[Int64]
    var mapped_drops: Atomic[Int64]


@fieldwise_init
struct Item(Movable):
    var number: Int
    var payload: SlotLease[Int]
    var probe: SharedSlot[Probe]

    def __deinit__(deinit self):
        _ = self.probe._unsafe_mut_pointer()[].drops.fetch_add(1)


@fieldwise_init
struct Source(PreparedStreamPull):
    comptime Item = Item
    comptime Error = Int
    var probe: SharedSlot[Probe]
    var payloads: PreparedMemory
    var next: Int
    var end: Int

    def __deinit__(deinit self):
        _ = self.probe._unsafe_mut_pointer()[].sources.fetch_add(1)

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.Item], Int]]:
        _ = self.probe._unsafe_mut_pointer()[].pulls.fetch_add(1)
        if self.next == self.end:
            return Exit[Optional[Self.Item], Int].success(None)
        try:
            var reservation = self.payloads.reserve[Int]()
            var retained = self.probe.try_clone()
            var value = self.next
            self.next += 1
            _ = self.probe._unsafe_mut_pointer()[].items.fetch_add(1)
            return Exit[Optional[Self.Item], Int].success(
                Item(value, reservation^.initialize(value), retained^)
            )
        except error:
            return Exit[Optional[Self.Item], Int].failure(
                FailureReason[Int].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Int]]:
        _ = self.probe._unsafe_mut_pointer()[].closes.fetch_add(1)
        return Exit[NoneType, Int].success(None)


@fieldwise_init
struct Env(HasMemory):
    var working: PreparedMemory
    var payloads: PreparedMemory
    var probe: SharedSlot[Probe]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.working


def source(count: Int, mut env: Env) -> Exit[Source, Int]:
    _ = env.probe._unsafe_mut_pointer()[].factories.fetch_add(1)
    try:
        return Exit[Source, Int].success(
            Source(
                env.probe.try_clone(), env.payloads.try_clone(), 1, count + 1
            )
        )
    except error:
        return Exit[Source, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


struct Policy(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var value: Refusal) -> Int:
        return -100 - value.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, value: ProviderFailure) -> Int:
        return -200

    def defect(self, var value: Defect) -> Int:
        return -value.code

    def finalization(self, var value: Finalization[Int]) -> Int:
        return -300


def on_memory(error: MemoryError) -> Int:
    return -900 - error.code


def number(item: Item) -> Int:
    return item.number


def probe(memory: PreparedMemory) raises MemoryError -> SharedSlot[Probe]:
    return (
        memory.reserve[Probe]()
        .initialize(
            Probe(
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
            )
        )
        .share()
    )


def unwrap[A: Movable & Deinitable](var value: Exit[A, Int]) raises -> A:
    try:
        return value^.take()
    except error:
        raise Error("unexpected structured exit")


def main() raises:
    var records = PreparedMemory(1, 512)
    var seen = probe(records)
    var env = Env(
        PreparedMemory(16, 1024), PreparedMemory(4, 512), seen.try_clone()
    )
    var construction = PreparedMemory(8, 1024)
    var recipe = collect_stream[Int, Source, Env, 3, source, on_memory](
        3, construction
    )
    assert_equal(seen._unsafe_mut_pointer()[].factories.load(), 0)
    var result = recipe.run(env, Policy())
    var batch = result^.take()
    assert_equal(len(batch), 3)
    assert_equal(batch.with_item(0, number).or_else(-1), 1)
    assert_equal(batch.with_item(2, number).or_else(-1), 3)
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 1)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 0)
    assert_equal(env.payloads.usage().active, 3)
    var first = batch.pop_front()
    assert_equal(first.value().number, 1)
    _ = batch^
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 2)
    assert_equal(env.payloads.usage().active, 1)
    _ = first^
    assert_equal(env.payloads.usage().active, 0)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 3)
    print(
        "Stream: cold bounded collection, ordered move-only payloads, output"
        " survives source, unread retirement"
    )
