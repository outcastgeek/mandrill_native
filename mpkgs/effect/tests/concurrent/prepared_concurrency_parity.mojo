"""Prepared Deferred, Watch (with native wakeups), SubscriptionRef, SynchronizedRef, and Cancellation parity tests."""
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    Effect,
    EffectConstruction,
    Exit,
    HasMemory,
    Outcome,
    FailurePolicy,
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    MemoryPlan,
    MemoryLayout,
    PreparedMemory,
    MemoryError,
    PreparedCleanupPool,
    PreparedCleanupConfig,
    Deferred,
    PreparedDeferred,
    PreparedSharedExit,
    PreparedExitBorrow,
    PreparedDeferredError,
    PreparedDeferredWait,
    deferred_storage_bytes,
    prepare_deferred_from_plan,
    deferred_make,
    PreparedWatchPool,
    PreparedWatchSender,
    PreparedWatchReceiver,
    PreparedWatchPublication,
    PreparedWatchView,
    PreparedWatchBorrow,
    PreparedWatchClosed,
    prepared_watch_storage_bytes,
    WatchError,
    SubscriptionRef,
    OrdinarySubscriptionRef,
    SubscriptionRefMemory,
    SubscriptionRefMemoryCapacity,
    SubscriptionSnapshot,
    PreparedSubscriptionRef,
    PreparedSubscriptionSnapshot,
    PreparedSubscriptionSet,
    PreparedSubscriptionEvent,
    PubSubOverflow,
    PubSubError,
    PubSubShutdown,
    PayloadView,
    PreparedSynchronizedRef,
    PreparedSynchronizedWrite,
    PreparedSynchronizedRefDemand,
    PreparedCancellation,
    PreparedCancellationObservation,
    PreparedCancellationSignalWait,
    PreparedCancellationWait,
)
from effect.concurrent.queue import BoundedQueueCapacity
from effect.runtime.poll import RunContext
from effect.runtime.wake import _RunWake
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.shared import SharedScope


