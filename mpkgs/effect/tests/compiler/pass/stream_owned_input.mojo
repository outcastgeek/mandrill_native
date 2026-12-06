from effect.core.computation import Effect, HasMemory, Exit
from effect.stream.pull import PreparedStreamPull, StreamBatch, take_stream
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.runtime.poll import RunContext
from std.testing import assert_equal


@fieldwise_init
struct Source(PreparedStreamPull):
    comptime Item = Int
    comptime Error = Int
    var value: Int
    var emitted: Bool

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Int], Int]]:
        if self.emitted:
            return Exit[Optional[Int], Int].success(None)
        self.emitted = True
        return Exit[Optional[Int], Int].success(self.value)

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Int]]:
        return Exit[NoneType, Int].success(None)


@fieldwise_init
struct Env(HasMemory):
    var backing: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


struct Policy(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var value: Refusal) -> Int:
        return -value.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, value: ProviderFailure) -> Int:
        return -2

    def defect(self, var value: Defect) -> Int:
        return -3

    def finalization(self, var value: Finalization[Int]) -> Int:
        return -4


def refuse(error: MemoryError) -> Int:
    return -error.code


def make_source[C: def() -> Int](reader: C, mut env: Env) -> Exit[Source, Int]:
    return Exit[Source, Int].success(Source(reader(), False))


def build(mut storage: PreparedMemory) -> Effect[StreamBatch[Int, 1], Int, Env]:
    var message = String("owned input")

    def reader() {var message} -> Int:
        return message.byte_length()

    return take_stream[
        type_of(reader), Source, Env, 1, make_source[type_of(reader)], refuse
    ](reader^, storage)


def number(value: Int) -> Int:
    return value


def main() raises:
    var construction = PreparedMemory(2, 1024)
    var env = Env(PreparedMemory(16, 1024))
    var program = build(construction)
    var first = program.run(env, Policy()).take()
    var second = program.run(env, Policy()).take()
    assert_equal(first.with_item(0, number).or_else(-1), 11)
    assert_equal(second.with_item(0, number).or_else(-1), 11)
