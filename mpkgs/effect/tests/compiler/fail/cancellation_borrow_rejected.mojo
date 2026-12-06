from effect.runtime.cancellation import Cancellation
from effect.memory.storage import PreparedMemory


def retire(var token: Cancellation):
    _ = token^


def main() raises:
    var memory = PreparedMemory(4, 2048)
    var token = Cancellation.prepare(memory)
    var borrowed = token.try_cancelled()
    retire(token^)
    # expected-error: uninitialized
    print(borrowed.is_ready())
