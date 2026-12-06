"""Reusable bindings route use and escaping observations through one scope engine."""
from effect.scope.resource import (
    ResourceBinding,
    resource_admission_execution_layout,
)
from effect.scope.layout import scope_execution_layout
from effect.scope.owner import ResourceValue
from effect.core.computation import Effect, Exit
from effect.scope.shared import SharedScope, ScopeCloseStatus
from effect.runtime.poll import RunContext
from effect.memory.storage import PreparedMemory, SharedSlot
from std.atomic import Atomic
from std.testing import assert_equal
from layer_scoped import Env, Cleanup, acquire, release, refusal
from acquisition import Events, Control, EffectAcquire
from policy import Policy


@fieldwise_init
struct Use(Movable):
    var construction: PreparedMemory
    var count: SharedSlot[Atomic[Int64]]


def use(
    capture: Use, var handle: ResourceValue[Int], mut env: Env
) -> Effect[Int, Int, Env]:
    _ = capture.count._unsafe_mut_pointer()[].fetch_add(1)
    try:
        var construction = capture.construction.try_clone()
        return handle.access[NoneType, Int, Int, Env, read_value, refusal](
            None, construction
        )
    except error:
        var refused = Effect[Int, Int, Env](refusal)
        refused._refusal = error^
        return refused^


def read_value(capture: NoneType, value: Int) -> Int:
    return value + 1


def escape(
    capture: Use, var handle: ResourceValue[Int], mut env: Env
) -> Effect[ResourceValue[Int], Int, Env]:
    try:
        var construction = capture.construction.try_clone()
        return Effect[ResourceValue[Int], Int, Env].succeed_once[refusal](
            handle^, construction
        )
    except error:
        var refused = Effect[ResourceValue[Int], Int, Env](refusal)
        refused._refusal = error^
        return refused^


def main() raises:
    verify_environment_lifetime()
    var memory = PreparedMemory(48, 8192)
    var construction = PreparedMemory(32, 8192)
    var control = (
        memory.reserve[Events]()
        .initialize(
            Events(
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](1),
                Atomic[Int64](2),
            )
        )
        .share()
    )
    var count = (
        memory.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var acquisition = Effect[Int, Int, Env].pending_reason[
        Control, EffectAcquire, acquire, refusal
    ](control.try_clone(), construction)
    var binding = ResourceBinding[Control, Int, Int, Env, Cleanup, release].new(
        acquisition^, control.try_clone(), construction
    )
    var clone = binding.try_clone()
    var program = clone.use_with[Use, Int, use, refusal](
        Use(construction.try_clone(), count.try_clone()), construction
    )
    assert_equal(control.value().started.load(), Int64(0))
    var env = Env(memory.try_clone())
    assert_equal(program.run(env, Policy()).take(), 43)
    assert_equal(program.run(env, Policy()).take(), 43)
    assert_equal(control.value().started.load(), Int64(2))
    assert_equal(control.value().released.load(), Int64(2))
    assert_equal(count.value().load(), Int64(2))
    var escaped = binding.use_with[Use, ResourceValue[Int], escape, refusal](
        Use(construction.try_clone(), count.try_clone()), construction
    )
    var handle = escaped.run(env, Policy()).take()
    assert_equal(
        Bool(handle.with_value(lambda (value: Int) -> Int: value)), False
    )
    assert_equal(control.value().released.load(), Int64(3))
    var access = handle.access[NoneType, Int, Int, Env, read_value, refusal](
        None, construction
    )
    var ended = access.run(env, Policy())
    assert_equal(
        ended.visit(
            lambda (value: Int) -> Int: value, lambda (error: Int) -> Int: error
        ),
        -40,
    )
    _ = ended^
    _ = access^
    _ = handle^
    var scope = SharedScope[Int].prepare(memory, 1)
    var context = RunContext()
    var initial_context = context.try_capture(memory)
    _ = initial_context^
    var before_admission = memory.usage().active
    var abandoned = binding.admit_scoped(
        scope, Env(memory.try_clone()), context
    )
    assert_equal(control.value().started.load(), Int64(3))
    _ = abandoned^
    assert_equal(memory.usage().active, before_admission)
    var admitted = binding.admit_scoped(scope, Env(memory.try_clone()), context)
    var operation = admitted^.run()
    var installed = operation.poll(context)
    var resource: ResourceValue[Int]
    try:
        resource = installed.take().take()
    except:
        raise Error("admitted acquisition failed")
    var inspected = resource.with_value(lambda (v: Int) -> Int: v)
    assert_equal(inspected.take(), 42)
    _ = operation^
    assert_equal(scope.poll_close(context).value().kind, ScopeCloseStatus.Clean)
    assert_equal(Bool(resource.with_value(lambda (v: Int) -> Int: v)), False)
    _ = resource^
    var report = scope._unsafe_take_report()
    _ = report^
    _ = scope^
    var native_scope = SharedScope[Int].prepare(memory, 1)
    var native_admission = binding.admit_scoped(
        native_scope, Env(memory.try_clone()), context
    )
    var native = native_admission^.settle(Exit[Int, Int].success(42))
    var settled = native.poll(context)
    assert_equal(settled.value().is_success(), True)
    assert_equal(control.value().started.load(), Int64(4))
    _ = settled^
    _ = native^
    assert_equal(
        native_scope.poll_close(context).value().kind, ScopeCloseStatus.Clean
    )
    var native_report = native_scope._unsafe_take_report()
    _ = native_report^
    _ = native_scope^
    assert_equal(control.value().released.load(), Int64(5))
    var lost_scope = SharedScope[Int].prepare(memory, 1)
    var lost_admission = binding.admit_scoped(
        lost_scope, Env(memory.try_clone()), context
    )
    var lost = lost_admission^.settle(Exit[Int, Int].success(42))
    _ = lost^
    assert_equal(control.value().started.load(), Int64(4))
    assert_equal(
        lost_scope.poll_close(context).value().kind, ScopeCloseStatus.Clean
    )
    assert_equal(control.value().released.load(), Int64(6))
    var lost_report = lost_scope._unsafe_take_report()
    _ = lost_report^
    _ = lost_scope^
    _ = escaped^
    _ = program^
    _ = clone^
    _ = binding^
    _ = env^
    _ = control^
    _ = count^
    _ = context^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)


