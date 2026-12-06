"""A shared child outcome survives scope closure without copying its payload."""
from effect.scope.owner import ScopeOwner, OwnedFiber
from effect.core.outcome import Outcome, FailureReason, Defect
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.runtime.poll import PendingOperation, RunContext
from effect.concurrent.deferred import DeferredError, SharedExit
from effect.memory.storage import PreparedMemory, SharedSlot
from std.atomic import Atomic
from std.testing import assert_equal
from owned_fiber_error import verify_owned_error

comptime Count = SharedSlot[Atomic[Int64]]


@fieldwise_init
struct Token(Movable):
    var destroyed: Count
    var value: Int

    def __deinit__(deinit self):
        _ = self.destroyed._unsafe_mut_pointer()[].fetch_add(1)


@fieldwise_init
struct Probe(PendingOperation, UnsafeAuditedCapture):
    comptime A = Token
    comptime E = FailureReason[Int]
    var token: Optional[Token]
    var fail: Bool
    var done: Bool

    @staticmethod
    def audit_capture():
        require_owned_capture[Token]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(55, "child lost"))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        self.done = True
        if self.fail:
            return Outcome[Self.A, Self.E].failure(Self.E.expected(17))
        return Outcome[Self.A, Self.E].success(self.token.take())


def read(token: Token) -> Int:
    return token.value


def failed(reason: FailureReason[Int]) -> Int:
    return -1


def main() raises:
    verify_owned_error()
    var counters = PreparedMemory(1, 256)
    var slot = counters.reserve[Atomic[Int64]]()
    var destroyed = slot^.initialize(Atomic[Int64](0)).share()
    var memory = PreparedMemory(16, 2048)
    var scope = ScopeOwner[Int](suspending_releases=True)
    var context = RunContext()

    def start() raises FailureReason[Int] {destroyed} -> Probe:
        try:
            return Probe(Token(destroyed.try_clone(), 41), False, False)
        except:
            raise FailureReason[Int].defected(
                Defect(56, "counter retention refused")
            )

    var fiber: OwnedFiber[Probe, Int]
    try:
        fiber = scope.fork_owned(memory, context, start)
    except:
        raise Error("shared owned fiber admission failed")
    var shared_optional: Optional[SharedExit[Token, Int]]
    try:
        shared_optional = fiber.await_exit_shared(context)
    except:
        raise Error("shared owned fiber observation failed")
    var shared = shared_optional.take()
    var report = scope.close_collect(OutcomePrimary())
    assert_equal(report.count, 0)
    assert_equal(shared.visit[Int](read, failed), 41)
    assert_equal(destroyed.value().load(), 0)
    _ = fiber^
    assert_equal(shared.visit[Int](read, failed), 41)
    _ = shared^
    assert_equal(destroyed.value().load(), 1)
    _ = context^
    assert_equal(memory.usage().active, 0)
    context = RunContext()

    var unobserved = ScopeOwner[Int](suspending_releases=True)

    def start_failed() raises FailureReason[Int] -> Probe:
        return Probe(None, True, False)

    var other_fiber: OwnedFiber[Probe, Int]
    try:
        other_fiber = unobserved.fork_owned(memory, context, start_failed)
    except:
        raise Error("unobserved owned fiber admission failed")
    var other_report = unobserved.close_collect(OutcomePrimary())
    assert_equal(other_report.count, 1)
    var consumed = False
    try:
        _ = other_fiber.await_exit_shared(context)
    except error:
        consumed = error.code == DeferredError.Consumed
    assert_equal(consumed, True)
    _ = other_fiber^
    _ = other_report^
    _ = context^
    assert_equal(memory.usage().active, 0)


from effect.core.outcome import PrimaryOutcome


def OutcomePrimary() -> PrimaryOutcome[Int]:
    return PrimaryOutcome[Int].succeeded()
