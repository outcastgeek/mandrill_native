"""Reusable scoped interpreter edges close shared resources before publication."""
from effect.scope.scoped import scoped
from effect.scope.shared import SharedScope
from effect.scope.acquisition import HasSharedScope, acquire_resource
from effect.scope.owner import ResourceValue
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import FailureReason, Refusal
from effect.runtime.async_run import start_effect
from effect.memory.storage import PreparedMemory, MemoryError
from std.testing import assert_equal
from std.atomic import Atomic
from acquisition import Control, Events, Acquire, Release, release, refusal
from policy import Policy


@fieldwise_init
struct Env(HasMemory, HasSharedScope):
    comptime E = Int
    var storage: PreparedMemory
    var authority: Optional[SharedScope[Int]]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def shared_scope(self) raises MemoryError -> SharedScope[Int]:
        return self.authority.value().try_clone()


def acquire(
    control: Control, mut env: Env
) raises FailureReason[Int] -> Acquire:
    try:
        var held = control.try_clone()
        _ = control._unsafe_mut_pointer()[].started.fetch_add(1)
        return Acquire(held^)
    except error:
        raise FailureReason[Int].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


def body(
    control: Control, scope: SharedScope[Int], mut env: Env
) raises FailureReason[Int] -> Effect[ResourceValue[Int], Int, Env]:
    try:
        env.authority = scope.try_clone()
        return acquire_resource[
            Control, Int, Env, Acquire, Release, acquire, release, refusal
        ](control.try_clone(), env.memory())
    except error:
        raise FailureReason[Int].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


def main() raises:
    verify_primary[False]()
    verify_primary[True]()
    var memory = PreparedMemory(48, 8192)
    var construction = PreparedMemory(8, 4096)
    var control = (
        memory.reserve[Events]()
        .initialize(
            Events(
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](1),
                Atomic[Int64](1),
            )
        )
        .share()
    )
    var program = scoped[Control, ResourceValue[Int], Int, Env, body, refusal](
        control.try_clone(), 1, construction
    )
    assert_equal(control.value().started.load(), Int64(0))
    var replay = program.try_clone_recipe(construction)
    var env = Env(memory.try_clone(), None)
    var driver, observer = start_effect(Policy(), program^, env^).take()
    assert_equal(driver.poll(), True)
    var result = observer.poll()
    assert_equal(
        result.value().visit(
            lambda (value: ResourceValue[Int]) -> Int: 0,
            lambda (error: Int) -> Int: error,
        ),
        -50,
    )
    assert_equal(control.value().acquired.load(), Int64(1))
    assert_equal(control.value().released.load(), Int64(1))
    _ = result^
    _ = driver^
    _ = observer^
    var env2 = Env(memory.try_clone(), None)
    var second = replay.run(env2, Policy())
    assert_equal(
        second.visit(
            lambda (value: ResourceValue[Int]) -> Int: 0,
            lambda (error: Int) -> Int: error,
        ),
        -50,
    )
    assert_equal(control.value().acquired.load(), Int64(2))
    assert_equal(control.value().released.load(), Int64(2))
    _ = second^
    _ = replay^
    _ = env2^
    _ = control^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)


from effect.core.outcome import PrimaryOutcome, Defect, ProviderFailure, Outcome
from effect.runtime.poll import RunContext


def fail_body(input: NoneType, mut env: Env) -> Outcome[Int, Int]:
    return Outcome[Int, Int].failure(7)


def primary_body(
    control: Control, scope: SharedScope[Int], mut env: Env
) raises FailureReason[Int] -> Effect[Int, Int, Env]:
    var observed: Control
    try:
        observed = control.try_clone()
    except error:
        raise FailureReason[Int].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )

    def cleanup(
        primary: PrimaryOutcome[Int],
    ) raises FailureReason[Int] {var observed^}:
        var error = primary.visit(
            lambda () -> Int: 0,
            lambda (value: Int) -> Int: value,
            lambda (defect: Defect) -> Int: -40,
            lambda () -> Int: -20,
            lambda (refusal: Refusal) -> Int: -1,
            lambda (provider: ProviderFailure) -> Int: -30,
        )
        observed._unsafe_mut_pointer()[].acquired.store(Int64(error))
        _ = observed._unsafe_mut_pointer()[].released.fetch_add(1)
        raise FailureReason[Int].expected(19)

    scope.add_finalizer(env.memory(), cleanup^)
    return Effect[Int, Int, Env].leaf[NoneType, fail_body, refusal](
        None, env.memory()
    )


def early_body(
    control: Control, scope: SharedScope[Int], mut env: Env
) raises FailureReason[Int] -> Effect[Int, Int, Env]:
    var result = primary_body(control, scope, env)
    var context = RunContext()
    _ = scope.poll_close(context)
    return result^


def verify_primary[early: Bool]() raises:
    var memory = PreparedMemory(40, 8192)
    var construction = PreparedMemory(8, 4096)
    var control = (
        memory.reserve[Events]()
        .initialize(
            Events(
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](1),
                Atomic[Int64](1),
            )
        )
        .share()
    )
    var env = Env(memory.try_clone(), None)
    var program: Effect[Int, Int, Env]
    comptime if early:
        program = scoped[Control, Int, Int, Env, early_body, refusal](
            control.try_clone(), 1, construction
        )
    else:
        program = scoped[Control, Int, Int, Env, primary_body, refusal](
            control.try_clone(), 1, construction
        )
    var result = program.run(env, Policy())
    assert_equal(
        result.visit(
            lambda (value: Int) -> Int: value, lambda (error: Int) -> Int: error
        ),
        -50,
    )
    assert_equal(control.value().acquired.load(), Int64(0 if early else 7))
    assert_equal(control.value().released.load(), Int64(1))
    _ = result^
    _ = program^
    _ = env^
    _ = control^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)
