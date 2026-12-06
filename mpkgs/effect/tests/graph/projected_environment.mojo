"""Per-run owned environment projection accepts move-only outer services."""
from std.testing import assert_equal
from effect.core.computation import (
    Effect,
    EffectConstruction,
    HasMemory,
    Exit,
    _GraphState,
)
from effect.core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.runtime.poll import PendingOperation, RunContext


@fieldwise_init
struct Calls(Movable):
    var projects: Int
    var leaves: Int


@fieldwise_init
struct Inner(HasMemory):
    var storage: PreparedMemory
    var calls: SharedSlot[Calls]
    var value: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct Outer(HasMemory):
    var storage: PreparedMemory
    var value: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def project(
    capture: SharedSlot[Calls], outer: Outer
) raises MemoryError -> Inner:
    capture._unsafe_mut_pointer()[].projects += 1
    return Inner(outer.storage.try_clone(), capture.try_clone(), outer.value)


def read(capture: NoneType, mut env: Inner) -> Outcome[Int, Int]:
    env.calls._unsafe_mut_pointer()[].leaves += 1
    return Outcome[Int, Int].success(env.value)


def capacity(error: MemoryError) -> Int:
    return -error.code


def success(var result: Exit[Int, Int]) raises -> Int:
    try:
        return result^.take()
    except reason:
        _ = reason^
        raise Error("expected projected result")


def once(var input: Int, mut env: Outer) -> Exit[Int, Int]:
    return Exit[Int, Int].success(input + env.value)


def consumed() -> Int:
    return 71


def repeated(var result: Exit[Int, Int]) raises -> Int:
    try:
        _ = result^.take()
    except reason:
        try:
            return reason^.take_expected()
        except other:
            _ = other^
            raise Error("expected consumed-input domain error")
    raise Error("expected consumed input")


@fieldwise_init
struct Acquired(Movable):
    var value: Int


@fieldwise_init
struct PendingAcquire(PendingOperation):
    comptime A = Acquired
    comptime E = FailureReason[Int]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Acquired, Self.E]]:
        return None

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Outcome[Acquired, Self.E]:
        return Outcome[Acquired, Self.E].success(Acquired(73))


def acquiring(capture: NoneType, mut env: Inner) -> PendingAcquire:
    return PendingAcquire()


def main() raises:
    comptime assert not conforms_to(
        Outer, Copyable
    ), "projection must not copy outer R"
    var memory = PreparedMemory(128, 16384)
    var calls = memory.reserve[Calls]().initialize(Calls(0, 0)).share()
    var outer = Outer(memory.try_clone(), 47)
    var source = Effect[Int, Int, Inner].leaf[NoneType, read, capacity](
        None, memory
    )
    var selected = EffectConstruction[Int, Outer](memory.try_clone(), capacity)
    var program = source^.provide_some_with_storage[
        SharedSlot[Calls], Outer, project
    ](selected, calls.try_clone())
    assert_equal(calls.value().projects, 0)
    assert_equal(success(program._unsafe_run_exit(outer)), 47)
    assert_equal(success(program._unsafe_run_exit(outer)), 47)
    assert_equal(calls.value().projects, 2)
    assert_equal(calls.value().leaves, 2)
    var one = Effect[Int, Int, Outer].once_reason_with_storage[
        Int, once, consumed
    ](selected, 1)
    assert_equal(success(one._unsafe_run_exit(outer)), 48)
    assert_equal(repeated(one._unsafe_run_exit(outer)), 71)
    var acquire = Effect[Acquired, Int, Inner].pending_reason[
        NoneType, PendingAcquire, acquiring, capacity
    ](None, memory)
    var provided = acquire^.provide_some_with_storage[
        SharedSlot[Calls], Outer, project
    ](selected, calls.try_clone())
    var graph = _GraphState[Acquired, Int, Outer]()
    var context = RunContext()
    assert_equal(
        Bool(graph._unsafe_poll_acquisition(provided, outer, context)), False
    )
    var settled = graph._unsafe_settle_acquisition_driver_loss(provided, outer)
    assert_equal(Bool(settled), True)
    var value: Acquired
    try:
        value = settled.take().take()
    except reason:
        _ = reason^
        raise Error("expected actual terminal acquired owner")
    assert_equal(value.value, 73)
