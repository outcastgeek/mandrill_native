from effect.core.computation import Effect, HasMemory, Exit, EffectConstruction
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    FailureReason,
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


from std.atomic import Atomic
from std.builtin._coroutine import Coroutine
from std.time import sleep
from effect.runtime.native_future import (
    _native,
    _native_once,
    FutureContext,
    FutureCancellation,
    FutureFactory,
    OnceFutureFactory,
)
from effect.runtime.async_run import start_effect


__async def native_value(calls: SharedSlot[Atomic[Int64]]) -> Int:
    _ = calls._unsafe_mut_pointer()[].fetch_add(1)
    return 42


@fieldwise_init
struct ValueFactory(FutureFactory, OnceFutureFactory):
    comptime Value = Int
    comptime Environment = Env
    var calls: SharedSlot[Atomic[Int64]]

    def make(
        ref self, ref environment: Env, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Int, origin_of(self, environment, context)._mlir_origin
    ]:
        return native_value(self.calls)

    def make_once[
        origin: MutOrigin, //
    ](
        ref[origin] self, ref environment: Env, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Int, origin_of(self, environment, context)._mlir_origin
    ]:
        return native_value(self.calls)


@fieldwise_init
struct ScopeListenerFactory(FutureFactory):
    comptime Value = Int
    comptime Environment = Env
    var calls: SharedSlot[Atomic[Int64]]
    var listener: SharedSlot[Optional[FutureCancellation]]

    def make(
        ref self, ref environment: Env, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Int, origin_of(self, environment, context)._mlir_origin
    ]:
        self.listener._unsafe_mut_pointer()[] = context.cancellation.try_clone()
        return native_value(self.calls)


def normal_scope_close(
    mut construction: PreparedMemory,
    mut environment: Env,
    calls: SharedSlot[Atomic[Int64]],
) raises:
    var controls = PreparedMemory(1, 4096)
    var holder = (
        controls.reserve[Optional[FutureCancellation]]()
        .initialize(None)
        .share()
    )
    var recipe = Effect[Int, Int, Env].from_future[
        ScopeListenerFactory, refusal
    ](ScopeListenerFactory(calls.try_clone(), holder.try_clone()), construction)
    assert_equal(recipe.run(environment, Policy()).take(), 42)
    # Runtime retirement closes the invocation while its recipe stays alive.
    assert_equal(Bool(holder.value()), True)
    assert_equal(holder.value().value().is_closed(), True)
    assert_equal(holder.value().value().is_requested(), False)
    var listener = holder._unsafe_mut_pointer()[].take()
    _ = listener^
    assert_equal(environment.memory().usage().active, 0)
    _ = recipe^
    _ = holder^
    assert_equal(controls.usage().active, 0)


def success(capture: NoneType, var value: Int) -> Exit[Int, Int]:
    return Exit[Int, Int].success(value)


__async def native_wait(
    calls: SharedSlot[Atomic[Int64]], mut cancellation: FutureCancellation
) -> Int:
    calls._unsafe_mut_pointer()[].store(1)
    _ = __await cancellation
    calls._unsafe_mut_pointer()[].store(2)
    return 42


@fieldwise_init
struct WaitFactory(FutureFactory):
    comptime Value = Int
    comptime Environment = Env
    var calls: SharedSlot[Atomic[Int64]]

    def make(
        ref self, ref environment: Env, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Int, origin_of(self, environment, context)._mlir_origin
    ]:
        # Native cancellation is an owning handle retained in the invocation;
        # its wait registration is synchronized by the wake cell.
        return native_wait(self.calls, context.cancellation)


__async def native_denied(environment: Env) -> Outcome[Int, Int]:
    return Outcome[Int, Int].failure(environment.calls)


@fieldwise_init
struct DeniedFactory(FutureFactory, OnceFutureFactory):
    comptime Value = Outcome[Int, Int]
    comptime Environment = Env

    def make(
        ref self, ref environment: Env, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, environment, context)._mlir_origin
    ]:
        return native_denied(environment)

    def make_once[
        origin: MutOrigin, //
    ](
        ref[origin] self, ref environment: Env, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, environment, context)._mlir_origin
    ]:
        return native_denied(environment)


@fieldwise_init
struct ErrorMapper(Movable):
    var prefix: Int


def map_native_error(mapper: ErrorMapper, var value: Int) -> Int:
    return mapper.prefix + value


def map_native_error_once(var mapper: ErrorMapper, var value: Int) -> Int:
    return mapper.prefix + value


