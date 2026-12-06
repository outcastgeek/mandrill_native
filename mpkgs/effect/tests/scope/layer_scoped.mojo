"""A scoped layer hands acquisition into shared cleanup before native publication."""
from effect.scope.layer import Layer
from effect.scope.owner import ResourceValue, ScopeOwner
from effect.scope.shared import SharedScope, ScopeCloseStatus
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import Outcome, FailureReason, PrimaryOutcome, Refusal
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.async_run import start_effect, observe_run
from std.runtime._asyncrt import create_raising_task
from std.atomic import Atomic
from std.testing import assert_equal
from acquisition import Events, Control, Acquire, EffectAcquire
from policy import Policy


@fieldwise_init
struct Env(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def refusal(error: MemoryError) -> Int:
    return -error.code


def wrong_memory() -> Int:
    return 73


def acquire(control: Control, mut env: Env) -> EffectAcquire:
    try:
        var held = control.try_clone()
        _ = control._unsafe_mut_pointer()[].started.fetch_add(1)
        return EffectAcquire(Acquire(held^), None)
    except error:
        return EffectAcquire(
            None,
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            ),
        )


@fieldwise_init
struct Cleanup(PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[Int]
    var control: Control
    var resource: Int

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
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if context.interrupted() or self.resource != 42:
            return Outcome[NoneType, Self.E].failure(Self.E.expected(99))
        var ready = self.control.value().release_ready.load()
        if ready == 0:
            return None
        _ = self.control._unsafe_mut_pointer()[].released.fetch_add(1)
        if ready == 1:
            return Outcome[NoneType, Self.E].failure(Self.E.expected(19))
        return Outcome[NoneType, Self.E].success(None)


def release(
    control: Control, var value: Int, primary: PrimaryOutcome[Int]
) raises FailureReason[Int] -> Cleanup:
    try:
        var held = control.try_clone()
        _ = control._unsafe_mut_pointer()[].release_started.fetch_add(1)
        return Cleanup(held^, value)
    except error:
        raise FailureReason[Int].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


def use_resource(
    counter: SharedSlot[Atomic[Int64]], mut resource: ResourceValue[Int]
) -> Outcome[Int, Int]:
    var result = resource.with_value(lambda (value: Int) -> Int: value + 1)
    if not result:
        return Outcome[Int, Int].failure(17)
    _ = counter._unsafe_mut_pointer()[].fetch_add(1)
    return Outcome[Int, Int].success(result.take())


def main() raises:
    verify_direct_abandonment()
    verify[False, 2, 43]()
    verify[True, 2, -20]()
    verify[True, 1, -50]()


def verify[cancel: Bool, release_result: Int, expected: Int]() raises:
    var memory = PreparedMemory(48, 8192)
    var construction = PreparedMemory(16, 8192)
    var counters = PreparedMemory(1, 256)
    var used = (
        counters.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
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
    var acquisition = Effect[Int, Int, Env].pending_reason[
        Control, EffectAcquire, acquire, refusal
    ](control.try_clone(), construction)
    var layer = Layer[Env, Int, ResourceValue[Int]].scoped[
        T=Int, C=Control, Release=Cleanup, release=release, on_memory=refusal
    ](acquisition^, control.try_clone(), construction)
    var body = Effect[Int, Int, ResourceValue[Int]].leaf[
        SharedSlot[Atomic[Int64]], use_resource, refusal
    ](used.try_clone(), construction)
    var program = layer.provide_to[
        A=Int, on_memory=refusal, wrong_memory=wrong_memory
    ](body^, construction, 1)
    var env = Env(memory.try_clone())
    assert_equal(control.value().started.load(), Int64(0))
    var driver, observer = start_effect(Policy(), program^, env^).take()
    assert_equal(driver.poll(), False)
    assert_equal(control.value().started.load(), Int64(1))
    comptime if cancel:
        driver.request_cancel()
    control._unsafe_mut_pointer()[].ready.store(1)
    var remained_pending = not driver.poll()
    var release_started = control.value().release_started.load()
    var used_before_close = used.value().load()
    var task = create_raising_task(observe_run(observer))
    var was_ready = observer.is_ready()
    control._unsafe_mut_pointer()[].release_ready.store(Int64(release_result))
    var settled = driver.poll()
    var observed = task^.wait()
    # Retire the linear native observer before assertions can throw.
    assert_equal(remained_pending, True)
    assert_equal(was_ready, False)
    assert_equal(settled, True)
    assert_equal(release_started, Int64(1))
    assert_equal(used_before_close, Int64(0 if cancel else 1))
    assert_equal(control.value().released.load(), Int64(1))
    var code = 0
    if observed:
        code = observed.value().visit(
            lambda (value: Int) -> Int: value, lambda (error: Int) -> Int: error
        )
    assert_equal(code, expected)
    _ = observed^
    _ = driver^
    _ = observer^
    _ = layer^
    _ = control^
    _ = used^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)
    assert_equal(counters.usage().active, 0)


def verify_direct_abandonment() raises:
    var memory = PreparedMemory(40, 8192)
    var construction = PreparedMemory(16, 8192)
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
    var acquisition = Effect[Int, Int, Env].pending_reason[
        Control, EffectAcquire, acquire, refusal
    ](control.try_clone(), construction)
    var layer = Layer[Env, Int, ResourceValue[Int]].scoped[
        T=Int, C=Control, Release=Cleanup, release=release, on_memory=refusal
    ](acquisition^, control.try_clone(), construction)
    var owner = ScopeOwner[Int](suspending_releases=True)
    var retained = SharedScope[Int].from_owner(owner, memory)
    var env = Env(memory.try_clone())
    var built = layer.build(owner, env)
    var value: ResourceValue[Int]
    try:
        value = built^.take()
    except:
        raise Error("direct scoped layer build failed")
    assert_equal(
        value.with_value(lambda (resource: Int) -> Int: resource).value(), 42
    )
    assert_equal(Bool(retained.closed()), False)
    _ = owner^
    assert_equal(
        Bool(value.with_value(lambda (resource: Int) -> Int: resource)), False
    )
    assert_equal(retained.closed().value().kind, ScopeCloseStatus.Failed)
    assert_equal(control.value().release_started.load(), Int64(0))
    assert_equal(control.value().released.load(), Int64(0))
    _ = value^
    _ = retained^
    _ = env^
    _ = layer^
    _ = control^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)
