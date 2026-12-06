from effect.core.infallible import Infallible
from effect.core.computation import Effect, HasMemory, Exit
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from std.testing import assert_equal


def materialized_error(var impossible: Infallible) -> Int:
    # The domain is empty; no expected error can invoke this mapper.
    return 0


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -20

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -30

    def defect(self, var reason: Defect) -> Int:
        return -40

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -50


@fieldwise_init
struct Env(HasMemory):
    var backing: PreparedMemory
    var calls: Int
    var factories: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


from effect.runtime.poll import RunContext


def refusal(error: MemoryError) -> Int:
    return -error.code


def missing() -> Int:
    return 73


@fieldwise_init
struct Owned(Movable):
    var value: Int


from effect.core.computation import EffectConstruction
from effect.core.outcome import (
    PrimaryOutcome,
    CleanupRecord,
    CleanupFailure,
    ReadyCleanup,
)
from effect.memory.storage import Reservation


@fieldwise_init
struct Capture(Movable):
    var value: Int
    var calls: SharedSlot[Int]


def read(capture: Capture) -> Int:
    # SAFETY: this fixture invokes the retained counter serially.
    capture.calls._unsafe_mut_pointer()[] += 1
    return capture.value


def read_once(var capture: Capture) -> Int:
    return read(capture)


def read_error(capture: Capture) raises Int -> Int:
    raise read(capture)


def read_error_once(var capture: Capture) raises Int -> Int:
    raise read(capture)


def map_error(var error: Int) -> Int:
    return error + 10


def multiply(factor: Int, var value: Int) -> Int:
    return factor * value


def following(
    factor: Int, var value: Int, mut env: Env
) -> Effect[Int, Int, Env]:
    env.factories += 1
    return Effect[Int, Int, Env].succeed[on_memory=refusal](
        factor * value, env.memory()
    )


def recover_effect(var error: Int, mut env: Env) -> Effect[Int, Int, Env]:
    return following(2, error, env)


def recover_captured(
    factor: Int, var error: Int, mut env: Env
) -> Effect[Int, Int, Env]:
    return following(factor, error, env)


def close_failure(value: Int, mut env: Env) -> Exit[Int, Int]:
    env.memory().close()
    return Exit[Int, Int].failure(FailureReason[Int].expected(value))


def unreachable(
    var value: Int, mut env: Env
) -> Effect[Array[Int, 8], Int, Env]:
    env.factories += 1
    return Effect[Array[Int, 8], Int, Env].succeed[on_memory=refusal](
        Array[Int, 8](), env.memory()
    )


def expand(var value: Int) -> Array[Int, 8]:
    var values = Array[Int, 8]()
    values[0] = value
    return values^


def build(
    var value: Int, construction: EffectConstruction[Int, Env]
) -> Effect[Int, Int, Env]:
    return Effect[Int, Int, Env].sync_with_storage[Int, identity](
        construction, value
    )


def identity(value: Int) -> Int:
    return value


def defect_to_error(capture: Int, var reason: Defect) -> Int:
    return capture + reason.code


def map_captured_error(capture: Int, var error: Int) -> Int:
    return capture + error


def selected_memory(env: Env) raises MemoryError -> PreparedMemory:
    return env.memory().try_clone()


def factory(var counter: SharedSlot[Int]) -> Int:
    # SAFETY: construction factories in this fixture run serially.
    counter._unsafe_mut_pointer()[] += 1
    return 21


def apply_constructed(value: Int, mut env: Env) -> Outcome[Int, Int]:
    env.calls += 1
    return Outcome[Int, Int].success(value)


def unknown(capture: Capture, mut env: Env) -> Exit[Int, Int]:
    return Exit[Int, Int].failure(FailureReason[Int].expected(read(capture)))


