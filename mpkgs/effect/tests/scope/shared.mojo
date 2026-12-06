"""One close drain, shared acknowledgement and owned noncopyable report custody."""
from effect.scope.shared import SharedScope, ScopeCloseStatus
from effect.scope.owner import ScopeFinalization
from effect.core.outcome import (
    PrimaryOutcome,
    FailureReason,
    Defect,
    Refusal,
    ProviderFailure,
)
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from std.atomic import Atomic
from std.testing import assert_equal


def refused(primary: PrimaryOutcome[Int]) -> Bool:
    return primary.visit(
        lambda () -> Bool: False,
        lambda (error: Int) -> Bool: False,
        lambda (defect: Defect) -> Bool: False,
        lambda () -> Bool: False,
        lambda (refusal: Refusal) -> Bool: True,
        lambda (provider: ProviderFailure) -> Bool: False,
    )


def main() raises:
    verify_pending()
    var memory = PreparedMemory(20, 8192)
    var counter = (
        memory.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var scope = SharedScope[Int].prepare(memory, 1)
    var alias = scope.try_clone()
    assert_equal(Bool(alias.closed()), False)
    var observed = alias.try_clone()
    var count = counter.try_clone()

    def cleanup(
        primary: PrimaryOutcome[Int],
    ) raises FailureReason[Int] {var observed^, var count^}:
        # This reenters metadata while cleanup is running; no lock spans callback.
        if not observed.is_open() and not observed.closed():
            _ = count._unsafe_mut_pointer()[].fetch_add(1)
        raise FailureReason[Int].expected(17)

    try:
        scope.add_finalizer(memory, cleanup^)
    except:
        raise Error("open finalizer refused")
    var rejected_count = counter.try_clone()

    def rejected(
        primary: PrimaryOutcome[Int],
    ) raises FailureReason[Int] {var rejected_count^}:
        if refused(primary):
            _ = rejected_count._unsafe_mut_pointer()[].fetch_add(10)
        raise FailureReason[Int].expected(19)

    var full = False
    try:
        alias.add_finalizer(memory, rejected^)
    except reason:
        try:
            _ = reason^.into_primary()
        except details:
            full = refused(details.primary) and details.cleanups.count() == 1
    assert_equal(full, True)
    assert_equal(counter.value().load(), Int64(10))
    scope.begin_close(PrimaryOutcome[Int].failed(7))
    alias.begin_close(PrimaryOutcome[Int].failed(9))
    var context = RunContext()
    var status = alias.poll_close(context)
    assert_equal(status.value().kind, ScopeCloseStatus.Failed)
    assert_equal(counter.value().load(), Int64(11))
    assert_equal(scope.closed().value().kind, ScopeCloseStatus.Failed)
    assert_equal(
        scope.poll_close(context).value().kind, ScopeCloseStatus.Failed
    )
    assert_equal(counter.value().load(), Int64(11))
    var report = alias._unsafe_take_report()
    assert_equal(report.value().cleanups.count(), 1)
    assert_equal(Bool(scope._unsafe_take_report()), False)
    assert_equal(
        report.value().primary.visit(
            lambda () -> Int: 0,
            lambda (error: Int) -> Int: error,
            lambda (defect: Defect) -> Int: 0,
            lambda () -> Int: 0,
            lambda (refusal: Refusal) -> Int: 0,
            lambda (provider: ProviderFailure) -> Int: 0,
        ),
        7,
    )
    _ = report^
    var closed_count = counter.try_clone()

    def late(
        primary: PrimaryOutcome[Int],
    ) raises FailureReason[Int] {var closed_count^}:
        if primary.is_defect():
            _ = closed_count._unsafe_mut_pointer()[].fetch_add(100)

    var closed = False
    try:
        scope.add_finalizer(memory, late^)
    except reason:
        try:
            closed = reason^.into_primary().is_defect()
        except:
            raise Error("unexpected closed cleanup failure")
    assert_equal(closed, True)
    assert_equal(counter.value().load(), Int64(111))
    _ = alias^
    _ = scope^
    _ = counter^
    assert_equal(memory.usage().active, 0)


from effect.runtime.poll import PendingOperation
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.outcome import Outcome
from effect.memory.storage import SharedSlot


@fieldwise_init
struct ReleaseCapture(Movable):
    var ready: SharedSlot[Atomic[Int64]]
    var count: SharedSlot[Atomic[Int64]]


@fieldwise_init
struct ReleaseOp(PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[Int]
    var capture: Optional[ReleaseCapture]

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
        if not self.capture:
            return Outcome[NoneType, Self.E].failure(Self.E.expected(98))
        if context.mask_depth == 0:
            return Outcome[NoneType, Self.E].failure(Self.E.expected(99))
        if self.capture.value().ready.value().load() == 0:
            return None
        _ = self.capture.value().count._unsafe_mut_pointer()[].fetch_add(1)
        return Outcome[NoneType, Self.E].failure(Self.E.expected(19))


def pending_release(
    capture: ReleaseCapture, primary: PrimaryOutcome[Int]
) -> ReleaseOp:
    _ = capture.count._unsafe_mut_pointer()[].fetch_add(10)
    try:
        return ReleaseOp(
            ReleaseCapture(capture.ready.try_clone(), capture.count.try_clone())
        )
    except:
        return ReleaseOp(None)


def verify_pending() raises:
    var memory = PreparedMemory(20, 8192)
    var ready = (
        memory.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var count = (
        memory.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var scope = SharedScope[Int].prepare(memory, 1)
    var alias = scope.try_clone()
    var registration = scope.register_release[
        ReleaseCapture, ReleaseOp, pending_release
    ](memory, ReleaseCapture(ready.try_clone(), count.try_clone()))
    var context = RunContext()
    assert_equal(count.value().load(), Int64(0))
    var accepted = registration.poll(context)
    assert_equal(accepted.value().is_success(), True)
    _ = accepted^
    _ = registration^
    assert_equal(count.value().load(), Int64(0))
    scope.begin_close(PrimaryOutcome[Int].failed(7))
    assert_equal(Bool(alias.poll_close(context)), False)
    assert_equal(count.value().load(), Int64(10))
    assert_equal(Bool(scope.closed()), False)
    context.request_cancel()
    assert_equal(Bool(scope.poll_close(context)), False)
    assert_equal(count.value().load(), Int64(10))
    ready._unsafe_mut_pointer()[].store(1)
    assert_equal(
        alias.poll_close(context).value().kind, ScopeCloseStatus.Failed
    )
    assert_equal(count.value().load(), Int64(11))
    var report = scope._unsafe_take_report()
    assert_equal(report.value().cleanups.count(), 1)
    _ = report^
    var late = alias.register_release[
        ReleaseCapture, ReleaseOp, pending_release
    ](memory, ReleaseCapture(ready.try_clone(), count.try_clone()))
    ready._unsafe_mut_pointer()[].store(0)
    assert_equal(Bool(late.poll(context)), False)
    assert_equal(count.value().load(), Int64(21))
    ready._unsafe_mut_pointer()[].store(1)
    var rejected = late.poll(context)
    var composite = False
    try:
        _ = rejected.take().take()
    except reason:
        try:
            _ = reason^.into_primary()
        except details:
            composite = (
                details.primary.is_defect() and details.cleanups.count() == 1
            )
    assert_equal(composite, True)
    assert_equal(count.value().load(), Int64(22))
    _ = late^
    _ = alias^
    _ = scope^
    _ = ready^
    _ = count^
    assert_equal(memory.usage().active, 0)
