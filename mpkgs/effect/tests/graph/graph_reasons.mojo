from effect.core.computation import Effect, Exit, HasMemory
from effect.memory.storage import PreparedMemory, MemoryError, Reservation
from effect.core.outcome import (
    Outcome,
    FailureReason,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    PrimaryOutcome,
    CleanupFailure,
    CleanupRecord,
    ReadyCleanup,
)
from std.testing import assert_equal


@fieldwise_init
struct Env(HasMemory):
    var storage: PreparedMemory
    var child_storage: PreparedMemory
    var callbacks: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int
    var calls: Pointer[Int, MutUnsafeUntrackedOrigin]

    def refusal(self, var reason: Refusal) -> Int:
        self.calls[] += 1
        return -reason.code

    def interruption(self) -> Int:
        self.calls[] += 1
        return -20

    def provider_failure(self, reason: ProviderFailure) -> Int:
        self.calls[] += 1
        return -30

    def defect(self, var reason: Defect) -> Int:
        self.calls[] += 1
        return -40

    def finalization(self, var reason: Finalization[Int]) -> Int:
        self.calls[] += 1
        return -50 - reason.cleanups.count()


def refusal(error: MemoryError) -> Int:
    return -error.code


def source(kind: Int, mut env: Env) -> Exit[Int, Int]:
    env.callbacks += 1
    if kind == 1:
        return Exit[Int, Int].failure(FailureReason[Int].expected(7))
    if kind == 2:
        return Exit[Int, Int].failure(
            FailureReason[Int].defected(Defect(77, "defect"))
        )
    if kind == 3:
        return Exit[Int, Int].failure(FailureReason[Int].interrupted())
    if kind == 4:
        return Exit[Int, Int].failure(
            FailureReason[Int].provider_failed(ProviderFailure(1, 9))
        )
    if kind == 5:
        var first: Reservation[CleanupRecord[Int]]
        var second: Reservation[CleanupRecord[Int]]
        var third: Reservation[CleanupRecord[Int]]
        try:
            first = env.storage.reserve[CleanupRecord[Int]]()
            second = env.storage.reserve[CleanupRecord[Int]]()
            third = env.storage.reserve[CleanupRecord[Int]]()
        except error:
            return Exit[Int, Int].failure(
                FailureReason[Int].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )
        var report = Finalization[Int](
            PrimaryOutcome[Int].failed(7),
            ReadyCleanup[Int](first^, CleanupFailure[Int].failure(8)),
        )
        report.append_cleanup(
            ReadyCleanup[Int](second^, CleanupFailure[Int].failure(9))
        )
        report.append_cleanup(
            ReadyCleanup[Int](third^, CleanupFailure[Int].failure(10))
        )
        return Exit[Int, Int].failure(
            FailureReason[Int].finalization_failed(report^)
        )
    return Exit[Int, Int].success(42)


def recover(var error: Int) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(99)


def map_error(var error: Int) -> Int:
    return error + 1


def child_refusal(error: MemoryError) -> Int:
    return 100 + error.code


def refused_child(value: Int, mut env: Env) -> Effect[Int, Int, Env]:
    env.callbacks += 1
    return Effect[Int, Int, Env].succeed[child_refusal](
        value, env.child_storage
    )


def recognise_child_refusal(var error: Int) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(error + 200)


def preflight_capacity(error: MemoryError) -> Int:
    return 700 + error.code


def child_body(value: Int, mut env: Env) -> Outcome[String, Int]:
    env.callbacks += 100
    return Outcome[String, Int].success(String(value))


def child_with_preflight(
    var value: Int, mut env: Env
) -> Effect[String, Int, Env]:
    env.callbacks += 1
    return (
        Effect[String, Int, Env]
        .leaf[Int, child_body, refusal](value, env.child_storage)
        .map_error[Int, map_error, preflight_capacity](env.child_storage)
        .map_error[Int, map_error, preflight_capacity](env.child_storage)
    )


def recover_preflight(var error: Int) -> Outcome[String, Int]:
    return Outcome[String, Int].success(String(error + 100))


