"""Deferred console text owns selected-region payload, not a native header."""
from std.testing import assert_equal, assert_true
from effect import (
    PreparedMemory,
    MemoryError,
    RegionalText,
    HasMemory,
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.services.console import (
    Console,
    ConsoleChannel,
    HasConsole,
    console_write,
)


@fieldwise_init
struct Recorder(Console):
    var calls: Int
    var bytes: Int

    def write(
        mut self, channel: ConsoleChannel, message: StringSpan
    ) raises Defect:
        self.calls += 1
        self.bytes = message.byte_length()


@fieldwise_init
struct Environment(HasConsole, HasMemory):
    comptime ConsoleType = Recorder
    var storage: PreparedMemory
    var output: Recorder

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def console(ref self) -> ref[self] Recorder:
        return self.output


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var error: Refusal) -> Int:
        return error.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, error: ProviderFailure) -> Int:
        return -2

    def defect(self, var error: Defect) -> Int:
        return -3

    def finalization(self, var error: Finalization[Int]) -> Int:
        return -4


def capacity(error: MemoryError) -> Int:
    return error.code


def main() raises:
    var source = String()
    for _ in range(100):
        source += "regional payload "
    var length = source.byte_length()
    var selected = PreparedMemory(4, 256)
    var sibling = PreparedMemory(16, 4096)
    var refused = console_write[Int, Environment, capacity](
        .output, source.copy(), selected
    )
    var rejected_env = Environment(selected.try_clone(), Recorder(0, 0))
    var outcome = refused.run(rejected_env, Errors())
    assert_true(outcome.is_failure())
    assert_equal(rejected_env.output.calls, 0)
    assert_equal(sibling.usage().active, 0)

    var text = RegionalText.from_text(StringSpan(source), sibling)
    assert_true(sibling.usage().active_payload >= length)
    var recipe = console_write[Int, Environment, capacity](
        .output, text^, sibling
    )
    _ = source^
    var env = Environment(sibling.try_clone(), Recorder(0, 0))
    assert_equal(env.output.calls, 0)
    _ = recipe.run(env, Errors()).take()
    assert_equal(env.output.calls, 1)
    assert_equal(env.output.bytes, length)