def close_cleanup(value: Int, mut env: Env) -> Exit[Int, Int]:
    var first: Reservation[CleanupRecord[Int]]
    var second: Reservation[CleanupRecord[Int]]
    try:
        first = env.memory().reserve[CleanupRecord[Int]]()
        second = env.memory().reserve[CleanupRecord[Int]]()
    except error:
        return Exit[Int, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )
    var report = Finalization[Int](
        PrimaryOutcome[Int].failed(81),
        ReadyCleanup[Int](first^, CleanupFailure[Int].failure(82)),
    )
    report.append_cleanup(
        ReadyCleanup[Int](second^, CleanupFailure[Int].failure(83))
    )
    env.memory().close()
    return Exit[Int, Int].failure(
        FailureReason[Int].finalization_failed(report^)
    )


def expected(error: Int) -> Int:
    return error


def unexpected_refusal(reason: Refusal) -> Int:
    return -reason.code


def unexpected_defect(reason: Defect) -> Int:
    return -40


def unexpected_provider(reason: ProviderFailure) -> Int:
    return -30


def interrupted() -> Int:
    return -20


def switch_cleanup(foreign: PreparedMemory, mut env: Env) -> Exit[Int, Int]:
    var original = close_cleanup(0, env)
    var replacement: PreparedMemory
    try:
        replacement = foreign.try_clone()
    except error:
        return original^
    env.backing = replacement^
    return original^


def recover_large(
    counter: SharedSlot[Int], var error: Int
) -> Outcome[Array[Int, 8], Int]:
    # SAFETY: a wrongly invoked recovery would update this serial fixture counter.
    counter._unsafe_mut_pointer()[] += 1
    return Outcome[Array[Int, 8], Int].success(Array[Int, 8]())


def encode_report(var report: Finalization[Int]) -> Int:
    var primary, failures = report^._take_parts()
    var value = primary.visit[Int](
        interrupted,
        expected,
        unexpected_defect,
        interrupted,
        unexpected_refusal,
        unexpected_provider,
    )
    while True:
        var next = failures.pop()
        if not next:
            break
        value = value * 100 + next.value().visit[Int](
            expected,
            unexpected_defect,
            interrupted,
            unexpected_refusal,
            unexpected_provider,
        )
    return value


@fieldwise_init
struct ReportPolicy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -20

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -30

    def defect(self, var reason: Defect) -> Int:
        return -40

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return encode_report(reason^)


def checked(
    recipe: Effect[Int, Int, Env], mut env: Env, label: String
) raises -> Int:
    try:
        return recipe.run(env, Policy()).take()
    except error:
        raise Error(label, error)


