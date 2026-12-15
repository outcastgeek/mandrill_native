from max.gpu.host import DeviceContext
from effect.runtime.max_cpu import MAXCPUProvider
from effect.memory.storage import PreparedMemory
from std.testing import assert_false


def main() raises:
    var memory = PreparedMemory(1, 512)
    var contexts: Array[DeviceContext.CPU, 0] = []
    # expected-error: parallel width must be positive
    var provider = MAXCPUProvider[0](contexts^, memory)
    assert_false(provider.is_busy())
