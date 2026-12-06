"""Existing MAX owned Effect fork retains a Request loader through native join."""
from std.collections import Array
from max.gpu.host import DeviceContext
from std.testing import assert_equal, assert_true
from effect.data._request_fork import _prepare_request_fork_checked
from effect.data._request_loader import (
    _PreparedLoader,
    _fork_prepared_loader,
    _LoaderEnvironment,
)
from effect.data.request_resolver import RequestResolverError
from effect.data.request_batch import PreparedResolvedBatch
from effect.runtime.max_cpu import MAXCPUProvider, RawEffectFiberOperation
from effect.runtime.poll import RunContext
from effect.scope.owner import ScopeOwner, OwnedFiber, ResourceValue
from effect.data._request_lifetime import _prepare_lifetime, _ResolverLifetime
from effect.core.computation import Effect
from effect.core.outcome import PrimaryOutcome, Outcome, FailureReason
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from loader import Writer, Env, make, success


def mark_started(calls: SharedSlot[Int]) -> NoneType:
    calls._unsafe_mut_pointer()[] += 1
    return None


def capacity_reason(error: MemoryError) -> RequestResolverError[Int]:
    return RequestResolverError[Int].memory(error.copy())


def checked_admission() raises:
    var memory = PreparedMemory(16, 8192)
    var construction = PreparedMemory(4, 8192)
    var selected = PreparedMemory(0, 8192)
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var provider = MAXCPUProvider[1](contexts^, memory)
    var scope = ScopeOwner[RequestResolverError[Int]](suspending_releases=True)
    var calls = memory.reserve[Int]().initialize(0).share()
    var recipe = Effect[
        NoneType, RequestResolverError[Int], _LoaderEnvironment
    ].sync[SharedSlot[Int], mark_started, capacity_reason](
        calls.try_clone(), construction
    )
    var context = RunContext()
    var refused = False
    try:
        _ = _prepare_request_fork_checked[RequestResolverError[Int], 1](
            recipe^, selected, provider, scope, context, None
        )
    except admission:
        var parts = admission^.into_parts()
        if parts.isa[MemoryError]():
            var facts = parts^.unwrap[MemoryError]()
            refused = facts.code == MemoryError.NoSlot
            assert_equal(facts.available, 0)
    assert_true(refused)
    assert_equal(calls.value(), 0)
    assert_equal(selected.usage().active, 0)
    var report = scope.close_collect(
        PrimaryOutcome[RequestResolverError[Int]].succeeded()
    )
    assert_true(not report.has_failures())
    _ = report^
    _ = scope^
    _ = provider^
    _ = calls^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)


def main() raises:
    checked_admission()
    var memory = PreparedMemory(80, 8192)
    var recipes = PreparedMemory(4, 8192)
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var provider = MAXCPUProvider[1](contexts^, memory)
    var scope = ScopeOwner[RequestResolverError[Int]](suspending_releases=True)
    var context = RunContext()
    var batch = Writer(memory, 2, 0)
    batch._install(21)
    batch._install(22)
    var loader = Optional(
        _PreparedLoader[Int, Int, Int, Env, make](
            batch^, Env(memory.try_clone(), recipes.try_clone()), memory, 0
        )
    )
    comptime Fiber = OwnedFiber[
        RawEffectFiberOperation[
            PreparedResolvedBatch[Int, Int],
            RequestResolverError[Int],
            _LoaderEnvironment,
            1,
        ],
        RequestResolverError[Int],
    ]
    var root: ResourceValue[_ResolverLifetime[RequestResolverError[Int]]]
    try:
        root = _prepare_lifetime(scope, memory)
    except:
        raise Error("scoped native lifetime admission failed")

    def spawn(
        inner: _ResolverLifetime[RequestResolverError[Int]],
    ) {mut provider, mut loader, mut context, memory} -> Optional[
        Outcome[Fiber, FailureReason[RequestResolverError[Int]]]
    ]:
        def launch(
            mut children: ScopeOwner[RequestResolverError[Int]],
        ) {mut provider, mut loader, mut context, memory} -> Outcome[
            Fiber, FailureReason[RequestResolverError[Int]]
        ]:
            try:
                return Outcome[
                    Fiber, FailureReason[RequestResolverError[Int]]
                ].success(
                    _fork_prepared_loader[Int, Int, Int, Env, make, 1](
                        loader.take(), memory, provider, children, context
                    )
                )
            except reason:
                return Outcome[
                    Fiber, FailureReason[RequestResolverError[Int]]
                ].failure(reason^)

        return inner.with_scope(launch)

    var pinned = root.with_value(spawn)
    var checked = pinned.take()
    var selected = checked.take()
    var fiber = success(selected^)
    # Drop all resolver observation of this child scope. Parent owns custody.
    _ = root^
    var joined: Optional[
        Outcome[
            PreparedResolvedBatch[Int, Int],
            FailureReason[RequestResolverError[Int]],
        ]
    ]
    try:
        joined = fiber.join()
    except:
        raise Error("scoped native loader join failed")
    var result = success(joined.take())
    assert_equal(len(result), 2)
    var first = result.pop_front()
    var value = success(first.take())
    assert_equal(value.value(), 42)
    _ = value^
    var second = result.pop_front()
    var last = success(second.take())
    assert_equal(last.value(), 44)
    _ = last^
    _ = result^
    _ = fiber^
    var report = scope.close_collect(
        PrimaryOutcome[RequestResolverError[Int]].succeeded()
    )
    assert_true(not report.has_failures())
    _ = report^
    _ = scope^
    assert_equal(memory.usage().active, 1)
    assert_equal(recipes.usage().active, 0)
    _ = provider^
    assert_equal(memory.usage().active, 0)
    print(
        "request loader: actual MAX task + stock native drive + owned scope"
        " join, ordered output; all records retired: PASS"
    )
