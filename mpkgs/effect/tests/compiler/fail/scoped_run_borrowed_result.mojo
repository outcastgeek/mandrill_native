from effect import Outcome, PreparedMemory, ScopedRun, with_scoped_run
from effect.runtime.poll import PendingOperation, RunContext


@fieldwise_init
struct ReadLocal[origin: ImmOrigin](PendingOperation):
    comptime A = Pointer[Int, Self.origin]
    comptime E = Int
    var source: Self.A

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Int]]:
        return Outcome[Self.A, Int].success(self.source)

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


def escape[
    origin: ImmOrigin
](
    mut run: ScopedRun[ReadLocal[origin]],
) -> Optional[
    Outcome[Pointer[Int, origin], Int]
]:
    _ = run.poll()
    return run.take_result()


def main() raises:
    var frames = PreparedMemory(3, 1024)
    var source = 42
    var pointer = Pointer(to=source).as_imm()
    # expected-error: stored capture contains a borrowed reference
    _ = with_scoped_run[use=escape[origin_of(pointer[])]](
        frames, ReadLocal(pointer)
    )
