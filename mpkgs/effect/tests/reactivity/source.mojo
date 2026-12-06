"""Reactive sources keep read/stream errors separate and changes self-contained."""
from std.testing import assert_equal, assert_true
from effect.core.computation import (
    Effect,
    EffectConstruction,
    HasMemory,
    _GraphState,
)
from effect.core.outcome import Outcome
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    MemoryPlan,
)
from effect.memory.buffer import PreparedValues
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.runtime.poll import RunContext
from effect.scope.shared import SharedScope
from effect.stream.cold import Chunk, EffectStreamReader, Stream, StreamReader
from effect.reactivity.source import EffectStreamSource, ReactiveStateSource


@fieldwise_init
struct Env(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct ReadError(Movable):
    var code: Int


@fieldwise_init
struct ChangeError(Movable):
    var code: Int


def read_capacity(error: MemoryError) -> ReadError:
    return ReadError(error.code)


def change_capacity(error: MemoryError) -> ChangeError:
    return ChangeError(error.code)


@fieldwise_init
struct State(Movable):
    var next: Int
    var opens: Int


@fieldwise_init
struct Cursor(EffectStreamReader, UnsafeAuditedCapture):
    comptime Item = Int
    comptime Error = ChangeError
    comptime Environment = Env
    var state: SharedSlot[State]

    @staticmethod
    def audit_capture():
        pass

    @staticmethod
    def step(
        state: SharedSlot[State], mut env: Env
    ) -> Outcome[Chunk[Int], ChangeError]:
        var pointer = state._unsafe_mut_pointer()
        var value = pointer[].next
        pointer[].next += 1
        return .success(Chunk[Int].one(value))

    @staticmethod
    def finish(
        state: SharedSlot[State], mut env: Env
    ) -> Outcome[NoneType, ChangeError]:
        return .success(None)

    def read(
        self, construction: EffectConstruction[ChangeError, Env]
    ) -> Effect[Chunk[Int], ChangeError, Env]:
        try:
            return Effect[Chunk[Int], ChangeError, Env]._leaf_with_storage[
                SharedSlot[State], Self.step
            ](construction, self.state.try_clone())
        except error:
            return .construction_refused(construction, error^)

    def close(
        self, construction: EffectConstruction[ChangeError, Env]
    ) -> Effect[NoneType, ChangeError, Env]:
        try:
            return Effect[NoneType, ChangeError, Env]._leaf_with_storage[
                SharedSlot[State], Self.finish
            ](construction, self.state.try_clone())
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct Factory(Movable, UnsafeAuditedCapture):
    var counts: SharedSlot[State]

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct Open(Movable, UnsafeAuditedCapture):
    var counts: SharedSlot[State]

    @staticmethod
    def audit_capture():
        pass


def open_cursor(input: Open, mut env: Env) -> Outcome[Cursor, ChangeError]:
    input.counts._unsafe_mut_pointer()[].opens += 1
    try:
        return .success(
            Cursor(
                env.memory().reserve[State]().initialize(State(1, 0)).share()
            )
        )
    except error:
        return .failure(change_capacity(error))


def make(
    factory: Factory,
    var scope: SharedScope[ChangeError],
    construction: EffectConstruction[ChangeError, Env],
) -> Effect[Cursor, ChangeError, Env]:
    try:
        return Effect[Cursor, ChangeError, Env]._leaf_with_storage[
            Open, open_cursor
        ](construction, Open(factory.counts.try_clone()))
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct Read(
    Movable, UnsafeAuditedCapture, def() -> Effect[Int, ReadError, Env]
):
    var construction: EffectConstruction[ReadError, Env]

    @staticmethod
    def audit_capture():
        pass

    @staticmethod
    def value(capture: NoneType, mut env: Env) -> Outcome[Int, ReadError]:
        return .success(41)

    def __call__(self) -> Effect[Int, ReadError, Env]:
        return Effect[Int, ReadError, Env]._leaf_with_storage[
            NoneType, Self.value
        ](self.construction, None)


@fieldwise_init
struct Changes(
    Movable, UnsafeAuditedCapture, def() -> Stream[Int, ChangeError, Env]
):
    var stream: Stream[Int, ChangeError, Env]

    @staticmethod
    def audit_capture():
        pass

    def __call__(self) -> Stream[Int, ChangeError, Env]:
        return self.stream.clone()


def run[
    A: Movable & Deinitable, E: Movable & Deinitable
](recipe: Effect[A, E, Env], mut env: Env) raises -> A:
    var driver = _GraphState[A, E, Env]()
    var context = RunContext()
    while True:
        if case .some(var result) = driver._unsafe_poll(recipe, env, context):
            try:
                return result^.take()
            except reason:
                raise Error("expected reactive source success")


def main() raises:
    var memory = PreparedMemory(512, 32768)
    var env = Env(memory.try_clone())
    var reading = EffectConstruction[ReadError, Env](
        memory.try_clone(), read_capacity
    )
    var changing = EffectConstruction[ChangeError, Env](
        memory.try_clone(), change_capacity
    )
    var counts = memory.reserve[State]().initialize(State(0, 0)).share()
    var stream = Stream[Int, ChangeError, Env].from_effect_factory[
        Cursor, Factory, make
    ](Factory(counts.try_clone()), changing)
    var source = EffectStreamSource[Int, ReadError, ChangeError, Env].new(
        Read(reading.try_clone()), Changes(stream^), memory
    )
    comptime assert conforms_to(type_of(source), ReactiveStateSource)
    comptime assert (
        type_of(source).ReadError == ReadError
        and type_of(source).StreamError == ChangeError
    )
    assert_equal(counts.value().opens, 0)
    var read = source.read()
    assert_equal(run(read, env), 41)
    assert_equal(counts.value().opens, 0)
    var plan = MemoryPlan(1 << 20)
    var cleanup = PreparedCleanupConfig[ChangeError].new(
        PreparedCleanupPool[ChangeError].prepare(plan, 4, 4), memory.try_clone()
    )
    var changes = source.changes(changing, cleanup)
    var first_scope = SharedScope[ChangeError].prepare(memory, 4)
    var second_scope = SharedScope[ChangeError].prepare(memory, 4)
    var opening = changes.open(first_scope)
    assert_equal(counts.value().opens, 0)
    var first = run(opening, env)
    var second = run(changes.open(second_scope), env)
    var repeated = run(opening, env)
    assert_equal(counts.value().opens, 3)
    var first_chunk = run(first.pull(), env)
    var second_chunk = run(second.pull(), env)
    assert_equal(first_chunk.take_next().or_else(-1), 1)
    assert_equal(second_chunk.take_next().or_else(-1), 1)
    var next = run(first.pull(), env)
    assert_equal(next.take_next().or_else(-1), 2)
    _ = run(first.close(), env)
    _ = run(second.close(), env)
    var repeated_chunk = run(repeated.pull(), env)
    assert_equal(repeated_chunk.take_next().or_else(-1), 1)
    _ = run(repeated.close(), env)
    var empty = Chunk[Int].values(PreparedValues[Int].empty())
    assert_true(not empty.is_end())
    assert_true(Chunk[Int].end().is_end())
