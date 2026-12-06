"""Selected service operations, resources, and scoped ServiceBody tests."""
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    MemoryPlan,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    PreparedCleanupPool,
    PreparedCleanupConfig,
    ServiceOperation,
    ServiceResource,
    ApplicationEffect,
    ServiceContext,
    ServiceBody,
    service_operation_try_sync,
    service_operation_try_future,
)
from effect.memory.frames import RunFrames
from effect.runtime.poll import PendingOperation, RunContext
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.scope.owner import ResourceValue


@fieldwise_init
struct AppEnv(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct ProviderErr(Movable):
    var raw: Int


@fieldwise_init
struct AppErr(Movable):
    var code: Int


def app_mem(error: MemoryError) -> AppErr:
    return AppErr(error.code)


def provider_mem(error: MemoryError) -> ProviderErr:
    return ProviderErr(error.code)


struct AppPolicy(FailurePolicy):
    comptime E = AppErr

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> AppErr:
        return AppErr(reason.code)

    def interruption(self) -> AppErr:
        return AppErr(-1)

    def provider_failure(self, reason: ProviderFailure) -> AppErr:
        return AppErr(-2)

    def defect(self, var reason: Defect) -> AppErr:
        return AppErr(-3)

    def finalization(self, var reason: Finalization[AppErr]) -> AppErr:
        return AppErr(-4)


@fieldwise_init
struct Client(Movable):
    var base: Int
    var releases: SharedSlot[Atomic[Int]]
    var recipes: PreparedMemory


@fieldwise_init
struct MapProvider(Movable, def(var ProviderErr) -> AppErr):
    var mappings: SharedSlot[Atomic[Int]]

    def __call__(self, var error: ProviderErr) -> AppErr:
        _ = self.mappings._unsafe_mut_pointer()[].fetch_add(1)
        return AppErr(error.raw + 1000)


@fieldwise_init
struct SyncRead(Movable, def(Client) -> Outcome[Int, Int]):
    var fail: Bool

    def __call__(self, client: Client) -> Outcome[Int, Int]:
        if self.fail:
            return .failure(client.base)
        return .success(client.base + 5)


@fieldwise_init
struct NativeToProvider(Movable, def(var Int) -> ProviderErr):
    def __call__(self, var raw: Int) -> ProviderErr:
        return ProviderErr(raw + 1)


@fieldwise_init
struct ImmediateNativeOp(PendingOperation):
    comptime A = Int
    comptime E = Int
    var fail: Bool
    var value: Int

    def poll(mut self, mut context: RunContext) -> Optional[Outcome[Int, Int]]:
        if self.fail:
            return Outcome[Int, Int].failure(self.value)
        return Outcome[Int, Int].success(self.value)

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


@fieldwise_init
struct FutureRead(Movable, def(Client) -> ImmediateNativeOp):
    var fail: Bool

    def __call__(self, client: Client) -> ImmediateNativeOp:
        return ImmediateNativeOp(self.fail, client.base)


@fieldwise_init
struct OpenHandle(Movable, def(Client) -> Effect[Int, ProviderErr, AppEnv]):
    def __call__(self, client: Client) -> Effect[Int, ProviderErr, AppEnv]:
        try:
            var pc = EffectConstruction[ProviderErr, AppEnv](
                client.recipes.try_clone(), provider_mem
            )
            return Effect[
                Int, ProviderErr, AppEnv
            ].from_result_once_with_storage(pc, .success(client.base * 2))
        except error:
            return .refused(error^, provider_mem)


@fieldwise_init
struct CloseHandle(
    Movable, def(var Int) -> Effect[NoneType, ProviderErr, AppEnv]
):
    var releases: SharedSlot[Atomic[Int]]
    var recipes: PreparedMemory

    def __call__(
        self, var handle: Int
    ) -> Effect[NoneType, ProviderErr, AppEnv]:
        _ = self.releases._unsafe_mut_pointer()[].fetch_add(1)
        try:
            var pc = EffectConstruction[ProviderErr, AppEnv](
                self.recipes.try_clone(), provider_mem
            )
            return Effect[
                NoneType, ProviderErr, AppEnv
            ].from_result_once_with_storage(pc, .success(None))
        except error:
            return .refused(error^, provider_mem)


@fieldwise_init
struct BodyMode(Movable):
    var mode: Int  # 0=app_err, 1=provider_sync_err, 2=provider_future_err, 3=resource_ok


def after_resource(
    unused: NoneType, var res: ResourceValue[Int], mut env: AppEnv
) -> Effect[Int, AppErr, AppEnv]:
    var read = res.with_value(lambda (v: Int) -> Int: v)
    var val = read.or_else(-1)
    try:
        var c = EffectConstruction[AppErr, AppEnv](
            env.memory().try_clone(), app_mem
        )
        return Effect[Int, AppErr, AppEnv].from_result_once_with_storage(
            c, .success(val)
        )
    except error:
        return .refused(error^, app_mem)


def run_body(
    mode: BodyMode,
    var ctx: ServiceContext[Client, ProviderErr, AppErr, AppEnv, MapProvider],
    mut env: AppEnv,
) -> Effect[Int, AppErr, AppEnv]:
    if mode.mode == 1:
        var op = service_operation_try_sync[
            Client, Int, ProviderErr, AppEnv, Int
        ](SyncRead(True), NativeToProvider())
        return ctx.bind_operation(op^)
    if mode.mode == 2:
        var fop = service_operation_try_future[
            Client, Int, ProviderErr, AppEnv, Int
        ](FutureRead(True), NativeToProvider())
        return ctx.bind_operation(fop^)
    if mode.mode == 3:
        try:
            var res = ServiceResource[
                Client, Int, ProviderErr, AppEnv, OpenHandle, CloseHandle
            ].new(
                OpenHandle(),
                CloseHandle(
                    ctx.service().releases.try_clone(),
                    ctx.service().recipes.try_clone(),
                ),
            )
            var acquired = ctx.bind_resource(
                res^, AppEnv(env.memory().try_clone())
            )
            return acquired^.flat_map_with_storage[
                NoneType, Int, after_resource
            ](ctx.construction(), None)
        except error:
            return .construction_refused(ctx.construction(), error^)
    var app_fail = Effect[Int, AppErr, AppEnv].from_result_once_with_storage(
        ctx.construction(), Outcome[Int, AppErr].failure(AppErr(77))
    )
    return ctx.bind(
        ApplicationEffect[Client, Int, ProviderErr, AppErr, AppEnv](app_fail^)
    )


def on_selected(
    mode: BodyMode,
    var client: Client,
    mapper: SharedSlot[MapProvider],
    construction: EffectConstruction[AppErr, AppEnv],
    execution: PreparedScopedExecution[AppErr],
) -> Effect[Int, AppErr, AppEnv]:
    return ServiceBody.from_body[
        Client,
        ProviderErr,
        Int,
        AppErr,
        AppEnv,
        MapProvider,
        BodyMode,
        run_body,
    ](
        construction,
        execution,
        client^,
        mapper,
        BodyMode(mode.mode),
    )


def main() raises:
    var plan = MemoryPlan(4 * 1024 * 1024)
    var work = PreparedMemory(256, 16384)
    var recipes = PreparedMemory(256, 16384)
    var cleanup_mem = PreparedMemory(64, 8192)
    var cleanup_controls = PreparedMemory(64, 8192)
    var cleanup_pool = PreparedCleanupPool[AppErr].prepare(plan, 16, 4)
    var cleanup = PreparedCleanupConfig[AppErr].new(
        cleanup_pool^, cleanup_controls^
    )
    var scopes = (
        PreparedScopePool[AppErr]
        .prepare(plan, 8, PreparedScopeLimits(8, 2), work.try_clone())
        .with_cleanup(cleanup.try_clone())
    )
    var frames = RunFrames(work.try_clone(), cleanup_mem.try_clone())
    var execution = PreparedScopedExecution[AppErr].try_new(scopes, frames)
    var construction = EffectConstruction[AppErr, AppEnv](
        recipes.try_clone(), app_mem
    )
    var env = AppEnv(work.try_clone())
    var mappings = (
        work.reserve[Atomic[Int]]().initialize(Atomic[Int](0)).share()
    )
    var releases = (
        work.reserve[Atomic[Int]]().initialize(Atomic[Int](0)).share()
    )

    # 1. Constrained storage refuses mapper admission before selection runs.
    var empty = PreparedMemory(0, 1024)
    var constrained = EffectConstruction[AppErr, AppEnv](empty^, app_mem)
    var sel_empty = Effect[
        Client, AppErr, AppEnv
    ].from_result_once_with_storage(
        construction,
        .success(Client(7, releases.try_clone(), recipes.try_clone())),
    )
    var refused = ServiceBody.select[
        Client,
        ProviderErr,
        Int,
        AppErr,
        AppEnv,
        MapProvider,
        BodyMode,
        on_selected,
    ](
        constrained,
        execution,
        sel_empty^,
        MapProvider(mappings.try_clone()),
        BodyMode(1),
    )
    var refused_code = 0
    try:
        _ = refused.run(env, AppPolicy()).take()
    except err:
        refused_code = err.code
    assert_equal(refused_code, MemoryError.NoSlot)
    assert_equal(mappings.value().load(), 0)

    # 2. Provider sync failure maps once (base 7 + 1 -> 8 -> 1008)
    var sel1 = Effect[Client, AppErr, AppEnv].from_result_once_with_storage(
        construction,
        .success(Client(7, releases.try_clone(), recipes.try_clone())),
    )
    var p1 = ServiceBody.select[
        Client,
        ProviderErr,
        Int,
        AppErr,
        AppEnv,
        MapProvider,
        BodyMode,
        on_selected,
    ](
        construction,
        execution,
        sel1^,
        MapProvider(mappings.try_clone()),
        BodyMode(1),
    )
    var c1 = 0
    try:
        _ = p1.run(env, AppPolicy()).take()
    except err:
        c1 = err.code
    assert_equal(c1, 1008)
    assert_equal(mappings.value().load(), 1)

    # 3. Provider future failure maps once (base 7 + 1 -> 8 -> 1008)
    var sel2 = Effect[Client, AppErr, AppEnv].from_result_once_with_storage(
        construction,
        .success(Client(7, releases.try_clone(), recipes.try_clone())),
    )
    var p2 = ServiceBody.select[
        Client,
        ProviderErr,
        Int,
        AppErr,
        AppEnv,
        MapProvider,
        BodyMode,
        on_selected,
    ](
        construction,
        execution,
        sel2^,
        MapProvider(mappings.try_clone()),
        BodyMode(2),
    )
    var c2 = 0
    try:
        _ = p2.run(env, AppPolicy()).take()
    except err:
        c2 = err.code
    assert_equal(c2, 1008)
    assert_equal(mappings.value().load(), 2)

    # 4. Ordinary application failure is NOT provider-mapped again (remains 77, mappings stays 2)
    var sel0 = Effect[Client, AppErr, AppEnv].from_result_once_with_storage(
        construction,
        .success(Client(7, releases.try_clone(), recipes.try_clone())),
    )
    var p0 = ServiceBody.select[
        Client,
        ProviderErr,
        Int,
        AppErr,
        AppEnv,
        MapProvider,
        BodyMode,
        on_selected,
    ](
        construction,
        execution,
        sel0^,
        MapProvider(mappings.try_clone()),
        BodyMode(0),
    )
    var c0 = 0
    try:
        _ = p0.run(env, AppPolicy()).take()
    except err:
        c0 = err.code
    assert_equal(c0, 77)
    assert_equal(mappings.value().load(), 2)

    # 5. ServiceResource acquires and releases once on scope close (value = 14, releases = 1)
    var sel3 = Effect[Client, AppErr, AppEnv].from_result_once_with_storage(
        construction,
        .success(Client(7, releases.try_clone(), recipes.try_clone())),
    )
    var p3 = ServiceBody.select[
        Client,
        ProviderErr,
        Int,
        AppErr,
        AppEnv,
        MapProvider,
        BodyMode,
        on_selected,
    ](
        construction,
        execution,
        sel3^,
        MapProvider(mappings.try_clone()),
        BodyMode(3),
    )
    var v3 = 0
    try:
        v3 = p3.run(env, AppPolicy()).take()
    except err:
        raise Error("unexpected resource failure", err.code)
    assert_equal(v3, 14)
    assert_equal(releases.value().load(), 1)
