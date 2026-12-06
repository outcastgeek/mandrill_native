"""Selected service boundary mapping provider failures once while preserving scope release."""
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
    ServiceContext,
    ServiceBody,
    service_operation_try_sync,
)
from effect.memory.frames import RunFrames
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution


@fieldwise_init
struct Application(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct ProviderError(Movable):
    var raw: Int


@fieldwise_init
struct AppError(Movable):
    var code: Int


def capacity(error: MemoryError) -> AppError:
    return AppError(error.code)


struct Errors(FailurePolicy):
    comptime E = AppError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> AppError:
        return AppError(reason.code)

    def interruption(self) -> AppError:
        return AppError(-1)

    def provider_failure(self, reason: ProviderFailure) -> AppError:
        return AppError(-2)

    def defect(self, var reason: Defect) -> AppError:
        return AppError(-3)

    def finalization(self, var reason: Finalization[AppError]) -> AppError:
        return AppError(-4)


@fieldwise_init
struct KeyValueService(Movable):
    var offset: Int


@fieldwise_init
struct MapError(Movable, def(var ProviderError) -> AppError):
    def __call__(self, var err: ProviderError) -> AppError:
        return AppError(err.raw + 500)


@fieldwise_init
struct ReadOffset(Movable, def(KeyValueService) -> Outcome[Int, Int]):
    var key: Int

    def __call__(self, svc: KeyValueService) -> Outcome[Int, Int]:
        return .success(svc.offset + self.key)


@fieldwise_init
struct WrapNative(Movable, def(var Int) -> ProviderError):
    def __call__(self, var raw: Int) -> ProviderError:
        return ProviderError(raw)


def body_impl(
    key: Int,
    var ctx: ServiceContext[
        KeyValueService, ProviderError, AppError, Application, MapError
    ],
    mut env: Application,
) -> Effect[Int, AppError, Application]:
    var op = service_operation_try_sync[
        KeyValueService, Int, ProviderError, Application, Int
    ](ReadOffset(key), WrapNative())
    return ctx.bind_operation(op^)


def after_select(
    key: Int,
    var svc: KeyValueService,
    mapper: SharedSlot[MapError],
    construction: EffectConstruction[AppError, Application],
    execution: PreparedScopedExecution[AppError],
) -> Effect[Int, AppError, Application]:
    return ServiceBody.from_body[
        KeyValueService,
        ProviderError,
        Int,
        AppError,
        Application,
        MapError,
        Int,
        body_impl,
    ](construction, execution, svc^, mapper, key)


def main() raises:
    var plan = MemoryPlan(2 * 1024 * 1024)
    var work = PreparedMemory(128, 8192)
    var recipes = PreparedMemory(128, 8192)
    var cleanup_mem = PreparedMemory(32, 4096)
    var cleanup_pool = PreparedCleanupPool[AppError].prepare(plan, 8, 2)
    var cleanup = PreparedCleanupConfig[AppError].new(
        cleanup_pool^, cleanup_mem.try_clone()
    )
    var scopes = (
        PreparedScopePool[AppError]
        .prepare(plan, 4, PreparedScopeLimits(4, 1), work.try_clone())
        .with_cleanup(cleanup.try_clone())
    )
    var frames = RunFrames(work.try_clone(), cleanup_mem^)
    var execution = PreparedScopedExecution[AppError].try_new(scopes, frames)
    var construction = EffectConstruction[AppError, Application](
        recipes^, capacity
    )
    var app = Application(work^)

    var selected = Effect[
        KeyValueService, AppError, Application
    ].from_result_once_with_storage(construction, .success(KeyValueService(40)))
    var program = ServiceBody.select[
        KeyValueService,
        ProviderError,
        Int,
        AppError,
        Application,
        MapError,
        Int,
        after_select,
    ](construction, execution, selected^, MapError(), 2)
    var value = 0
    try:
        value = program.run(app, Errors()).take()
    except err:
        raise Error("service error", err.code)
    print("service value:", value)
