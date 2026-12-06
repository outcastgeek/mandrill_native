"""Public cold scoped RequestResolver acquisition and owning environment."""
from std.collections import Array
from std.testing import assert_equal, assert_true, assert_false
from max.gpu.host import DeviceContext
from effect.data.request_resolver import (
    RequestResolver,
    RequestScope,
    HasRequestScope,
    RequestResolverError,
)
from effect.data.request import (
    RequestGroup,
    Request,
    RequestKey,
    RequestBatchInput,
)
from roles import identity
from effect.core.computation import Effect, HasMemory, Exit
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.memory.buffer import PreparedValues
from effect.runtime.max_cpu import MAXCPUProvider, HasMAXTaskProvider
from effect.scope.shared import SharedScope
from effect.runtime.poll import RunContext
from effect.scope.owner import PrimaryOutcome
from loader import success

comptime Error = RequestResolverError[Int]


@fieldwise_init
struct Env(
    HasMAXTaskProvider, HasMemory, HasRequestScope, UnsafeAuditedCapture
):
    comptime task_width = 1
    var frames: PreparedMemory
    var recipes: PreparedMemory
    var provider: MAXCPUProvider[1]
    var token: RequestScope

    @staticmethod
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[MAXCPUProvider[1]]()
        require_owned_capture[RequestScope]()

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def task_provider(ref self) -> ref[self] MAXCPUProvider[1]:
        return self.provider

    def request_scope(ref self) -> ref[self] RequestScope:
        return self.token


def retain(env: Env) raises MemoryError -> Env:
    return Env(
        env.frames.try_clone(),
        env.recipes.try_clone(),
        env.provider.try_clone(),
        env.token.try_clone(),
    )


def on_memory(error: MemoryError) -> Int:
    return -error.code


def run(
    capture: Int,
    group: RequestGroup,
    var input: PreparedValues[Int],
    mut env: Env,
) -> Effect[PreparedValues[Exit[Int, Int]], Int, Env]:
    if capture == 2:
        return Effect[PreparedValues[Exit[Int, Int]], Int, Env].fail[on_memory](
            17, env.recipes
        )
    try:
        var output = PreparedValues[Exit[Int, Int]](env.frames, len(input))
        while len(input):
            var value = input.pop_front()
            var number = value.take()
            if capture == 1 and len(input) == 0:
                continue
            if capture == 3 and number < 0:
                output.append(
                    Exit[Int, Int].failure(FailureReason[Int].expected(-number))
                )
            else:
                output.append(Exit[Int, Int].success(number * 2))
        return Effect[PreparedValues[Exit[Int, Int]], Int, Env].succeed_once[
            on_memory
        ](output^, env.recipes)
    except error:
        return Effect[PreparedValues[Exit[Int, Int]], Int, Env].refused(
            error^, on_memory
        )


struct Policy(FailurePolicy):
    comptime E = Error

    def __init__(out self):
        pass

    def refusal(self, var error: Refusal) -> Error:
        return Error.memory(
            MemoryError(
                error.code, error.requested_bytes, error.available_bytes
            )
        )

    def interruption(self) -> Error:
        return Error.closed()

    def provider_failure(self, error: ProviderFailure) -> Error:
        return Error.memory(MemoryError(error.code))

    def defect(self, var error: Defect) -> Error:
        return Error.uncompleted()

    def finalization(self, var error: Finalization[Error]) -> Error:
        return Error.uncompleted()


def failure[
    A: Movable & Deinitable
](var outcome: Outcome[A, Error]) raises -> Error:
    try:
        _ = outcome^.take()
    except error:
        return error^
    assert_true(False)
    return Error.uncompleted()


def row_failure(var row: Exit[SharedSlot[Int], Error]) raises -> Error:
    try:
        _ = row^.take()
    except reason:
        try:
            return reason^.take_expected()
        except preserved:
            assert_true(False)
            return Error.uncompleted()
    assert_true(False)
    return Error.uncompleted()


def request(
    keys: PreparedMemory, key: UInt64, group: UInt64, value: Int
) raises -> Request[Int, Int, Int]:
    return Request[Int, Int, Int](
        RequestKey.from_stable(identity(keys, key)),
        RequestGroup.from_stable(identity(keys, group)),
        value,
    )


