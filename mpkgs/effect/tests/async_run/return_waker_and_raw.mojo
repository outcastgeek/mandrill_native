"""Unit tests for pure-Mojo ReturnWaker registration and RawEffectOperation."""

from std.atomic import Atomic
from std.os import abort
from std.testing import assert_equal, assert_false, assert_true
from effect.core.capture import UnsafeAuditedCapture
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import Defect, FailureReason, Outcome
from effect.memory.frames import RunFrames
from effect.memory.storage import (
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionKey,
    ReturnWaker,
    SharedSlot,
)
from effect.runtime.async_run import (
    RawEffectOperation,
    RunDriver,
    RunObserver,
    start_raw_effect,
)
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.wake import _RunWake


struct _WorkSeg:
    pass


struct _CleanupSeg:
    pass


struct _Counter(Movable, UnsafeAuditedCapture):
    var hits: Atomic[Int64]

    def __init__(out self):
        self.hits = Atomic[Int64](0)

    @staticmethod
    def audit_capture():
        pass


def _bump_counter(counter: _Counter):
    var ptr = Pointer[_Counter, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=counter))
    )
    _ = ptr[].hits.fetch_add(1)


@fieldwise_init
struct _Env(HasMemory, UnsafeAuditedCapture):
    var mem: PreparedMemory

    @staticmethod
    def audit_capture():
        pass

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


def _on_mem(error: MemoryError) -> Int:
    return -100 - error.code


def _ok_leaf(value: Int, mut env: _Env) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(value)


def _err_leaf(code: Int, mut env: _Env) -> Outcome[Int, Int]:
    return Outcome[Int, Int].failure(code)


@fieldwise_init
struct _ParkedOp(PendingOperation, UnsafeAuditedCapture):
    comptime A = Int
    comptime E = FailureReason[Int]
    var gate: SharedSlot[Atomic[Int64]]
    var wake_slot: SharedSlot[Optional[_RunWake]]

    @staticmethod
    def audit_capture():
        pass

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        if context.interrupted():
            return Outcome[Int, Self.E].failure(Self.E.interrupted())
        if self.gate.value().load() != 0:
            return Outcome[Int, Self.E].success(99)
        try:
            context._arm_wake(self.wake_slot._unsafe_mut_pointer()[])
        except error:
            return Outcome[Int, Self.E].failure(
                Self.E.defected(Defect(500, "arm_wake failed"))
            )
        return None

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(501, "lost"))


@fieldwise_init
struct _ParkedCapture(Movable, UnsafeAuditedCapture):
    var gate: SharedSlot[Atomic[Int64]]
    var wake_slot: SharedSlot[Optional[_RunWake]]

    @staticmethod
    def audit_capture():
        pass


def _make_parked(capture: _ParkedCapture, mut env: _Env) -> _ParkedOp:
    try:
        return _ParkedOp(
            capture.gate.try_clone(), capture.wake_slot.try_clone()
        )
    except:
        abort("unexpected clone failure in test")


def _unwrap_raw_start[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](
    var outcome: Outcome[
        Tuple[
            RunDriver[RawEffectOperation[A, E, R]],
            RunObserver[A, FailureReason[E]],
        ],
        FailureReason[E],
    ]
) raises -> Tuple[
    RunDriver[RawEffectOperation[A, E, R]], RunObserver[A, FailureReason[E]]
]:
    try:
        return outcome^.take()
    except reason:
        _ = reason^
        raise Error("start_raw_effect failed unexpectedly")


def _unwrap_raw_exit(
    var opt: Optional[Outcome[Int, FailureReason[Int]]]
) raises -> Int:
    var exit = opt.take()
    try:
        return exit^.take()
    except reason:
        _ = reason^
        raise Error("expected success exit")


def test_run_wake_return_waker() raises:
    var memory = PreparedMemory(32, 1024)
    var wake = _RunWake.prepare(memory)
    var counter = memory.reserve[_Counter]().initialize(_Counter()).share()

    # 1. Deferred notification fires ReturnWaker once.
    wake.register_waker(
        ReturnWaker.from_shared[_Counter, _bump_counter](counter.try_clone())
    )
    assert_equal(Int(counter.value().hits.load()), 0)
    wake.notify()
    assert_equal(Int(counter.value().hits.load()), 1)
    # Second notify does not refire consumed waker.
    wake.notify()
    assert_equal(Int(counter.value().hits.load()), 1)

    # 2. Ready-before-register race fires immediately without lost wake.
    wake.register_waker(
        ReturnWaker.from_shared[_Counter, _bump_counter](counter.try_clone())
    )
    assert_equal(Int(counter.value().hits.load()), 2)

    # 3. Replacing a parked waker drops previous owner cleanly, and close() fires current.
    wake.register_waker(
        ReturnWaker.from_shared[_Counter, _bump_counter](counter.try_clone())
    )
    wake.register_waker(
        ReturnWaker.from_shared[_Counter, _bump_counter](counter.try_clone())
    )
    assert_equal(Int(counter.value().hits.load()), 2)
    wake.close()
    assert_equal(Int(counter.value().hits.load()), 3)

    _ = counter^
    _ = wake^
    assert_equal(memory.usage().active, 0)


