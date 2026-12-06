from effect.core.computation import Effect, EffectConstruction, Exit, HasMemory
from effect.core.outcome import FailureReason
from effect.memory.storage import MemoryError, PreparedMemory
from std.testing import assert_equal


@fieldwise_init
struct Environment(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def capacity(error: MemoryError) -> Int:
    return -error.code


def terminal(var value: Int) -> Exit[Int, Int]:
    return Exit[Int, Int].failure(FailureReason[Int].expected(value))


def terminal_in(var value: Int, mut env: Environment) -> Exit[Int, Int]:
    return terminal(value^)


def identity(var value: Int) -> Int:
    return value


def map_error(offset: Int, var error: Int) -> Int:
    return offset + error


def main() raises:
    var storage = PreparedMemory(32, 4096)
    var construction = EffectConstruction[Int, Environment].from_pool(
        storage, capacity
    )
    # An arbitrary full Exit callback supplies no finite cleanup witness,
    # even when this particular callback happens to return an expected error.
    var plain = Effect[Int, Int, Environment].sync_exit_once[
        Int, terminal, capacity
    ](7, storage)
    var mapped = plain^.map_error_with_storage[
        Int, Int, map_error, cleanup_bound=0
    ](construction, 10)
    var refusal = mapped.construction_error()
    assert_equal(Bool(refusal), True)
    assert_equal(refusal.value().code, MemoryError.UnsupportedRunContract)

    var selected = Effect[Int, Int, Environment].leaf_once_reason_with_storage[
        Int, terminal_in
    ](construction, 7)
    var selected_map = selected^.map_error_with_storage[
        Int, Int, map_error, cleanup_bound=0
    ](construction, 10)
    var selected_refusal = selected_map.construction_error()
    assert_equal(Bool(selected_refusal), True)
    assert_equal(
        selected_refusal.value().code, MemoryError.UnsupportedRunContract
    )

    # The pure-success once adapter still proves zero cleanup demand.
    var known = Effect[Int, Int, Environment].sync_once[
        Int, identity, capacity
    ](7, storage)
    var known_map = known^.map_error_with_storage[
        Int, Int, map_error, cleanup_bound=0
    ](construction, 10)
    assert_equal(Bool(known_map.construction_error()), False)
