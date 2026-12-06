"""Opening/per-pull projection timing and original cleanup environment."""
from std.atomic import Atomic
from std.testing import assert_equal
from runtime import Policy, on_memory
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import HasMemory, Exit
from effect.core.outcome import FailureReason, Refusal
from effect.memory.storage import PreparedMemory, SharedSlot
from effect.runtime.poll import RunContext
from effect.stream.pull import PreparedStreamPull
from effect.stream.stream_transform import stream_plan


@fieldwise_init
struct Seen(Movable, UnsafeAuditedCapture):
    var projections: Atomic[Int64]
    var cleanup: Atomic[Int64]

    @staticmethod
    def audit_capture():
        # Concrete inline atomic scalars, no application pointees.
        pass


@fieldwise_init
struct Outer(HasMemory):
    var frames: PreparedMemory
    var seen: SharedSlot[Seen]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct Inner(HasMemory):
    var frames: PreparedMemory
    var seen: SharedSlot[Seen]
    var selected: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def retain(mut env: Outer) -> Exit[Outer, Int]:
    try:
        return Exit[Outer, Int].success(
            Outer(env.frames.try_clone(), env.seen.try_clone())
        )
    except error:
        return Exit[Outer, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 1, error.code)
            )
        )


def project(mut env: Outer) -> Exit[Inner, Int]:
    var selected = (
        Int(env.seen._unsafe_mut_pointer()[].projections.fetch_add(1)) + 1
    )
    try:
        return Exit[Inner, Int].success(
            Inner(env.frames.try_clone(), env.seen.try_clone(), selected)
        )
    except error:
        return Exit[Inner, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 1, error.code)
            )
        )


@fieldwise_init
struct Source(PreparedStreamPull):
    comptime Item = Int
    comptime Error = Int
    var seen: SharedSlot[Seen]
    var opening: Int
    var index: Int
    var selected: Int
    var pending: Bool

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Int], Int]]:
        return Exit[Optional[Int], Int].failure(
            FailureReason[Int].expected(-999)
        )

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Int]]:
        return Exit[NoneType, Int].success(None)


def source(input: Int, mut env: Inner) -> Exit[Source, Int]:
    try:
        return Exit[Source, Int].success(
            Source(env.seen.try_clone(), env.selected, 0, 0, False)
        )
    except error:
        return Exit[Source, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 1, error.code)
            )
        )


def pull(
    mut source: Source, mut env: Inner, mut context: RunContext
) -> Optional[Exit[Optional[Int], Int]]:
    if source.index == 2:
        return Exit[Optional[Int], Int].success(None)
    if not source.pending:
        source.selected = env.selected
        source.pending = True
        return None
    if source.selected != env.selected:
        return Exit[Optional[Int], Int].failure(
            FailureReason[Int].expected(-998)
        )
    source.pending = False
    source.index += 1
    return Exit[Optional[Int], Int].success(env.selected)


def close(
    mut source: Source, mut env: Inner, mut context: RunContext
) -> Optional[Exit[NoneType, Int]]:
    source.seen._unsafe_mut_pointer()[].cleanup.store(Int64(env.selected))
    if source.opening != env.selected:
        return Exit[NoneType, Int].failure(FailureReason[Int].expected(-997))
    return source.poll_close(context)


def main() raises:
    var memory = PreparedMemory(32, 4096)
    var seen = (
        memory.reserve[Seen]()
        .initialize(Seen(Atomic(Int64(0)), Atomic(Int64(0))))
        .share()
    )
    var env = Outer(memory.try_clone(), seen.try_clone())
    var construction = PreparedMemory(2, 4096)
    var input = stream_plan[Int, Source, Inner, source]()
    var adapted = input.provide_some[Outer, project, retain, pull, close]()
    var program = adapted.collect[2, on_memory](0, construction)
    assert_equal(seen.value().projections.load(), 0)
    var result = program.run(env, Policy()).take()
    assert_equal(
        result.with_item(0, lambda (value: Int) -> Int: value).or_else(-1), 2
    )
    assert_equal(
        result.with_item(1, lambda (value: Int) -> Int: value).or_else(-1), 3
    )
    assert_equal(seen.value().projections.load(), 4)
    assert_equal(seen.value().cleanup.load(), 1)
    _ = result^
    assert_equal(memory.usage().active, 1)
    _ = seen
    print(
        "stream provide_some: open+per-pull projections, pending retains"
        " selected R, close sees acquisition R: PASS"
    )
