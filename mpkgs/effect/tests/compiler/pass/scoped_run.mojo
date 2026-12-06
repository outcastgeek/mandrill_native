from effect import Outcome, PreparedMemory, ScopedRun, with_scoped_run
from effect.runtime.poll import PendingOperation, RunContext
from std.testing import assert_equal


@fieldwise_init
struct ReadLater[origin: MutOrigin](PendingOperation):
    comptime A = Pointer[Int, Self.origin]
    comptime E = Int
    var source: Self.A
    var started: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Int]]:
        if not self.started:
            self.started = True
            return None
        return Outcome[Self.A, Int].success(self.source)

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2

    def settle_driver_loss(mut self) -> Int:
        self.source[] += 1
        return self.driver_lost()


def consume[
    origin: MutOrigin
](mut run: ScopedRun[ReadLater[origin]],) -> Int:
    if run.poll() or not run.poll():
        return -3
    if case .some(var result) = run.take_result():
        try:
            var source = result^.take()
            return source[]
        except error:
            return error
    return -4


def leave_pending[
    origin: MutOrigin
](mut run: ScopedRun[ReadLater[origin]],) -> Int:
    return Int(run.poll())


def main() raises:
    var frames = PreparedMemory(3, 1024)
    var source = 42
    var result = with_scoped_run[use=consume[origin_of(source)]](
        frames, ReadLater(Pointer(to=source), False)
    )
    assert_equal(result, 42)
    assert_equal(frames.usage().active, 0)
    var abandoned = with_scoped_run[use=leave_pending[origin_of(source)]](
        frames, ReadLater(Pointer(to=source), False)
    )
    assert_equal(abandoned, 0)
    assert_equal(source, 43)
    assert_equal(frames.usage().active, 0)