def main() raises:
    var storage = PreparedMemory(128, 4096)
    var env = Env(PreparedMemory(32, 4096), 0, 0)
    var counter_memory = PreparedMemory(1, 64)
    var counter = counter_memory.reserve[Int]().initialize(0).share()
    var cold = Effect[Int, Int, Env].sync[Capture, read, refusal](
        Capture(21, counter.try_clone()), storage
    )
    assert_equal(counter.value(), 0)
    assert_equal(cold.run(env, Policy()).take(), 21)
    assert_equal(cold.run(env, Policy()).take(), 21)
    assert_equal(counter.value(), 2)
    var throwing = Effect[Int, Int, Env].try_sync[
        Capture, Int, read_error, map_error, refusal
    ](Capture(7, counter.try_clone()), storage)
    var error_code = 0
    try:
        _ = throwing.run(env, Policy()).take()
    except error:
        error_code = error
    assert_equal(error_code, 17)
    var once = Effect[Int, Int, Env].sync_once[Capture, read_once, refusal](
        Capture(22, counter.try_clone()), storage
    )
    var empty = Env(PreparedMemory(0, 4096), 0, 0)
    try:
        _ = once.run(empty, Policy()).take()
    except error:
        error_code = error
    assert_equal(counter.value(), 3)
    assert_equal(once.run(env, Policy()).take(), 22)
    try:
        _ = once.run(env, Policy()).take()
    except error:
        error_code = error
    assert_equal(error_code, -40)
    assert_equal(counter.value(), 4)
    var construction = EffectConstruction[Int, Env].from_pool(storage, refusal)
    var retained = construction.retain_effect()
    var copied = retained.run(env, Policy()).take()
    assert_equal(copied.memory().same_backing(storage), True)
    var built = construction.build_for_environment[Int, Env, Int, build](42)
    assert_equal(built.run(env, Policy()).take(), 42)
    var selected = Effect[Int, Int, Env].try_sync_with_storage[
        Capture, Int, read_error, map_error
    ](construction, Capture(8, counter.try_clone()))
    try:
        _ = selected.run(env, Policy()).take()
    except error:
        error_code = error
    assert_equal(error_code, 18)
    var selected_once = Effect[Int, Int, Env].try_sync_once_with_storage[
        Capture, Int, read_error_once, map_error
    ](construction, Capture(9, counter.try_clone()))
    try:
        _ = selected_once.run(env, Policy()).take()
    except error:
        error_code = error
    assert_equal(error_code, 19)
    var from_exit = Effect[Int, Int, Env].from_exit_once_with_storage(
        construction, Exit[Int, Int].failure(FailureReason[Int].expected(25))
    )
    var exited = from_exit^.either[refusal](storage)
    var data = exited.run(env, Policy()).take()
    try:
        _ = data^.take()
    except error:
        error_code = error
    assert_equal(error_code, 25)
    var value = Effect[Int, Int, Env].succeed[on_memory=refusal](21, storage)
    var mapped = value^.map_with[Int, Int, multiply, refusal](2, storage)
    assert_equal(mapped.run(env, Policy()).take(), 42)
    var value2 = Effect[Int, Int, Env].succeed[on_memory=refusal](21, storage)
    var bound = value2^.bind_with[Int, Int, following, refusal](2, storage)
    assert_equal(bound.run(env, Policy()).take(), 42)
    assert_equal(bound.run(env, Policy()).take(), 42)
    var fail = Effect[Int, Int, Env].fail[on_memory=refusal](21, storage)
    var caught = fail^.catch_all[recover_effect, refusal](storage)
    assert_equal(caught.run(env, Policy()).take(), 42)
    var fail2 = Effect[Int, Int, Env].fail[on_memory=refusal](14, storage)
    var caught2 = fail2^.catch_all_with[Int, recover_captured, refusal](
        3, storage
    )
    assert_equal(caught2.run(env, Policy()).take(), 42)
    var admission_counter_memory = PreparedMemory(1, 64)
    var admission_counter = (
        admission_counter_memory.reserve[Int]().initialize(0).share()
    )
    var try_cold = Effect[Int, Int, Env].try_sync_in[
        Int,
        SharedSlot[Int],
        selected_memory,
        factory,
        apply_constructed,
        refusal,
    ](env, admission_counter.try_clone())
    assert_equal(admission_counter.value(), 1)
    assert_equal(env.calls, 0)
    assert_equal(checked(try_cold, env, "try sync run"), 21)
    assert_equal(env.calls, 1)
    var original = Effect[Int, Int, Env].succeed[on_memory=refusal](2, storage)
    var recovered_source: Effect[Int, Int, Env]
    var admission_code = 0
    var refusal_factory = admission_counter.try_clone()
    try:
        var unexpected = original^.try_map_in[
            Int,
            SharedSlot[Int],
            Int,
            selected_memory,
            factory,
            multiply,
            refusal,
        ](empty, refusal_factory^)
        recovered_source = unexpected^
    except rejection:
        var memory_error, source = rejection^.into_parts()
        admission_code = memory_error.code
        recovered_source = source^
    assert_equal(admission_code, MemoryError.NoSlot)
    assert_equal(admission_counter.value(), 1)
    assert_equal(recovered_source.run(env, Policy()).take(), 2)
    var try_map: Effect[Int, Int, Env]
    var map_factory = admission_counter.try_clone()
    try:
        try_map = recovered_source^.try_map_in[
            Int,
            SharedSlot[Int],
            Int,
            selected_memory,
            factory,
            multiply,
            refusal,
        ](env, map_factory^)
    except rejection:
        var memory_error, _ = rejection^.into_parts()
        raise Error("try map admission", memory_error.code)
    assert_equal(admission_counter.value(), 2)
    assert_equal(checked(try_map, env, "try map run"), 42)
    var bind_source = Effect[Int, Int, Env].succeed[on_memory=refusal](
        2, storage
    )
    var try_bind: Effect[Int, Int, Env]
    var bind_factory = admission_counter.try_clone()
    try:
        try_bind = bind_source^.try_flat_map_in[
            Int,
            SharedSlot[Int],
            Int,
            selected_memory,
            factory,
            following,
            refusal,
        ](env, bind_factory^)
    except rejection:
        var memory_error, _ = rejection^.into_parts()
        raise Error("try bind admission", memory_error.code)
    assert_equal(admission_counter.value(), 3)
    assert_equal(checked(try_bind, env, "try bind run"), 42)
    var selected_value = Effect[Int, Int, Env].succeed[on_memory=refusal](
        21, storage
    )
    var selected_map = selected_value^.map_with_storage[Int, Int, multiply](
        construction, 2
    )
    var selected_bind = selected_map^.flat_map_with_storage[
        Int, Int, following
    ](construction, 1)
    var selected_error_map = selected_bind^.map_error_with_storage[
        Int, Int, map_captured_error
    ](construction, 100)
    assert_equal(selected_error_map.run(env, Policy()).take(), 42)
    var selected_failure = Effect[Int, Int, Env].fail_with_storage[
        Int, identity
    ](construction, 14)
    var selected_catch = selected_failure^.catch_all_with_storage[
        Int, recover_captured
    ](construction, 3)
    assert_equal(selected_catch.run(env, Policy()).take(), 42)
    var selected_defect = Effect[Int, Int, Env].die_with_storage(
        construction, Defect(7, "selected defect")
    )
    var selected_sandbox = selected_defect^.sandbox_with_storage[
        Int, defect_to_error
    ](construction, 35)
    var selected_either = selected_sandbox^.either_with_storage(construction)
    var sandbox_data = selected_either.run(env, Policy()).take()
    try:
        _ = sandbox_data^.take()
    except error:
        error_code = error
    assert_equal(error_code, 42)
    var array_result = Effect[Array[Int, 8], Int, Env].from_result_with_storage(
        construction, Outcome[Array[Int, 8], Int].success(expand(42))
    )
    var array_value = array_result.run(env, Policy()).take()
    assert_equal(array_value[0], 42)
    var replay_array = array_result.run(env, Policy()).take()
    assert_equal(replay_array[0], 42)
    var option = Effect[Int, Int, Env].from_option_with_storage[
        on_none=missing
    ](construction, Optional[Int](42))
    assert_equal(option.run(env, Policy()).take(), 42)
    var option_once = Effect[Int, Int, Env].from_option_once_with_storage[
        missing
    ](construction, Optional[Int](42))
    assert_equal(option_once.run(env, Policy()).take(), 42)
    var result_once = Effect[Int, Int, Env].from_result_once_with_storage(
        construction, Outcome[Int, Int].success(42)
    )
    assert_equal(result_once.run(env, Policy()).take(), 42)
    var sync_once_selected = Effect[Int, Int, Env].sync_once_with_storage[
        Capture, read_once
    ](construction, Capture(42, counter.try_clone()))
    assert_equal(sync_once_selected.run(env, Policy()).take(), 42)
    var calls_before_unknown = counter.value()
    var unknown_source = Effect[Int, Int, Env].leaf_reason[
        Capture, unknown, refusal
    ](Capture(99, counter.try_clone()), storage)
    var unknown_mapping = unknown_source^.map_error_with_storage[
        Int, Int, map_captured_error, cleanup_bound=0
    ](construction, 10)
    var refused_mapping = unknown_mapping.construction_error()
    assert_equal(
        refused_mapping.value().code, MemoryError.UnsupportedRunContract
    )
    try:
        _ = unknown_mapping.run(env, Policy()).take()
    except error:
        error_code = error
    assert_equal(error_code, -MemoryError.UnsupportedRunContract)
    assert_equal(counter.value(), calls_before_unknown)
    var closed_env = Env(PreparedMemory(1, 4096), 0, 0)
    var closed_source = Effect[Int, Int, Env].leaf_reason[
        Int, close_failure, refusal
    ](77, storage)
    var closed_map = closed_source^.map[Array[Int, 8], expand, refusal](storage)
    var closed_exit = closed_map^.either[refusal](storage)
    var closed_data = closed_exit.run(closed_env, Policy()).take()
    try:
        _ = closed_data^.take()
    except error:
        error_code = error
    assert_equal(error_code, 77)
    assert_equal(closed_env.memory().usage().active, 0)
    var closed_bind_env = Env(PreparedMemory(1, 4096), 0, 0)
    var closed_bind_source = Effect[Int, Int, Env].leaf_reason[
        Int, close_failure, refusal
    ](78, storage)
    var closed_bind = closed_bind_source^.bind[
        Array[Int, 8], unreachable, refusal
    ](storage)
    try:
        _ = closed_bind.run(closed_bind_env, Policy()).take()
    except error:
        error_code = error
    assert_equal(error_code, 78)
    assert_equal(closed_bind_env.factories, 0)
    assert_equal(closed_bind_env.memory().usage().active, 0)
    var cleanup_env = Env(PreparedMemory(6, 4096), 0, 0)
    var cleanup_source = Effect[Int, Int, Env].leaf_reason[
        Int, close_cleanup, refusal
    ](0, storage)
    var cleanup_map = cleanup_source^.map[Array[Int, 8], expand, refusal](
        storage
    )
    var raw_cleanup_data = cleanup_map^.materialize_exit(storage)
    var cleanup_data = raw_cleanup_data^.map_error[
        Int, materialized_error, refusal, cleanup_bound=0
    ](storage)
    var retained_exit = cleanup_data.run(cleanup_env, Policy()).take()
    var primary = 0
    var first_cleanup = 0
    var second_cleanup = 0
    try:
        _ = retained_exit^.take()
    except reason:
        try:
            _ = reason^.into_primary()
        except report:
            var initial, failures = report^._take_parts()
            primary = initial.visit[Int](
                interrupted,
                expected,
                unexpected_defect,
                interrupted,
                unexpected_refusal,
                unexpected_provider,
            )
            var first = failures.pop()
            if first:
                first_cleanup = first.value().visit[Int](
                    expected,
                    unexpected_defect,
                    interrupted,
                    unexpected_refusal,
                    unexpected_provider,
                )
            var second = failures.pop()
            if second:
                second_cleanup = second.value().visit[Int](
                    expected,
                    unexpected_defect,
                    interrupted,
                    unexpected_refusal,
                    unexpected_provider,
                )
    assert_equal(primary, 81)
    assert_equal(first_cleanup, 82)
    assert_equal(second_cleanup, 83)
    assert_equal(cleanup_env.memory().usage().active, 0)
    var original_root = PreparedMemory(3, 4096)
    var foreign_root = PreparedMemory(0, 8)
    var switch_env = Env(original_root.try_clone(), 0, 0)
    var switch_source = Effect[Int, Int, Env].leaf_reason[
        PreparedMemory, switch_cleanup, refusal
    ](foreign_root.try_clone(), storage)
    var switch_map = switch_source^.map[Array[Int, 8], expand, refusal](storage)
    var switch_recover = switch_map^.recover_with[
        SharedSlot[Int], recover_large, refusal
    ](counter.try_clone(), storage)
    var before_switch = counter.value()
    try:
        _ = switch_recover.run(switch_env, ReportPolicy()).take()
    except error:
        error_code = error
    assert_equal(error_code, 818283)
    assert_equal(counter.value(), before_switch)
    assert_equal(original_root.usage().active, 0)
    assert_equal(foreign_root.usage().attempts, 0)
    assert_equal(env.memory().usage().active, 0)
    print(
        "construction: cold capture, checked storage, once claims, captured"
        " composition, closed-region failure custody PASS"
    )
