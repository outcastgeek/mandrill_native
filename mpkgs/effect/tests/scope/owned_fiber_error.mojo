"""Shared observation preserves an affine domain error after scope close."""
from effect.scope.owner import ScopeOwner, OwnedFiber
from effect.core.outcome import (
    Outcome,
    PrimaryOutcome,
    FailureReason,
    Defect,
    Refusal,
    ProviderFailure,
    Finalization,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.concurrent.deferred import SharedExit
from effect.runtime.poll import PendingOperation, RunContext
from effect.memory.storage import PreparedMemory, SharedSlot
from std.atomic import Atomic
from std.testing import assert_equal

comptime Count = SharedSlot[Atomic[Int64]]


@fieldwise_init
struct AffineError(Movable):
    var count: Count
    var value: Int

    def __deinit__(deinit self):
        _ = self.count._unsafe_mut_pointer()[].fetch_add(1)


@fieldwise_init
struct Probe(PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[AffineError]
    var error: Optional[AffineError]

    @staticmethod
    def audit_capture():
        require_owned_capture[AffineError]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(57, "affine child lost"))

    def settle_driver_loss(mut self) -> Self.E:
        if self.error:
            return Self.E.expected(self.error.take())
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if not self.error:
            return None
        return Outcome[NoneType, Self.E].failure(
            Self.E.expected(self.error.take())
        )


def expected(error: AffineError) -> Int:
    return error.value


def read(reason: FailureReason[AffineError]) -> Int:
    return reason.visit[Int](
        expected,
        lambda (reason: Refusal) -> Int: -1,
        lambda () -> Int: -2,
        lambda (reason: ProviderFailure) -> Int: -3,
        lambda (reason: Defect) -> Int: -4,
        lambda (reason: Finalization[AffineError]) -> Int: -5,
    )


def verify_owned_error() raises:
    verify_abandoned_error()
    var counters = PreparedMemory(1, 256)
    var slot = counters.reserve[Atomic[Int64]]()
    var count = slot^.initialize(Atomic[Int64](0)).share()
    var memory = PreparedMemory(10, 2048)
    var scope = ScopeOwner[AffineError](suspending_releases=True)
    var context = RunContext()

    def start() raises FailureReason[AffineError] {count} -> Probe:
        try:
            return Probe(AffineError(count.try_clone(), 17))
        except:
            raise FailureReason[AffineError].defected(
                Defect(58, "counter refused")
            )

    var fiber: OwnedFiber[Probe, AffineError]
    try:
        fiber = scope.fork_owned(memory, context, start)
    except:
        raise Error("affine child refused")
    var shared_optional: Optional[SharedExit[NoneType, AffineError]]
    try:
        shared_optional = fiber.await_exit_shared(context)
    except:
        raise Error("affine observation refused")
    var shared = shared_optional.take()
    var report = scope.close_collect(PrimaryOutcome[AffineError].succeeded())
    assert_equal(report.count, 0)
    assert_equal(
        shared.visit[Int](lambda (value: NoneType) -> Int: 0, read), 17
    )
    assert_equal(count.value().load(), 0)
    _ = fiber^
    assert_equal(
        shared.visit[Int](lambda (value: NoneType) -> Int: 0, read), 17
    )
    _ = shared^
    assert_equal(count.value().load(), 1)
    _ = context^
    assert_equal(memory.usage().active, 0)


def main() raises:
    verify_owned_error()


def verify_abandoned_error() raises:
    var counters = PreparedMemory(1, 256)
    var count = (
        counters.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var memory = PreparedMemory(12, 2048)
    var context = RunContext()
    var scope = ScopeOwner[AffineError](suspending_releases=True)

    def start() raises FailureReason[AffineError] {count} -> Probe:
        try:
            return Probe(AffineError(count.try_clone(), 23))
        except:
            raise FailureReason[AffineError].defected(
                Defect(58, "counter refused")
            )

    var fiber: OwnedFiber[Probe, AffineError]
    try:
        fiber = scope.fork_owned(memory, context, start)
    except:
        raise Error("abandoned child refused")
    _ = scope^
    assert_equal(count.value().load(), Int64(0))
    var shared_optional: Optional[SharedExit[NoneType, AffineError]]
    try:
        shared_optional = fiber.await_exit_shared(context)
    except:
        raise Error("scope abandonment consumed child observation")
    var shared = shared_optional.take()
    assert_equal(
        shared.visit[Int](lambda (value: NoneType) -> Int: 0, read), 23
    )
    _ = fiber^
    assert_equal(count.value().load(), Int64(0))
    _ = shared^
    assert_equal(count.value().load(), Int64(1))
    _ = context^
    assert_equal(memory.usage().active, 0)
    _ = count^
    assert_equal(counters.usage().active, 0)