def test_raw_effect_operation_exits_and_waker() raises:
    var plan = MemoryPlan(2 * 1024 * 1024, alignment=64)
    var work_reg = plan.partition(Partition[_WorkSeg](128, 4096, alignment=64))
    var cleanup_reg = plan.partition(
        Partition[_CleanupSeg](64, 4096, alignment=64)
    )
    var sealed = plan^.seal()
    var work_mem = work_reg.select(RegionKey[_WorkSeg]()).try_clone()
    var cleanup_mem = cleanup_reg.select(RegionKey[_CleanupSeg]()).try_clone()

    # 1. Success path with explicit RunFrames.
    var ok_recipe = Effect[Int, Int, _Env].leaf[Int, _ok_leaf, _on_mem](
        42, work_mem
    )
    var ok_driver, ok_obs = _unwrap_raw_start(
        start_raw_effect(
            ok_recipe^,
            _Env(work_mem.try_clone()),
            wake=True,
            frames=RunFrames(work_mem.try_clone(), cleanup_mem.try_clone()),
        )
    )
    assert_true(ok_driver.poll())
    assert_equal(_unwrap_raw_exit(ok_obs.poll()), 42)
    _ = ok_driver^
    _ = ok_obs^

    # 2. Expected error preserved as FailureReason.expected(77).
    var err_recipe = Effect[Int, Int, _Env].leaf[Int, _err_leaf, _on_mem](
        77, work_mem
    )
    var err_driver, err_obs = _unwrap_raw_start(
        start_raw_effect(err_recipe^, _Env(work_mem.try_clone()), wake=True)
    )
    assert_true(err_driver.poll())
    var err_opt = err_obs.poll()
    var err_exit = err_opt.take()
    var expected_code = 0
    try:
        _ = err_exit^.take()
    except reason:
        try:
            expected_code = reason^.take_expected()
        except other:
            _ = other^
            raise Error("expected domain failure")
    assert_equal(expected_code, 77)
    _ = err_driver^
    _ = err_obs^

    # 3. Parked operation + ReturnWaker wake + completion.
    var gate = (
        work_mem.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var wake_slot = (
        work_mem.reserve[Optional[_RunWake]]().initialize(None).share()
    )
    var counter = work_mem.reserve[_Counter]().initialize(_Counter()).share()
    var parked_recipe = Effect[Int, Int, _Env].pending_reason[
        _ParkedCapture, _ParkedOp, _make_parked, _on_mem
    ](_ParkedCapture(gate.try_clone(), wake_slot.try_clone()), work_mem)
    var p_driver, p_obs = _unwrap_raw_start(
        start_raw_effect(parked_recipe^, _Env(work_mem.try_clone()), wake=True)
    )
    assert_false(p_driver.poll())
    assert_true(p_driver.wake_armed())
    assert_true(
        p_driver.register_waker(
            ReturnWaker.from_shared[_Counter, _bump_counter](
                counter.try_clone()
            )
        )
    )
    assert_equal(Int(counter.value().hits.load()), 0)
    gate._unsafe_mut_pointer()[].store(1)
    if case .some(ref w) = wake_slot.value():
        w.notify()
    assert_equal(Int(counter.value().hits.load()), 1)
    assert_true(p_driver.poll())
    assert_equal(_unwrap_raw_exit(p_obs.poll()), 99)
    _ = p_driver^
    _ = p_obs^
    _ = counter^
    _ = wake_slot^
    _ = gate^

    # 4. Cancellation produces raw FailureReason.interrupted().
    var gate2 = (
        work_mem.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var wake_slot2 = (
        work_mem.reserve[Optional[_RunWake]]().initialize(None).share()
    )
    var cancel_recipe = Effect[Int, Int, _Env].pending_reason[
        _ParkedCapture, _ParkedOp, _make_parked, _on_mem
    ](_ParkedCapture(gate2.try_clone(), wake_slot2.try_clone()), work_mem)
    var c_driver, c_obs = _unwrap_raw_start(
        start_raw_effect(cancel_recipe^, _Env(work_mem.try_clone()), wake=True)
    )
    assert_false(c_driver.poll())
    c_driver.request_cancel()
    assert_true(c_driver.poll())
    var c_opt = c_obs.poll()
    var c_exit = c_opt.take()
    var was_interrupted = False
    try:
        _ = c_exit^.take()
    except reason:
        was_interrupted = reason.is_interrupted()
    assert_true(was_interrupted)
    _ = c_driver^
    _ = c_obs^
    _ = wake_slot2^
    _ = gate2^

    assert_equal(work_mem.usage().active, 0)
    assert_equal(cleanup_mem.usage().active, 0)
    _ = work_mem^
    _ = cleanup_mem^
    _ = sealed^


def main() raises:
    test_run_wake_return_waker()
    test_raw_effect_operation_exits_and_waker()
    print("PASS: return_waker_and_raw")
