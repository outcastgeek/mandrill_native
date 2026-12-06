"""Restricted durable values and native binding roles; compile-only until gate opens."""
from std.testing import assert_equal
from effect.workflow.durable import Durable, DurableContext
from effect.core.computation import EffectConstruction, HasMemory
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.graph_future.binding import Binding


@fieldwise_init
struct Payload(Movable):
    var value: Int


@fieldwise_init
struct Problem(Movable):
    var code: Int


@fieldwise_init
struct Environment(HasMemory):
    var memory_: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_


def capacity(error: MemoryError) -> Problem:
    return Problem(-error.code)


def fresh(value: Int) -> Payload:
    return Payload(value)


def owned(var value: Payload) -> Payload:
    return value^


def plus(unused: NoneType, var value: Payload) -> Payload:
    return Payload(value.value + 1)


def remap(unused: NoneType, var error: Problem) -> Problem:
    return Problem(error.code + 10)


def next(
    construction: EffectConstruction[Problem, Environment], var value: Payload
) -> Durable[Payload, Problem, Environment]:
    return Durable[Payload, Problem, Environment].from_result_once(
        construction, Outcome[Payload, Problem].success(value^)
    )


def deferred(
    construction: EffectConstruction[Problem, Environment]
) -> Durable[Payload, Problem, Environment]:
    return Durable[Payload, Problem, Environment].succeed_with[Int, fresh](
        construction, 7
    )


def run(
    var program: Durable[Payload, Problem, Environment], mut env: Environment
) raises -> Payload:
    try:
        return program^._into_effect()._unsafe_run_exit(env).take()
    except reason:
        raise Error("expected durable success")


@export
def bind_durable(
    context: DurableContext[Problem, Environment],
    var program: Durable[Payload, Problem, Environment],
) -> Binding[Payload, Problem, Environment]:
    return context.bind(program^)


def main() raises:
    var env = Environment(PreparedMemory(256, 32768))
    var construction = EffectConstruction[Problem, Environment](
        env.memory().try_clone(), capacity
    )
    var reusable = Durable[Payload, Problem, Environment].succeed_with[
        Int, fresh
    ](construction, 4)
    var alias = reusable.try_clone(env.memory_)
    var mapped = reusable^.map[NoneType, Payload, plus](construction, None)
    var bound = mapped^.flat_map[
        EffectConstruction[Problem, Environment], Payload, next
    ](construction, construction.try_clone())
    var value = run(bound^, env)
    assert_equal(value.value, 5)
    value = run(alias^, env)
    assert_equal(value.value, 4)
    var one = Durable[Payload, Problem, Environment].succeed_once[
        Payload, owned
    ](construction, Payload(8))
    value = run(one^, env)
    assert_equal(value.value, 8)
    var lazy = Durable[Payload, Problem, Environment].defer[
        EffectConstruction[Problem, Environment], deferred
    ](construction, construction.try_clone())
    value = run(lazy^, env)
    assert_equal(value.value, 7)
    var failure = Durable[Payload, Problem, Environment].from_result_once(
        construction, Outcome[Payload, Problem].failure(Problem(2))
    )
    var changed = failure^.map_error[NoneType, Problem, remap](
        construction, None
    )
    try:
        _ = changed^._into_effect()._unsafe_run_exit(env).take()
    except reason:
        var error: Problem
        try:
            error = reason^.take_expected()
        except other:
            raise Error("expected durable domain error")
        assert_equal(error.code, 12)