comptime LargeResult = Array[Int, 256]


def make_large(var value: Int) -> LargeResult:
    return LargeResult(fill=value)


def reduce_large(var value: LargeResult) -> Int:
    return value[0]


def verify_incompatible_intermediate(policy: Policy) raises:
    var recipes = PreparedMemory(8, 1024)
    var env = Env(PreparedMemory(2, 1024), PreparedMemory(0, 1024), 0)
    var program = (
        Effect[Int, Int, Env]
        .leaf_reason[Int, source, refusal](0, recipes)
        .map[LargeResult, make_large, preflight_capacity](recipes)
        .map[Int, reduce_large, preflight_capacity](recipes)
    )
    var code = 0
    try:
        _ = program.run(env, policy).take()
    except error:
        code = error
    assert_equal(env.callbacks, 0)
    assert_equal(code, 700 + MemoryError.ValueTooLarge)
    assert_equal(env.storage.usage().active, 0)


def verify_terminal_capacity_refusal(policy: Policy) raises:
    var recipes = PreparedMemory(4, 1024)
    var empty = Env(PreparedMemory(0, 1024), PreparedMemory(0, 1024), 0)
    var program = Effect[Int, Int, Env].leaf_reason[
        Int, source, preflight_capacity
    ](0, recipes)
    var code = 0
    try:
        _ = program.run(empty, policy).take()
    except error:
        code = error
    assert_equal(code, 700 + MemoryError.NoSlot)
    assert_equal(empty.callbacks, 0)
    assert_equal(empty.storage.usage().active, 0)


def verify_reusable_outcome_cell(policy: Policy) raises:
    var recipes = PreparedMemory(12, 1024)
    var one_cell = Env(PreparedMemory(1, 1024), PreparedMemory(8, 1024), 0)
    var two_cells = Env(PreparedMemory(2, 1024), PreparedMemory(8, 1024), 0)
    var map_then_recover = (
        Effect[Int, Int, Env]
        .fail[refusal](7, recipes)
        .map[Int, map_error, refusal](recipes)
        .recover[recognise_child_refusal, refusal](recipes)
    )
    assert_equal(map_then_recover.run(one_cell, policy).take(), 207)
    _ = map_then_recover^
    var bypassed = (
        Effect[Int, Int, Env]
        .fail[refusal](7, recipes)
        .bind[Int, refused_child, refusal](recipes)
        .recover[recognise_child_refusal, refusal](recipes)
    )
    assert_equal(bypassed.run(one_cell, policy).take(), 207)
    _ = bypassed^
    var deferred = (
        Effect[Int, Int, Env]
        .defer[Int, refused_child, preflight_capacity](1, recipes)
        .recover[recognise_child_refusal, refusal](recipes)
    )
    assert_equal(
        deferred.run(two_cells, policy).take(), 900 + MemoryError.NoSlot
    )
    _ = deferred^
    var bound = (
        Effect[Int, Int, Env]
        .succeed[refusal](1, recipes)
        .bind[Int, refused_child, preflight_capacity](recipes)
        .recover[recognise_child_refusal, refusal](recipes)
    )
    assert_equal(bound.run(two_cells, policy).take(), 900 + MemoryError.NoSlot)
    assert_equal(one_cell.callbacks, 0)
    assert_equal(two_cells.callbacks, 0)
    assert_equal(one_cell.storage.usage().active, 0)
    assert_equal(two_cells.storage.usage().active, 0)


def verify_dynamic_preflight(policy: Policy) raises:
    var recipes = PreparedMemory(12, 1024)
    var env = Env(PreparedMemory(9, 1024), PreparedMemory(8, 1024), 0)
    var program = (
        Effect[Int, Int, Env]
        .succeed[refusal](1, recipes)
        .bind[String, child_with_preflight, refusal](recipes)
        .recover[recover_preflight, refusal](recipes)
        .uninterruptible(recipes)
    )
    # The outer mask already owns its settlement records. The first child's
    # mapper can prepare but the second cannot. Recovery still exits the mask.
    assert_equal(
        program.run(env, policy).take(), String(800 + MemoryError.NoSlot)
    )
    assert_equal(env.callbacks, 1)
    assert_equal(env.storage.usage().active, 0)
    assert_equal(env.child_storage.usage().active, 0)


