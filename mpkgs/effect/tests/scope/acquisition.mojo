"""Late successful acquisition installs release before cancellation or rejection."""
from effect.scope.acquisition import (
    acquire_resource,
    acquire_effect,
    ResourceAcquisition,
    HasSharedScope,
)
from effect.scope.shared import SharedScope, ScopeCloseStatus
from effect.scope.owner import ResourceValue
from effect.core.computation import HasMemory, Effect, Exit
from effect.core.outcome import Outcome, FailureReason, PrimaryOutcome
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.async_run import start_effect
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from std.atomic import Atomic
from std.testing import assert_equal
from policy import Policy


@fieldwise_init
struct Events(Movable):
    var started: Atomic[Int64]
    var acquired: Atomic[Int64]
    var release_started: Atomic[Int64]
    var released: Atomic[Int64]
    var ready: Atomic[Int64]
    var release_ready: Atomic[Int64]


comptime Control = SharedSlot[Events]


@fieldwise_init
struct Env(HasMemory, HasSharedScope):
    comptime E = Int
    var storage: PreparedMemory
    var authority: SharedScope[Int]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def shared_scope(self) raises MemoryError -> SharedScope[Int]:
        return self.authority.try_clone()


@fieldwise_init
struct Acquire(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var control: Control

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.expected(74)

    def request_interrupt(mut self):
        pass

    def settle_driver_loss(mut self) -> Self.E:
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        if self.control.value().ready.load() == 0:
            return None
        # A native acquire can complete successfully while cancellation arrives.
        _ = self.control._unsafe_mut_pointer()[].acquired.fetch_add(1)
        return Outcome[Int, Self.E].success(42)


@fieldwise_init
struct Release(PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[Int]
    var control: Control
    var resource: Int

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.expected(75)

    def request_interrupt(mut self):
        pass

    def settle_driver_loss(mut self) -> Self.E:
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if context.interrupted() or self.resource != 42:
            return Outcome[NoneType, Self.E].failure(Self.E.expected(99))
        if self.control.value().release_ready.load() == 0:
            return None
        _ = self.control._unsafe_mut_pointer()[].released.fetch_add(1)
        return Outcome[NoneType, Self.E].failure(Self.E.expected(19))


def acquire(
    control: Control, mut env: Env
) raises FailureReason[Int] -> Acquire:
    try:
        var owner = control.try_clone()
        _ = control._unsafe_mut_pointer()[].started.fetch_add(1)
        return Acquire(owner^)
    except error:
        raise FailureReason[Int].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


def release(
    control: Control, var resource: Int, primary: PrimaryOutcome[Int]
) raises FailureReason[Int] -> Release:
    try:
        var owner = control.try_clone()
        _ = control._unsafe_mut_pointer()[].release_started.fetch_add(1)
        return Release(owner^, resource)
    except error:
        raise FailureReason[Int].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


def refusal(error: MemoryError) -> Int:
    return -error.code


from effect.core.outcome import Refusal


def run_case(
    closed_during_acquire: Bool,
    already_closed: Bool = False,
    effect_acquisition: Bool = False,
) raises:
    var memory = PreparedMemory(32, 8192)
    var construction = PreparedMemory(8, 4096)
    var control = (
        memory.reserve[Events]()
        .initialize(
            Events(
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
            )
        )
        .share()
    )
    var scope = SharedScope[Int].prepare(memory, 1)
    if already_closed:
        var closing = RunContext()
        _ = scope.poll_close(closing)
    var env = Env(memory.try_clone(), scope.try_clone())
    var program: Effect[ResourceValue[Int], Int, Env]
    if effect_acquisition:
        var inner = Effect[Int, Int, Env].pending_reason[
            Control, EffectAcquire, make_effect_acquire, refusal
        ](control.try_clone(), construction)
        program = acquire_effect[Control, Int, Env, Release, release, refusal](
            inner^, control.try_clone(), construction
        )
    else:
        program = acquire_resource[
            Control, Int, Env, Acquire, Release, acquire, release, refusal
        ](control.try_clone(), construction)
    var driver, observer = start_effect(Policy(), program^, env^).take()
    assert_equal(driver.poll(), False)
    assert_equal(control.value().started.load(), Int64(1))
    var context = RunContext()
    if closed_during_acquire and not already_closed:
        scope.begin_close(PrimaryOutcome[Int].succeeded())
        assert_equal(
            scope.poll_close(context).value().kind, ScopeCloseStatus.Clean
        )
    driver.request_cancel()
    control._unsafe_mut_pointer()[].ready.store(1)
    var first = driver.poll()
    assert_equal(control.value().acquired.load(), Int64(1))
    if closed_during_acquire:
        assert_equal(first, False)
        assert_equal(control.value().release_started.load(), Int64(1))
        assert_equal(Bool(observer.poll()), False)
        control._unsafe_mut_pointer()[].release_ready.store(1)
        assert_equal(driver.poll(), True)
        var result = observer.poll()
        assert_equal(
            result.value().visit(
                lambda (value: ResourceValue[Int]) -> Int: 0,
                lambda (error: Int) -> Int: error,
            ),
            -50,
        )
        _ = result^
    else:
        assert_equal(first, True)
        assert_equal(control.value().release_started.load(), Int64(0))
        var result = observer.poll()
        assert_equal(
            result.value().visit(
                lambda (value: ResourceValue[Int]) -> Int: 0,
                lambda (error: Int) -> Int: error,
            ),
            -20,
        )
        _ = result^
        assert_equal(Bool(scope.poll_close(context)), False)
        control._unsafe_mut_pointer()[].release_ready.store(1)
        assert_equal(
            scope.poll_close(context).value().kind, ScopeCloseStatus.Failed
        )
    assert_equal(control.value().released.load(), Int64(1))
    var report = scope._unsafe_take_report()
    _ = report^
    _ = driver^
    _ = observer^
    _ = scope^
    _ = control^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)


def main() raises:
    run_case(False)
    run_case(True)
    run_case(True, True)
    run_case(False, False, True)
    run_case(True, False, True)
    run_case(True, True, True)
    verify_sync_effect()
    verify_refusal()


def verify_refusal() raises:
    var memory = PreparedMemory(24, 8192)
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
    var scope = SharedScope[Int].prepare(memory, 0)
    var env = Env(memory.try_clone(), scope.try_clone())
    var program = acquire_resource[
        Control, Int, Env, Acquire, Release, acquire, release, refusal
    ](control.try_clone(), construction)
    var driver, observer = start_effect(Policy(), program^, env^).take()
    assert_equal(driver.poll(), True)
    var result = observer.poll()
    assert_equal(
        result.value().visit(
            lambda (value: ResourceValue[Int]) -> Int: 0,
            lambda (error: Int) -> Int: error,
        ),
        -MemoryError.NoSlot,
    )
    assert_equal(control.value().started.load(), Int64(0))
    assert_equal(control.value().acquired.load(), Int64(0))
    assert_equal(control.value().release_started.load(), Int64(0))
    _ = result^
    _ = driver^
    _ = observer^
    _ = scope^
    _ = control^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)


