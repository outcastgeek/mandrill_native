from effect.memory.storage import PreparedMemory
from std.testing import assert_equal


def main() raises:
    var memory = PreparedMemory(2, 512)
    var reservation = memory.reserve[Int]()
    var lease = reservation^.initialize(7)
    assert_equal(lease.value(), 7)
