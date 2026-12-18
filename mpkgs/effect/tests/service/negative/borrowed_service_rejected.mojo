"""Borrowed/unaudited service capture inside ServiceBody.select must be rejected at compile time."""
from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    MemoryPlan,
    PreparedCleanupPool,
    PreparedCleanupConfig,
    ServiceBody,
)
from effect.memory.frames import RunFrames
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution


@fieldwise_init
struct Env(HasMemory):
    var mem: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


@fieldwise_init
struct ProvErr(Movable):
    var code: Int


@fieldwise_init
struct AppErr(Movable):
    var code: Int


def mem_err(error: MemoryError) -> AppErr:
    return AppErr(error.code)


@fieldwise_init
struct MapErr(Movable, def(var ProvErr) -> AppErr):
    def __call__(self, var x: ProvErr) -> AppErr:
        return AppErr(x.code)


@fieldwise_init
struct BorrowedService(Movable):
    var ptr: Optional[Pointer[Int, MutUnsafeUntrackedOrigin]]


def body(
    unused: NoneType,
    var service: BorrowedService,
    mapper: SharedSlot[MapErr],
    construction: EffectConstruction[AppErr, Env],
    execution: PreparedScopedExecution[AppErr],
) -> Effect[Int, AppErr, Env]:
    return Effect[Int, AppErr, Env].from_result_once_with_storage(
        construction, .success(1)
    )


# The compiler reports this comptime capture instantiation failure on main.
# expected-error: stored capture contains a borrowed reference
def main() raises:
    var plan = MemoryPlan(2 * 1024 * 1024)
    var mem = PreparedMemory(64, 4096)
    var cp = PreparedCleanupPool[AppErr].prepare(plan, 4, 2)
    var cc = PreparedCleanupConfig[AppErr].new(cp^, mem.try_clone())
    var sp = (
        PreparedScopePool[AppErr]
        .prepare(plan, 2, PreparedScopeLimits(4, 1), mem.try_clone())
        .with_cleanup(cc.try_clone())
    )
    var frames = RunFrames(mem.try_clone(), mem.try_clone())
    var ex = PreparedScopedExecution[AppErr].try_new(sp, frames)
    var c = EffectConstruction[AppErr, Env](mem.try_clone(), mem_err)
    var sel = Effect[
        BorrowedService, AppErr, Env
    ].from_result_once_with_storage(c, .success(BorrowedService(None)))
    _ = ServiceBody.select[
        BorrowedService, ProvErr, Int, AppErr, Env, MapErr, NoneType, body
    ](c, ex, sel^, MapErr(), None)