from effect.core.computation import HasMemory


@fieldwise_init
struct OwnedEnv(HasMemory):
    var backing: PreparedMemory
    var retired: SharedSlot[Atomic[Int64]]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing

    def __deinit__(deinit self):
        _ = self.retired._unsafe_mut_pointer()[].fetch_add(1)


def verify_environment_lifetime() raises:
    var layout = (
        resource_admission_execution_layout[
            Control, Int, Int, OwnedEnv, Cleanup, release
        ]()
        .maximum(scope_execution_layout[Int]())
        .maximum(Effect[Int, Int, OwnedEnv].sync_recipe_layout[Int]())
    )
    var memory = PreparedMemory(
        24, layout.size(), alignment=max(64, layout.alignment())
    )
    var construction = PreparedMemory(
        12, layout.size(), alignment=max(64, layout.alignment())
    )
    var control = (
        memory.reserve[Events]()
        .initialize(
            Events(
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](1),
                Atomic[Int64](2),
            )
        )
        .share()
    )
    var retired = (
        memory.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var acquisition = Effect[Int, Int, OwnedEnv].leaf_context[
        NoneType, masked_acquire, refusal
    ](None, construction)
    var binding = ResourceBinding[
        Control, Int, Int, OwnedEnv, Cleanup, release
    ].new(acquisition^, control.try_clone(), construction)
    var scope = SharedScope[Int].prepare(memory, 1)
    var context = RunContext()
    context.mask_depth = 2
    var admission = binding.admit_scoped(
        scope, OwnedEnv(memory.try_clone(), retired.try_clone()), context
    )
    _ = context^
    var polling = RunContext()
    var operation = admission^.run()
    var result = operation.poll(polling)
    assert_equal(result.value().is_success(), True)
    _ = operation^
    assert_equal(retired.value().load(), Int64(0))
    assert_equal(scope.poll_close(polling).value().kind, ScopeCloseStatus.Clean)
    assert_equal(retired.value().load(), Int64(1))
    assert_equal(control.value().released.load(), Int64(1))
    var report = scope._unsafe_take_report()
    _ = report^
    _ = result^
    _ = scope^
    _ = binding^
    _ = retired^
    _ = control^
    _ = polling^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)


def masked_acquire(
    capture: NoneType, mut env: OwnedEnv, mut context: RunContext
) -> Exit[Int, Int]:
    from effect.core.outcome import FailureReason

    if context.mask_depth != 2:
        return Exit[Int, Int].failure(FailureReason[Int].expected(99))
    return Exit[Int, Int].success(42)
