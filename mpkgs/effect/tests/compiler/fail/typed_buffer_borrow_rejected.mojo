from effect.memory.buffer import PreparedValues
from effect.memory.storage import PreparedMemory


def main() raises:
    var memory = PreparedMemory(4, 256)
    var values = PreparedValues[Int](memory, 1)
    values.append(42)
    var span = values.mutable_span()
    values.truncate(0)
    # expected-error: use of invalidated interior reference 'values["element"]'
    print(span[0])
