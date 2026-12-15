from effect.memory.storage import PreparedMemory
from std.testing import assert_equal


def main() raises:
    var memory = PreparedMemory(2, 512)
    var reservation = memory.reserve[Int]()
    var lease = reservation^.initialize(7)
    # expected-error: use of uninitialized value
    var second = reservation^.initialize(9)
    assert_equal(lease.value(), 7)
    assert_equal(second.value(), 9)