def public_failures(
    mut construction: PreparedMemory, mut environment: Env
) raises:
    environment.calls = 7
    var selected = EffectConstruction[Int, Env](
        construction.try_clone(), refusal
    )
    var first = Effect[Int, Int, Env].try_future[
        DeniedFactory, Int, ErrorMapper, map_native_error, refusal
    ](DeniedFactory(), ErrorMapper(100), construction)
    var second = Effect[Int, Int, Env].try_future_with_env_with_storage[
        DeniedFactory, Int, ErrorMapper, map_native_error
    ](selected, DeniedFactory(), ErrorMapper(200))
    var third = Effect[Int, Int, Env].try_future_once_with_storage[
        DeniedFactory, Int, ErrorMapper, map_native_error_once
    ](selected, DeniedFactory(), ErrorMapper(300))
    var code = 0
    try:
        _ = first.run(environment, Policy()).take()
    except error:
        code = error
    assert_equal(code, 107)
    try:
        _ = second.run(environment, Policy()).take()
    except error:
        code = error
    assert_equal(code, 207)
    try:
        _ = third.run(environment, Policy()).take()
    except error:
        code = error
    assert_equal(code, 307)
    try:
        _ = third.run(environment, Policy()).take()
    except error:
        code = error
    assert_equal(code, -40)
    assert_equal(environment.memory().usage().active, 0)


__async def take_owned(mut value: Optional[Owned]) -> Owned:
    return value.take()


@fieldwise_init
struct OwnedOnceFactory(OnceFutureFactory):
    comptime Value = Owned
    comptime Environment = Env
    var value: Optional[Owned]

    def make_once[
        origin: MutOrigin, //
    ](
        ref[origin] self, ref environment: Env, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Owned, origin_of(self, environment, context)._mlir_origin
    ]:
        return take_owned(self.value)


__async def native_full_failure(mut context: FutureContext) -> Exit[Int, Int]:
    try:
        var first = context.cleanup.reserve[CleanupRecord[Int]]()
        var second = context.cleanup.reserve[CleanupRecord[Int]]()
        var details = Finalization[Int](
            PrimaryOutcome[Int].failed(81),
            ReadyCleanup(first^, CleanupFailure[Int].failure(82)),
        )
        details.append_cleanup(
            ReadyCleanup(second^, CleanupFailure[Int].failure(83))
        )
        return Exit[Int, Int].failure(
            FailureReason[Int].finalization_failed(details^)
        )
    except error:
        return Exit[Int, Int].failure(FailureReason[Int].expected(-error.code))


@fieldwise_init
struct FullFactory(FutureFactory):
    comptime Value = Exit[Int, Int]
    comptime Environment = Env

    def make(
        ref self, ref environment: Env, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, environment, context)._mlir_origin
    ]:
        return native_full_failure(context)


@fieldwise_init
struct OwnedMapper(Movable):
    var payload: Owned

    def take(deinit self) -> Owned:
        return self.payload^


def consume_mapper(var mapper: OwnedMapper, var source: Int) -> Owned:
    return mapper^.take()


def owned_refusal(error: MemoryError) -> Owned:
    return Owned(-error.code)


@fieldwise_init
struct OwnedPolicy(FailurePolicy):
    comptime E = Owned

    def refusal(self, var reason: Refusal) -> Owned:
        return Owned(-reason.code)

    def interruption(self) -> Owned:
        return Owned(-20)

    def provider_failure(self, reason: ProviderFailure) -> Owned:
        return Owned(-30)

    def defect(self, var reason: Defect) -> Owned:
        return Owned(-40)

    def finalization(self, var reason: Finalization[Owned]) -> Owned:
        return Owned(-50)


def consuming_mapper(
    mut construction: PreparedMemory, mut environment: Env
) raises:
    var effect = Effect[Int, Owned, Env].try_future_once[
        DeniedFactory, Int, OwnedMapper, consume_mapper, owned_refusal
    ](DeniedFactory(), OwnedMapper(Owned(93)), construction)
    var code = 0
    try:
        _ = effect.run(environment, OwnedPolicy()).take()
    except error:
        code = error.value
    assert_equal(code, 93)
    try:
        _ = effect.run(environment, OwnedPolicy()).take()
    except error:
        code = error.value
    assert_equal(code, -40)
    assert_equal(environment.memory().usage().active, 0)


