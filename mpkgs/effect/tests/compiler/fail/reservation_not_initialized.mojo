from effect.memory.storage import PreparedMemory
from std.testing import assert_equal


def main() raises:
    var memory = PreparedMemory(2, 512)
    var reservation = memory.reserve[Int]()
    # expected-error: has no attribute
    assert_equal(reservation.value(), 7)