def typed_results(mode: Int) raises:
    var memory = PreparedMemory(512, 8192)
    var keys = PreparedMemory(40, 512)
    var recipes = PreparedMemory(16, 8192)
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var env = Env(
        memory.try_clone(),
        recipes.try_clone(),
        MAXCPUProvider[1](contexts^, memory),
        RequestScope(memory),
    )
    var scope = SharedScope[Error].prepare(memory, 1)
    var maker = RequestResolver[Int, Int, Int, Env].make[Int, run, retain](
        scope, mode, recipes
    )
    var resolver = success(maker.run(env, Policy()))
    var inputs = PreparedValues[Request[Int, Int, Int]](memory, 2)
    inputs.append(request(keys, 1, 10, 7))
    inputs.append(request(keys, 2, 10, -9))
    var query = resolver.resolve_many(
        RequestBatchInput[Int, Int, Int].from_prepared(inputs^), recipes
    )
    var result = success(query.run(env, Policy()))
    assert_equal(len(result), 2)
    if mode == 3:
        var first_row = result.pop_front()
        var first = success(first_row.take())
        assert_equal(first.value(), 14)
        _ = first^
        var failed_row = result.pop_front()
        var failed = row_failure(failed_row.take())
        assert_equal(failed.kind, Error.RequestFailed)
        assert_equal(
            failed.with_error(lambda (value: Int) -> Int: value).or_else(-1), 9
        )
    else:
        for _ in range(2):
            var failed_row = result.pop_front()
            var failed = row_failure(failed_row.take())
            if mode == 1:
                assert_equal(failed.kind, Error.CardinalityMismatch)
                assert_equal(failed.expected, 2)
                assert_equal(failed.actual, 1)
            else:
                assert_equal(failed.kind, Error.BatchFailed)
                assert_equal(
                    failed.with_error(
                        lambda (value: Int) -> Int: value
                    ).or_else(-1),
                    17,
                )
    _ = result^
    _ = query^
    var single = resolver.resolve(request(keys, 3, 10, -11), recipes)
    var failed = failure(single.run(env, Policy()))
    if mode == 1:
        assert_equal(failed.kind, Error.CardinalityMismatch)
        assert_equal(failed.expected, 1)
        assert_equal(failed.actual, 0)
    else:
        assert_equal(
            failed.kind, Error.BatchFailed if mode == 2 else Error.RequestFailed
        )
        assert_equal(
            failed.with_error(lambda (value: Int) -> Int: value).or_else(-1),
            17 if mode == 2 else 11,
        )
    _ = failed^
    _ = single^
    scope.begin_close(PrimaryOutcome[Error].succeeded())
    var context = RunContext()
    while not scope.poll_close(context):
        pass
    _ = resolver^
    _ = maker^
    _ = scope^
    _ = env^
    assert_equal(memory.usage().active, 0)
    assert_equal(recipes.usage().active, 0)
    assert_equal(keys.usage().active, 0)


def main() raises:
    for mode in [1, 2, 3]:
        typed_results(mode)
    var memory = PreparedMemory(512, 8192)
    var keys = PreparedMemory(40, 512)
    var recipes = PreparedMemory(16, 8192)
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var env = Env(
        memory.try_clone(),
        recipes.try_clone(),
        MAXCPUProvider[1](contexts^, memory),
        RequestScope(memory),
    )
    var scope = SharedScope[Error].prepare(memory, 1)
    var program = RequestResolver[Int, Int, Int, Env].make[Int, run, retain](
        scope, 0, recipes
    )
    var resolver = success(program.run(env, Policy()))
    var alias = resolver.try_clone()
    var inputs = PreparedValues[Request[Int, Int, Int]](memory, 4)
    inputs.append(request(keys, 1, 2, 21))
    inputs.append(request(keys, 3, 4, 22))
    inputs.append(request(keys, 1, 2, 99))
    inputs.append(request(keys, 5, 2, 23))
    var query = resolver.resolve_many(inputs^, recipes)
    var output = success(query.run(env, Policy()))
    assert_equal(len(output), 4)
    var expected_values: Array[Int, 4] = [42, 44, 42, 46]
    for expected in expected_values:
        var item = output.pop_front()
        var value = success(item.take())
        assert_equal(value.value(), expected)
    _ = output^
    var consumed = failure(query.run(env, Policy()))
    assert_equal(consumed.kind, Error.InputConsumed)
    _ = consumed^
    _ = query^
    # Completed membership must be forgotten; this is fresh work, not42 cache.
    var one = resolver.resolve(
        Request[Int, Int, Int](
            RequestKey.from_stable(identity(keys, 1)),
            RequestGroup.from_stable(identity(keys, 2)),
            99,
        ),
        recipes,
    )
    var single = success(one.run(env, Policy()))
    assert_equal(single.value(), 198)
    _ = single^
    var consumed_one = failure(one.run(env, Policy()))
    assert_equal(consumed_one.kind, Error.InputConsumed)
    _ = consumed_one^
    _ = one^
    var empty = alias.resolve_many(
        PreparedValues[Request[Int, Int, Int]](memory, 0), recipes
    )
    var empty_result = success(empty.run(env, Policy()))
    assert_equal(len(empty_result), 0)
    _ = empty_result^
    _ = empty^
    var conflict = PreparedValues[Request[Int, Int, Int]](memory, 2)
    conflict.append(request(keys, 7, 2, 1))
    conflict.append(request(keys, 7, 3, 2))
    var conflicting = alias.resolve_many(conflict^, recipes)
    var conflict_error = failure(conflicting.run(env, Policy()))
    assert_equal(conflict_error.kind, Error.ConflictingGroup)
    _ = conflict_error^
    _ = conflicting^
    var other_env = retain(env)
    other_env.token = RequestScope(memory)
    var wrong = alias.resolve(request(keys, 8, 2, 1), recipes)
    var wrong_error = failure(wrong.run(other_env, Policy()))
    assert_equal(wrong_error.kind, Error.WrongEnvironment)
    _ = wrong_error^
    _ = wrong^
    _ = other_env^
    _ = resolver^
    assert_true(scope.is_open())
    scope.begin_close(PrimaryOutcome[Error].succeeded())
    var context = RunContext()
    var closed = scope.poll_close(context)
    assert_true(Bool(closed))
    assert_false(scope.is_open())
    var rejected = alias.resolve(request(keys, 9, 2, 1), recipes)
    var closed_error = failure(rejected.run(env, Policy()))
    assert_equal(closed_error.kind, Error.Closed)
    _ = closed_error^
    _ = rejected^
    _ = alias^
    _ = scope^
    _ = program^
    _ = env^
    assert_equal(memory.usage().active, 0)
    assert_equal(recipes.usage().active, 0)
    assert_equal(keys.usage().active, 0)
    print(
        "public RequestResolver: scoped cold make, native ordered coalescing,"
        " fresh membership reuse, single result and physical retirement: PASS"
    )
