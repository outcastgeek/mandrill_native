"""Actual prepared resolver public path and last-owner quota refusal/reuse."""
from std.atomic import Atomic
from std.collections import Array
from std.testing import assert_equal, assert_true
from max.gpu.host import DeviceContext
from effect.data.request_resolver import (
    RequestResolver,
    PreparedResolverIndex,
    PreparedResolverCapacity,
    RequestScope,
)
from effect.data.request_batch import PreparedRequestBatch
from effect.data.request import (
    Request,
    RequestKey,
    RequestGroup,
    RequestBatchInput,
)
from effect.core.computation import Effect, Exit
from effect.core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.memory.buffer import PreparedValues
from effect.runtime.max_cpu import MAXCPUProvider
from effect.runtime.poll import RunContext
from effect.scope.shared import SharedScope
from effect.scope.owner import PrimaryOutcome
from resolver import Env, retain, Policy, Error, on_memory, run as ordinary_run
from loader import success
from roles import identity

comptime Writer = PreparedRequestBatch[Int, Int, Int]


struct Counts(Movable, UnsafeAuditedCapture):
    var calls: Atomic[Int64]
    var capacity: Atomic[Int64]

    def __init__(out self):
        self.calls = Atomic(Int64(0))
        self.capacity = Atomic(Int64(0))

    @staticmethod
    def audit_capture():
        pass


def capacity(counts: SharedSlot[Counts], var error: MemoryError) -> Error:
    _ = counts._unsafe_mut_pointer()[].capacity.fetch_add(1)
    return Error.memory(error^)


def run(
    counts: SharedSlot[Counts],
    group: RequestGroup,
    var writer: Writer,
    mut env: Env,
) -> Effect[Writer, Int, Env]:
    _ = counts._unsafe_mut_pointer()[].calls.fetch_add(1)
    while True:
        var value = writer.next_request()
        if not value:
            break
        try:
            writer.push(Exit[Int, Int].success(value.take() * 2))
        except error:
            return Effect[Writer, Int, Env].refused(error^, on_memory)
    return Effect[Writer, Int, Env].succeed_once[on_memory](
        writer^, env.recipes
    )


def requests(
    memory: PreparedMemory, keys: PreparedMemory, start: UInt64
) raises -> PreparedValues[Request[Int, Int, Int]]:
    var result = PreparedValues[Request[Int, Int, Int]](memory, 2)
    result.append(
        Request[Int, Int, Int](
            RequestKey.from_stable(identity(keys, start)),
            RequestGroup.from_stable(identity(keys, 10)),
            21,
        )
    )
    result.append(
        Request[Int, Int, Int](
            RequestKey.from_stable(identity(keys, start + 1)),
            RequestGroup.from_stable(identity(keys, 10)),
            22,
        )
    )
    return result^


def failure[
    A: Movable & Deinitable
](var outcome: Outcome[A, Error]) raises -> Int:
    var code = -1
    try:
        _ = outcome^.take()
    except error:
        if error.kind == Error.Memory:
            var facts = error.memory_error()
            if facts:
                code = facts.value().code
    return code


def row_code(exit: Exit[SharedSlot[Int], Error]) -> Int:
    def failed(error: Error) -> Int:
        var facts = error.memory_error()
        return error.kind * 100 + (facts.value().code if facts else 0)

    return exit.visit(
        lambda (value: SharedSlot[Int]) -> Int: value.value(),
        lambda (reason: FailureReason[Error]) -> Int: reason.visit(
            failed,
            lambda (value: Refusal) -> Int: 10000 + value.code,
            lambda () -> Int: -3,
            lambda (value: ProviderFailure) -> Int: 20000 + value.code,
            lambda (value: Defect) -> Int: 30000 + value.code,
            lambda (value: Finalization[Error]) -> Int: -6,
        ),
    )


