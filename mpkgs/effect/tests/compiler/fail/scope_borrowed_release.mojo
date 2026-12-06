from effect.scope.owner import ScopeOwner
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import CleanupFailure, Defect, Refusal, ProviderFailure
from std.testing import assert_equal


def install(mut scope: ScopeOwner[Int], memory: PreparedMemory) raises Int:
    var message = String("owned release capture")

    def acquire() raises Int -> Int:
        return 42

    def release(var value: Int) raises Int {message}:
        raise message.byte_length()

    def refuse(error: MemoryError) -> Int:
        return -error.code

    # expected-error: stored capture contains a borrowed reference
    _ = scope.acquire(memory, acquire, release, refuse)


def main() raises:
    var memory = PreparedMemory(4, 1024)
    var scope = ScopeOwner[Int]()
    try:
        install(scope, memory)
    except:
        raise Error("unexpected acquisition refusal")
    var observed = 0

    def expected(error: Int) -> Int:
        return error

    def defect(error: Defect) -> Int:
        return -1

    def interrupted() -> Int:
        return -2

    def refusal(error: Refusal) -> Int:
        return -3

    def provider(error: ProviderFailure) -> Int:
        return -4

    def failed(var error: CleanupFailure[Int]) {mut observed}:
        observed = error.visit[Int](
            expected, defect, interrupted, refusal, provider
        )

    scope.close(failed)
    assert_equal(observed, 21)
    assert_equal(memory.usage().active, 0)