def main() raises:
    var storage = PreparedMemory(8, 1024)
    var env = Env(PreparedMemory(8, 1024), PreparedMemory(0, 1024), 0)
    var calls = 0
    var policy = Policy(
        Pointer[Int, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=calls))
        )
    )
    for kind in range(6):
        var initial = Effect[Int, Int, Env].leaf_reason[Int, source, refusal](
            kind, storage
        )
        var recovered = initial^.recover[recover, refusal](storage)
        var code = 0
        try:
            code = recovered.run(env, policy).take()
        except error:
            code = error
        if kind == 0:
            assert_equal(code, 42)
        elif kind == 1:
            assert_equal(code, 99)
        else:
            assert_equal(
                code,
                -kind * 10 - 20 if kind
                == 2 else (-20 if kind == 3 else (-30 if kind == 4 else -53)),
            )
        _ = recovered^
        assert_equal(storage.usage().active, 0)
        assert_equal(env.storage.usage().active, 0)
    assert_equal(calls, 4)
    var unknown = Effect[Int, Int, Env].leaf_reason[Int, source, refusal](
        5, storage
    )
    var refused = unknown^.map_error[Int, map_error, refusal, cleanup_bound=3](
        storage
    )
    var code = 0
    try:
        _ = refused.run(env, policy).take()
    except error:
        code = error
    assert_equal(code, -MemoryError.UnsupportedRunContract)
    assert_equal(env.callbacks, 6)
    _ = refused^

    var deferred = (
        Effect[Int, Int, Env]
        .defer[Int, refused_child, refusal](1, storage)
        .recover[recognise_child_refusal, refusal](storage)
    )
    assert_equal(deferred.run(env, policy).take(), 300 + MemoryError.NoSlot)
    _ = deferred^
    var bound = (
        Effect[Int, Int, Env]
        .succeed[refusal](1, storage)
        .bind[Int, refused_child, refusal](storage)
        .recover[recognise_child_refusal, refusal](storage)
    )
    assert_equal(bound.run(env, policy).take(), 300 + MemoryError.NoSlot)
    _ = bound^
    assert_equal(env.callbacks, 8)
    assert_equal(calls, 4)
    assert_equal(storage.usage().active, 0)
    assert_equal(env.storage.usage().active, 0)

    var directly = refused_child(1, env)
    var direct_error = 0
    try:
        _ = directly.run(env, policy).take()
    except error:
        direct_error = error
    assert_equal(direct_error, 100 + MemoryError.NoSlot)
    _ = directly^
    var mapped = refused_child(1, env).map_error[Int, map_error, refusal](
        storage
    )
    var mapped_error = 0
    try:
        _ = mapped.run(env, policy).take()
    except error:
        mapped_error = error
    assert_equal(mapped_error, 101 + MemoryError.NoSlot)
    verify_dynamic_preflight(policy)
    verify_reusable_outcome_cell(policy)
    verify_incompatible_intermediate(policy)
    verify_terminal_capacity_refusal(policy)
    assert_equal(calls, 4)
    assert_equal(env.storage.usage().active, 0)
    var callbacks_before = env.callbacks
    var unbounded = Effect[Int, Int, Env].leaf_reason[Int, source, refusal](
        5, storage
    )
    var reused = unbounded^.map_error[Int, map_error, refusal](storage)
    var compound = 0
    try:
        _ = reused.run(env, policy).take()
    except error:
        compound = error
    assert_equal(compound, -53)
    assert_equal(env.callbacks, callbacks_before + 1)
    assert_equal(calls, 5)
    assert_equal(env.storage.usage().active, 0)
    print(
        "graph reasons: expected-only recovery, preserved runtime reasons, one"
        " boundary classification passed"
    )