def indexed_ordinary() raises:
    var memory = PreparedMemory(512, 8192)
    var recipes = PreparedMemory(24, 8192)
    var keys = PreparedMemory(40, 512)
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var env = Env(
        memory.try_clone(),
        recipes.try_clone(),
        MAXCPUProvider[1](contexts^, memory),
        RequestScope(memory),
    )
    var scope = SharedScope[Error].prepare(memory, 1)
    var counts = memory.reserve[Counts]().initialize(Counts()).share()
    var bounds = PreparedResolverCapacity(2, 1, 2, 128, 128, 2, 8, 0, 4)
    var index = PreparedResolverIndex[Int, Int, Int].prepare(memory, bounds)
    # A prepared writer requires the provisioned batch tables, unlike an
    # ordinary runner using just the finite pending index.
    var unsupported = RequestResolver[
        Int, Int, Int, Env
    ].make_with_prepared_batches[
        SharedSlot[Counts], run, retain, SharedSlot[Counts], capacity
    ](
        scope, index, counts.try_clone(), counts.try_clone(), recipes
    )
    assert_equal(
        failure(unsupported.run(env, Policy())),
        MemoryError.MissingRuntimeStorage,
    )
    assert_equal(counts.value().capacity.load(), 1)
    assert_equal(counts.value().calls.load(), 0)
    _ = unsupported^
    var maker = RequestResolver[Int, Int, Int, Env].make_with_prepared_index[
        Int, ordinary_run, retain, SharedSlot[Counts], capacity
    ](scope, index, 0, counts.try_clone(), recipes)
    var resolver = success(maker.run(env, Policy()))
    var query = resolver.resolve_many(requests(memory, keys, 1), recipes)
    var output = success(query.run(env, Policy()))
    for expected in [42, 44]:
        var next_item = output.pop_front()
        var value = success(next_item.take())
        assert_equal(value.value(), expected)
    _ = output^
    _ = query^
    var no_results = resolver.resolve_many_prepared(
        requests(memory, keys, 3), recipes
    )
    assert_equal(
        failure(no_results.run(env, Policy())),
        MemoryError.MissingRuntimeStorage,
    )
    assert_equal(counts.value().capacity.load(), 2)
    _ = no_results^
    scope.begin_close(PrimaryOutcome[Error].succeeded())
    var context = RunContext()
    while not scope.poll_close(context):
        pass
    _ = resolver^
    _ = maker^
    _ = index^
    _ = counts^
    _ = scope^
    _ = env^
    assert_equal(memory.usage().active, 0)
    assert_equal(recipes.usage().active, 0)
    assert_equal(keys.usage().active, 0)


