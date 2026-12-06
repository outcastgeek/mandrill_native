from effect.scope.layer import Layer
from effect.scope.owner import ScopeOwner
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import Outcome
from std.testing import assert_equal


@fieldwise_init
struct Env(Movable):
    var events: Int


def refuse(error: MemoryError) -> Int:
    return -error.code


def combine(var first: Int, var second: Int) -> Int:
    return first + second


def first(
    capture: Int, mut scope: ScopeOwner[Int], mut env: Env
) -> Outcome[Int, Int]:
    env.events = env.events * 10 + 1
    return Outcome[Int, Int].success(20)


def second(
    capture: Int, mut scope: ScopeOwner[Int], mut env: Env
) -> Outcome[Int, Int]:
    env.events = env.events * 10 + 2
    return Outcome[Int, Int].success(22)


def main() raises:
    var memory = PreparedMemory(3, 512)
    var env = Env(0)
    var scope = ScopeOwner[Int]()
    var left = Layer[Env, Int, Int].make[build=first, on_memory=refuse](
        0, memory
    )
    var right = Layer[Env, Int, Int].make[build=second, on_memory=refuse](
        0, memory
    )
    var both = left^.merge[Int, Int, combine, refuse](right^, memory)
    assert_equal(env.events, 0)
    var result = both.build(scope, env)
    var value: Int
    try:
        value = result^.take()
    except:
        raise Error("layer merge failed")
    assert_equal(value, 42)
    assert_equal(env.events, 12)