@fieldwise_init
struct EffectAcquire(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var operation: Optional[Acquire]
    var initial: Optional[Self.E]

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.expected(74)

    def request_interrupt(mut self):
        pass

    def settle_driver_loss(mut self) -> Self.E:
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        if self.initial:
            return Outcome[Int, Self.E].failure(self.initial.take())
        return self.operation.value().poll(context)


def make_effect_acquire(control: Control, mut env: Env) -> EffectAcquire:
    try:
        return EffectAcquire(acquire(control, env), None)
    except reason:
        return EffectAcquire(None, reason^)


def sync_acquire(
    control: Control, mut env: Env, mut context: RunContext
) -> Exit[Int, Int]:
    _ = control._unsafe_mut_pointer()[].started.fetch_add(1)
    _ = control._unsafe_mut_pointer()[].acquired.fetch_add(1)
    context.request_cancel()
    return Exit[Int, Int].success(42)


def verify_sync_effect() raises:
    var memory = PreparedMemory(32, 8192)
    var construction = PreparedMemory(12, 4096)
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
    var scope = SharedScope[Int].prepare(memory, 1)
    var env = Env(memory.try_clone(), scope.try_clone())
    var inner = Effect[Int, Int, Env].leaf_context[
        Control, sync_acquire, refusal
    ](control.try_clone(), construction)
    var program = acquire_effect[Control, Int, Env, Release, release, refusal](
        inner^, control.try_clone(), construction
    )
    var driver, observer = start_effect(Policy(), program^, env^).take()
    assert_equal(driver.poll(), True)
    var result = observer.poll()
    assert_equal(
        result.value().visit(
            lambda (value: ResourceValue[Int]) -> Int: 0,
            lambda (error: Int) -> Int: error,
        ),
        -20,
    )
    assert_equal(control.value().acquired.load(), Int64(1))
    assert_equal(control.value().release_started.load(), Int64(0))
    var context = RunContext()
    assert_equal(
        scope.poll_close(context).value().kind, ScopeCloseStatus.Failed
    )
    assert_equal(control.value().released.load(), Int64(1))
    var report = scope._unsafe_take_report()
    _ = report^
    _ = result^
    _ = driver^
    _ = observer^
    _ = scope^
    _ = control^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)
