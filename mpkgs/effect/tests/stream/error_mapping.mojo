"""Opening failures map E; runtime reasons keep their original channel."""
from std.collections import Array
from std.atomic import Atomic
from std.testing import assert_equal
from runtime import Policy, on_memory
from effectful import Env
from effect.core.computation import Exit
from effect.core.outcome import FailureReason, Defect
from effect.memory.storage import PreparedMemory
from effect.stream.iterable import from_iterable


def opening(input: Int, mut env: Env) -> Exit[Array[Int, 0], Int]:
    if input == 0:
        return Exit[Array[Int, 0], Int].failure(FailureReason[Int].expected(7))
    return Exit[Array[Int, 0], Int].failure(
        FailureReason[Int].defected(Defect(55, "opening failed"))
    )


def shifted(var error: Int) -> Int:
    return error + 10


def main() raises:
    var controls = PreparedMemory(1, 512)
    var seen = (
        controls.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var env = Env(
        PreparedMemory(16, 4096),
        PreparedMemory(2, 512),
        PreparedMemory(4, 1024),
        PreparedMemory(2, 512),
        seen^,
    )
    var construction = PreparedMemory(4, 4096)
    var source = from_iterable[Int, Int, Int, Env, 0, opening]().map_error[
        shifted
    ]()
    var expected = source.collect[0, on_memory](0, construction)
    var defect = source.collect[0, on_memory](1, construction)
    var expected_code = 0
    var defect_code = 0
    try:
        _ = expected.run(env, Policy()).take()
    except error:
        expected_code = error
    try:
        _ = defect.run(env, Policy()).take()
    except error:
        defect_code = error
    assert_equal(expected_code, 17)
    assert_equal(defect_code, -55)
    assert_equal(env.frames.usage().active, 0)
    print(
        "stream map_error: opening E mapped; defect retains runtime channel:"
        " PASS"
    )