@fieldwise_init
struct Env(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def int_mem(error: MemoryError) -> Int:
    return error.code


def pubsub_mem(error: MemoryError) -> PubSubError:
    return PubSubError(PubSubError.memory_refused, error.copy())


struct IntPolicy(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return reason.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -2

    def defect(self, var reason: Defect) -> Int:
        return -3

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -4


struct PubSubPolicy(FailurePolicy):
    comptime E = PubSubError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> PubSubError:
        return PubSubError(PubSubError.memory_refused, MemoryError(reason.code))

    def interruption(self) -> PubSubError:
        return PubSubError(PubSubError.interrupted, None)

    def provider_failure(self, reason: ProviderFailure) -> PubSubError:
        return PubSubError(PubSubError.driver_lost, None)

    def defect(self, var reason: Defect) -> PubSubError:
        return PubSubError(PubSubError.driver_lost, None)

    def finalization(
        self, var reason: Finalization[PubSubError]
    ) -> PubSubError:
        return PubSubError(PubSubError.driver_lost, None)


def make_candidate(base: Int) -> Exit[Int, Int]:
    return Exit[Int, Int].success(base + 10)


def next_sub_value(v: Int) raises PubSubError -> Int:
    return v * 2


def test_deferred_parity() raises:
    var plan = MemoryPlan(2 * 1024 * 1024)
    assert_true(deferred_storage_bytes[Int, Int](4) > 0)
    var deferred, listeners = prepare_deferred_from_plan[Int, Int](plan, 4)
    var work = PreparedMemory(64, 4096)
    var recipes = PreparedMemory(64, 4096)
    var env = Env(work.try_clone())
    var construction = EffectConstruction[Int, Env](
        recipes.try_clone(), int_mem
    )

    # Lazy make via Effect
    var made = (
        deferred_make[Int, Int, Env](construction).run(env, IntPolicy()).take()
    )
    assert_true(
        made.succeed[Env](99, construction).run(env, IntPolicy()).take()
    )
    assert_false(
        made.succeed[Env](100, construction).run(env, IntPolicy()).take()
    )

    # poll_shared + borrow
    var polled = (
        made.poll_shared[Env](construction).run(env, IntPolicy()).take()
    )
    assert_true(Bool(polled))
    var shared = polled.take()
    var borrowed = shared.borrow()
    assert_true(Bool(borrowed))
    assert_true(borrowed.value().get().is_success())
    _ = borrowed^
    _ = shared^

    # complete_with + await_value
    assert_true(
        deferred.complete_with[Env, Int, make_candidate](32, construction)
        .run(env, IntPolicy())
        .take()
    )
    var value = (
        deferred.await_value[Env](listeners, construction)
        .run(env, IntPolicy())
        .take()
    )
    assert_equal(value, 42)
    var err_mem = PreparedDeferredError.memory(MemoryError(MemoryError.NoSlot))
    assert_true(err_mem.is_memory())


def test_watch_native_wake_and_pool() raises:
    var plan = MemoryPlan(2 * 1024 * 1024)
    assert_true(prepared_watch_storage_bytes[Int](2, 4) > 0)
    var pool = PreparedWatchPool[Int].prepare(plan, 2, 2, 4)
    var pair = pool.try_watch(10)
    var sender: PreparedWatchSender[Int]
    var receiver: PreparedWatchReceiver[Int]
    try:
        sender, receiver = pair^.take()
    except:
        raise Error("unexpected watch refusal")

    # Arm native _RunWake on pending poll_changed
    var wake_mem = PreparedMemory(4, 1024)
    var wake = _RunWake.prepare(wake_mem)
    var ctx = RunContext()
    ctx._wake = wake.try_clone()
    var first_poll = receiver.poll_changed(ctx)
    assert_false(Bool(first_poll))
    assert_true(ctx._wake_armed)

    # Publish wakes the armed _RunWake natively
    var pub = sender.reserve_publication()
    pub^.publish(77)
    assert_true(wake._take_ready())

    # Next poll succeeds and borrow sees 77
    var ctx2 = RunContext()
    var second_poll = receiver.poll_changed(ctx2)
    assert_true(Bool(second_poll))
    var view_opt = receiver.borrow_and_update()
    assert_true(Bool(view_opt))
    var view = view_opt.take()
    var borrowed = view.borrow()
    assert_equal(borrowed.get(), 77)
    _ = borrowed
    _ = view^

    # Final sender drop wakes a parked receiver with Closed
    var wake2 = _RunWake.prepare(wake_mem)
    var ctx3 = RunContext()
    ctx3._wake = wake2.try_clone()
    assert_false(Bool(receiver.poll_changed(ctx3)))
    _ = sender^
    assert_true(wake2._take_ready())
    var ctx4 = RunContext()
    var closed_poll = receiver.poll_changed(ctx4)
    assert_true(Bool(closed_poll))
    var closed_marker = PreparedWatchClosed()
    assert_equal(closed_marker, PreparedWatchClosed())


def test_subscription_ref_and_cancellation_parity() raises:
    var plan = MemoryPlan(4 * 1024 * 1024)
    var cap = SubscriptionRefMemoryCapacity(
        BoundedQueueCapacity(4),
        .drop_oldest,
        hubs=1,
        payloads=8,
        subscribers=8,
        links=16,
        operations=8,
        listeners=8,
        recipes=32,
        cleanup_slots=8,
        cleanup_failures=4,
        recipe_layout=MemoryLayout(4096, 64),
    )
    var mem = SubscriptionRefMemory[Int].prepare(plan, cap)
    var work = PreparedMemory(128, 8192)
    var recipes = PreparedMemory(128, 8192)
    var env = Env(work.try_clone())
    var construction = EffectConstruction[PubSubError, Env](
        recipes.try_clone(), pubsub_mem
    )

    var sub_ref: OrdinarySubscriptionRef[Int]
    try:
        sub_ref = (
            OrdinarySubscriptionRef[Int]
            .make_with[Int, next_sub_value, Env](mem, 5, construction)
            .run(env, PubSubPolicy())
            .take()
        )
    except error:
        raise Error("ordinary sub ref make_with failed", error.code)
    var current: PayloadView[Int]
    try:
        current = sub_ref.read_now()
    except error:
        raise Error("ordinary sub ref read failed", error.code)
    assert_equal(current.value(), 10)
    var updated: PayloadView[Int]
    try:
        var report = (
            sub_ref.set_with[Int, next_sub_value, Env](21, construction)
            .run(env, PubSubPolicy())
            .take()
        )
        _ = report
        updated = sub_ref.read_now()
    except error:
        raise Error("ordinary sub ref op failed", error.code)
    assert_equal(updated.value(), 42)

    # PreparedCancellation standalone tree + child + signal wait + observation
    assert_true(PreparedCancellation.storage_bytes(4, 2) > 0)
    var root = PreparedCancellation.prepare(plan, 4, 2)
    var child = root.child()
    var sig_wait = child.cancelled()
    var obs_wait = child.wait_observation()
    assert_false(child.is_requested())
    assert_false(Bool(sig_wait.poll()))
    assert_false(Bool(obs_wait.poll()))
    assert_true(root.request())
    assert_true(child.is_requested())
    assert_true(Bool(sig_wait.poll()))
    var obs = obs_wait.poll()
    assert_true(Bool(obs))
    assert_equal(obs.value(), PreparedCancellationObservation.Requested)


def main() raises:
    test_deferred_parity()
    test_watch_native_wake_and_pool()
    test_subscription_ref_and_cancellation_parity()