def public_ownership(
    mut construction: PreparedMemory,
    mut environment: Env,
    calls: SharedSlot[Atomic[Int64]],
) raises:
    from effect.memory.frames import RunFrames

    var owned = Effect[Owned, Int, Env].from_future_once[
        OwnedOnceFactory, refusal
    ](OwnedOnceFactory(Owned(91)), construction)
    var value = owned.run(environment, Policy()).take()
    assert_equal(value.value, 91)
    _ = value^
    var code = 0
    try:
        _ = owned.run(environment, Policy()).take()
    except error:
        code = error
    assert_equal(code, -40)
    var descriptor = EffectConstruction[Int, Env](
        construction.try_clone(), refusal
    )
    var full = Effect[Int, Int, Env].from_exit_future_with_context_with_storage[
        FullFactory
    ](descriptor, FullFactory())
    var raw = full._unsafe_run_exit(environment)
    try:
        _ = raw^.take()
    except reason:
        assert_equal(reason.cleanup_count(), 2)
        try:
            _ = reason^.into_primary()
        except details:
            assert_equal(
                details.primary.visit(
                    lambda () -> Int: 0,
                    lambda (e: Int) -> Int: e,
                    lambda (d: Defect) -> Int: 0,
                    lambda () -> Int: 0,
                    lambda (r: Refusal) -> Int: 0,
                    lambda (p: ProviderFailure) -> Int: 0,
                ),
                81,
            )
            var first_item = details.cleanups.pop()
            var first = first_item.take()
            assert_equal(
                first.visit(
                    lambda (e: Int) -> Int: e,
                    lambda (d: Defect) -> Int: 0,
                    lambda () -> Int: 0,
                    lambda (r: Refusal) -> Int: 0,
                    lambda (p: ProviderFailure) -> Int: 0,
                ),
                82,
            )
            var second_item = details.cleanups.pop()
            var second = second_item.take()
            assert_equal(
                second.visit(
                    lambda (e: Int) -> Int: e,
                    lambda (d: Defect) -> Int: 0,
                    lambda () -> Int: 0,
                    lambda (r: Refusal) -> Int: 0,
                    lambda (p: ProviderFailure) -> Int: 0,
                ),
                83,
            )
    assert_equal(environment.memory().usage().active, 0)
    var before = calls.value().load()
    var prepared = Effect[Int, Int, Env].from_prepared_future[
        ValueFactory, refusal
    ](ValueFactory(calls.try_clone()), construction)
    try:
        _ = prepared.run(environment, Policy()).take()
    except error:
        code = error
    assert_equal(code, -MemoryError.MissingRuntimeStorage)
    assert_equal(calls.value().load(), before)
    var work = PreparedMemory(32, 4096)
    var cleanup = PreparedMemory(8, 4096)
    var frames = RunFrames(work.try_clone(), cleanup.try_clone())
    assert_equal(
        prepared.run_with_frames(environment, frames, Policy()).take(), 42
    )
    assert_equal(work.usage().active, 0)
    assert_equal(cleanup.usage().active, 0)


def main() raises:
    var controls = PreparedMemory(1, 64)
    var calls = (
        controls.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var construction = PreparedMemory(64, 4096)
    var env = Env(PreparedMemory(32, 4096), 0, 0)
    var effect = Effect[Int, Int, Env].from_future[ValueFactory, refusal](
        ValueFactory(calls.try_clone()), construction
    )
    assert_equal(calls._unsafe_mut_pointer()[].load(), 0)
    assert_equal(effect.run(env, Policy()).take(), 42)
    assert_equal(effect.run(env, Policy()).take(), 42)
    assert_equal(calls._unsafe_mut_pointer()[].load(), 2)
    assert_equal(env.memory().usage().active, 0)
    var once = Effect[Int, Int, Env].from_future_once[ValueFactory, refusal](
        ValueFactory(calls.try_clone()), construction
    )
    var starved = Env(PreparedMemory(2, 4096), 0, 0)
    var code = 0
    try:
        _ = once.run(starved, Policy()).take()
    except error:
        code = error
    assert_equal(code, -MemoryError.NoSlot)
    assert_equal(calls._unsafe_mut_pointer()[].load(), 2)
    assert_equal(once.run(env, Policy()).take(), 42)
    try:
        _ = once.run(env, Policy()).take()
    except error:
        code = error
    assert_equal(code, -40)
    assert_equal(calls._unsafe_mut_pointer()[].load(), 3)
    assert_equal(env.memory().usage().active, 0)
    public_failures(construction, env)
    public_ownership(construction, env, calls)
    consuming_mapper(construction, env)
    normal_scope_close(construction, env, calls)
    calls._unsafe_mut_pointer()[].store(0)
    var selected = EffectConstruction[Int, Env](
        construction.try_clone(), refusal
    )
    var waiting = Effect[Int, Int, Env].from_future_with_env_with_storage[
        WaitFactory
    ](selected, WaitFactory(calls.try_clone()))
    var backing = PreparedMemory(32, 4096)
    var owned_env = Env(backing.try_clone(), 0, 0)
    var admitted = start_effect(Policy(), waiting^, owned_env^, wake=True)
    var driver, observer = admitted^.take()
    assert_equal(calls._unsafe_mut_pointer()[].load(), 0)
    _ = driver.poll()
    for _ in range(10000):
        if calls._unsafe_mut_pointer()[].load() == 1:
            break
        sleep(0.0001)
    assert_equal(calls._unsafe_mut_pointer()[].load(), 1)
    driver.request_cancel()
    while not driver.poll():
        sleep(0.0001)
    var observed = observer.poll()
    var data = observed.take()
    try:
        _ = data^.take()
    except error:
        code = error
    assert_equal(code, -20)
    assert_equal(calls._unsafe_mut_pointer()[].load(), 2)
    assert_equal(backing.usage().active, 0)
    print(
        "native future: cold coroutine factories, actual completion, once"
        " retry, suspension and settled cancellation PASS"
    )