def main() raises:
    indexed_ordinary()
    var memory = PreparedMemory(512, 8192)
    var recipes = PreparedMemory(32, 8192)
    var keys = PreparedMemory(40, 512)
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var env = Env(
        memory.try_clone(),
        recipes.try_clone(),
        MAXCPUProvider[1](contexts^, memory),
        RequestScope(memory),
    )
    var scope = SharedScope[Error].prepare(memory, 1)
    var counts = memory.reserve[Counts]().initialize(Counts()).share()
    var bounds = PreparedResolverCapacity(2, 1, 2, 128, 128, 2, 8, 0, 4)
    var index = PreparedResolverIndex[Int, Int, Int].prepare_with_batches[Env](
        memory, bounds
    )
    var shared_index = index.try_clone()
    var maker = RequestResolver[Int, Int, Int, Env].make_with_prepared_batches[
        SharedSlot[Counts], run, retain, SharedSlot[Counts], capacity
    ](scope, index, counts.try_clone(), counts.try_clone(), recipes)
    var resolver = success(maker.run(env, Policy()))
    # Same physical pending workspace cannot bind to two live resolvers.
    assert_equal(failure(maker.run(env, Policy())), MemoryError.NoSlot)
    assert_equal(counts.value().calls.load(), 0)
    var query = resolver.resolve_many_prepared(
        requests(memory, keys, 1), recipes
    )
    var output = success(query.run(env, Policy()))
    assert_equal(len(output), 2)
    assert_equal(output.with_item(0, row_code), 42)
    assert_equal(output.with_item(1, row_code), 44)
    assert_equal(counts.value().calls.load(), 1)
    # Empty prepared input does not need a result slot or dispatch a loader.
    var empty_input = RequestBatchInput[Int, Int, Int].from_list(
        List[Request[Int, Int, Int]](), memory
    )
    var empty_query = resolver.resolve_many_prepared(empty_input^, recipes)
    var empty_result = success(empty_query.run(env, Policy()))
    assert_true(empty_result.is_empty())
    assert_equal(counts.value().calls.load(), 1)
    _ = empty_result^
    _ = empty_query^
    var held_query = resolver.resolve_many_prepared(
        requests(memory, keys, 3), recipes
    )
    assert_equal(failure(held_query.run(env, Policy())), MemoryError.NoSlot)
    assert_equal(counts.value().calls.load(), 1)
    _ = held_query^
    var first = output.pop_front()
    var held = success(first.take())
    assert_equal(held.value(), 42)
    _ = output^
    # Result-vector quota returned; the retained A still occupies its real slot.
    var limited = resolver.resolve_many_prepared(
        requests(memory, keys, 5), recipes
    )
    assert_equal(failure(limited.run(env, Policy())), MemoryError.NoSlot)
    assert_equal(counts.value().calls.load(), 1)
    _ = limited^
    _ = held^
    var retry = resolver.resolve_many_prepared(
        requests(memory, keys, 7), recipes
    )
    var completed = success(retry.run(env, Policy()))
    assert_equal(len(completed), 2)
    assert_equal(counts.value().calls.load(), 2)
    # Keep the prepared result slot while releasing its shared value owners.
    for expected in [42, 44]:
        var next_item = completed.pop_front()
        var value = success(next_item.take())
        assert_equal(value.value(), expected)
    assert_true(completed.is_empty())
    var ordinary_one = resolver.resolve(
        Request[Int, Int, Int](
            RequestKey.from_stable(identity(keys, 11)),
            RequestGroup.from_stable(identity(keys, 10)),
            25,
        ),
        recipes,
    )
    var ordinary_value = success(ordinary_one.run(env, Policy()))
    assert_equal(ordinary_value.value(), 50)
    _ = ordinary_value^
    _ = ordinary_one^
    var ordinary_input: Array[Request[Int, Int, Int], 2] = [
        Request[Int, Int, Int](
            RequestKey.from_stable(identity(keys, 12)),
            RequestGroup.from_stable(identity(keys, 10)),
            26,
        ),
        Request[Int, Int, Int](
            RequestKey.from_stable(identity(keys, 13)),
            RequestGroup.from_stable(identity(keys, 10)),
            27,
        ),
    ]
    var ordinary_query = resolver.resolve_many(
        RequestBatchInput[Int, Int, Int].from_array(ordinary_input^, memory),
        recipes,
    )
    var ordinary_result = success(ordinary_query.run(env, Policy()))
    for expected in [52, 54]:
        var next_item = ordinary_result.pop_front()
        var value = success(next_item.take())
        assert_equal(value.value(), expected)
    _ = ordinary_result^
    _ = ordinary_query^
    assert_equal(counts.value().calls.load(), 4)
    _ = completed^
    _ = retry^
    _ = query^
    scope.begin_close(PrimaryOutcome[Error].succeeded())
    var context = RunContext()
    while not scope.poll_close(context):
        pass
    _ = resolver^
    _ = maker^
    _ = shared_index^
    _ = index^
    _ = counts^
    _ = scope^
    _ = env^
    assert_equal(memory.usage().active, 0)
    assert_equal(recipes.usage().active, 0)
    assert_equal(keys.usage().active, 0)
    print(
        "prepared public resolver: shared binding, physical result/value quota"
        " before business, last-owner reuse and all0: PASS"
    )
