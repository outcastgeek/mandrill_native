from effect.concurrent.queue import offer_captured_effect
from effect.memory.storage import PreparedMemory
from effect_consumer import Environment, Errors, on_memory
from std.testing import assert_equal, assert_true


def main() raises:
    var recipes = PreparedMemory(4, 2048)
    var source = 41

    def factory() {var source} -> Int:
        return source + 1

    var program = offer_captured_effect[Environment, on_memory](
        factory, recipes
    )
    var environment = Environment()
    var policy = Errors()
    assert_true(program.run(environment, policy).is_success())
    var item = environment.queue().try_take_now()
    assert_equal(item.take().into_inner(), 42)
