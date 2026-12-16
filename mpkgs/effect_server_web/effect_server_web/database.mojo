"""Optional SQL database readiness and sync probes sharing `effect_sql.SqlClient` / `SqlKernel`."""

from effect import (
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    HasMemory,
    MemoryError,
    PreparedMemory,
)
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import OneShotStatement, SharedTokioRuntime, SqlClient, SqlError
from .errors import WebError
from .ffi import (
    CWebSqlSyncObservation,
    WEB_OK,
    ffi_web_sql_readiness,
    ffi_web_sql_readiness_kernel,
    ffi_web_sql_sync_observation,
)
from .security import WebRuntimeHandle


@fieldwise_init
struct SqlSyncObservation(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Safe sync telemetry projected from `crates/effect_server_web::database::SyncObservation`.
    """

    var cdc_operations: Int64
    var main_wal_bytes: UInt64
    var revert_wal_bytes: UInt64
    var network_sent_bytes: Int
    var network_received_bytes: Int
    var last_pull_unix_seconds: Int64
    var last_push_unix_seconds: Int64
    var has_last_pull: Bool
    var has_last_push: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CWebSqlSyncObservation) -> Self:
        return Self(
            raw.cdc_operations,
            raw.main_wal_bytes,
            raw.revert_wal_bytes,
            Int(raw.network_sent_bytes),
            Int(raw.network_received_bytes),
            raw.last_pull_unix_seconds,
            raw.last_push_unix_seconds,
            raw.has_last_pull != UInt8(0),
            raw.has_last_push != UInt8(0),
        )


def sql_readiness_probe(
    web_runtime: WebRuntimeHandle,
    tokio_runtime: SharedTokioRuntime,
    sql_client: SqlClient,
) raises WebError -> Bool:
    """Run synchronous `effect_server_web::database::readiness` over shared `SqlClient` on `web_runtime`'s regional `RunFrames`.

    Prefer `sql_readiness_async_effect` inside async HTTP/ASGI handlers to avoid blocking
    a Tokio worker thread.
    """
    var ready = UInt8(0)
    var st = ffi_web_sql_readiness(
        web_runtime.raw_handle(),
        tokio_runtime.raw_handle(),
        sql_client.client_raw_handle(),
        ready,
    )
    if st != WEB_OK:
        raise WebError.from_status(st)
    return ready != UInt8(0)


def sql_kernel_readiness_probe(
    web_runtime: WebRuntimeHandle,
    tokio_runtime: SharedTokioRuntime,
    sql_client: SqlClient,
) raises WebError -> Bool:
    """Run a synchronous `SELECT 1` readiness probe directly over `sql_client.kernel_raw_handle()` on `web_runtime`'s regional `RunFrames`.
    """
    var ready = UInt8(0)
    var st = ffi_web_sql_readiness_kernel(
        web_runtime.raw_handle(),
        tokio_runtime.raw_handle(),
        sql_client.kernel_raw_handle(),
        ready,
    )
    if st != WEB_OK:
        raise WebError.from_status(st)
    return ready != UInt8(0)


def sql_sync_observation(
    web_runtime: WebRuntimeHandle,
    tokio_runtime: SharedTokioRuntime,
    sql_client: SqlClient,
) raises WebError -> SqlSyncObservation:
    """Query safe sync statistics via untouched `effect_server_web::database::sync` on `web_runtime`'s regional `RunFrames`.
    """
    var raw = CWebSqlSyncObservation.zeroed()
    var st = ffi_web_sql_sync_observation(
        web_runtime.raw_handle(),
        tokio_runtime.raw_handle(),
        sql_client.client_raw_handle(),
        raw,
    )
    if st != WEB_OK:
        raise WebError.from_status(st)
    return SqlSyncObservation.from_c(raw)


def _on_sql_mem(err: MemoryError) -> SqlError:
    return SqlError.from_memory(err)


def _exact_sql_memory_code(err: SqlError) -> Int:
    if err.memory_code != 0:
        return err.memory_code
    if (
        err.code == SqlError.MemoryNoSlot
        or err.code == SqlError.PreparedRowNoSlot
    ):
        return MemoryError.NoSlot
    if err.code == SqlError.MemoryTooLarge:
        return MemoryError.ValueTooLarge
    if err.code == SqlError.MemoryBudget:
        return MemoryError.BudgetExceeded
    if err.code == SqlError.MemoryClosed:
        return MemoryError.Closed
    if err.code == SqlError.MemoryBusy:
        return MemoryError.Busy
    return MemoryError.CapacityExceeded


def _map_sql_err_to_web(cap: Int, var err: SqlError) -> WebError:
    _ = cap
    if (
        err.code == SqlError.MemoryNoSlot
        or err.code == SqlError.MemoryTooLarge
        or err.code == SqlError.MemoryBudget
        or err.code == SqlError.MemoryClosed
        or err.code == SqlError.MemoryBusy
        or err.code == SqlError.PreparedRowNoSlot
        or err.code == SqlError.PreparedRowCapacity
    ):
        return WebError.memory_code_error(
            _exact_sql_memory_code(err),
            String("SQL readiness probe memory refused"),
        )
    return WebError.sql_failed(
        String("SQL async readiness probe failed (code=")
        + String(err.code)
        + ")"
    )


def _scalar_is_one(cap: Int, var val: Int64) -> Bool:
    _ = cap
    return val == Int64(1)


def sql_readiness_async_effect[
    R: HasMemory & Deinitable
](
    construction: EffectConstruction[WebError, R],
    sql_client: SqlClient,
) -> Effect[Bool, WebError, R]:
    """Non-blocking `Effect[Bool, WebError, R]` executing `SELECT 1` via `effect_sql.SqlClient.scalar_i64`.

    Never blocks a Tokio worker thread; integrates directly with live `/ready` and `/health` probes.
    """
    var sql_c: EffectConstruction[SqlError, R]
    try:
        sql_c = EffectConstruction[SqlError, R](
            construction.memory().try_clone(), _on_sql_mem
        )
    except mem_err:
        return Effect[Bool, WebError, R].construction_refused(
            construction, mem_err^
        )
    var stmt: OneShotStatement
    try:
        stmt = OneShotStatement.static_sql("SELECT 1")
    except sql_err:
        var mem: PreparedMemory
        try:
            mem = construction.memory().try_clone()
        except mem_err:
            return Effect[Bool, WebError, R].construction_refused(
                construction, mem_err^
            )
        return Effect[Bool, WebError, R].fail_once[_on_web_mem_local](
            _map_sql_err_to_web(0, sql_err), mem
        )
    return (
        sql_client.scalar_i64[R](sql_c, stmt^)
        .map_error_with_storage[Int, WebError, _map_sql_err_to_web](
            construction, 0
        )
        .map_with_storage[Int, Bool, _scalar_is_one](construction, 0)
    )


def _on_web_mem_local(err: MemoryError) -> WebError:
    return WebError.memory(err)


struct _SqlReadinessCapture(Movable, UnsafeAuditedCapture):
    var web_runtime: WebRuntimeHandle
    var tokio: SharedTokioRuntime
    var client: SqlClient

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var web_runtime: WebRuntimeHandle,
        var tokio: SharedTokioRuntime,
        var client: SqlClient,
    ):
        self.web_runtime = web_runtime^
        self.tokio = tokio^
        self.client = client^


def _exec_sql_readiness[
    R: HasMemory & Deinitable
](cap: _SqlReadinessCapture, mut env: R) -> Exit[Bool, WebError]:
    _ = env
    try:
        var ok = sql_readiness_probe(cap.web_runtime, cap.tokio, cap.client)
        return Exit[Bool, WebError].success(ok)
    except err:
        return Exit[Bool, WebError].failure(
            FailureReason[WebError].expected(err^)
        )


def sql_readiness_effect[
    R: HasMemory & Deinitable
](
    construction: EffectConstruction[WebError, R],
    web_runtime: WebRuntimeHandle,
    tokio_runtime: SharedTokioRuntime,
    sql_client: SqlClient,
) raises WebError -> Effect[Bool, WebError, R]:
    """Lazy `Effect[Bool, WebError, R]` wrapping synchronous `sql_readiness_probe` for explicit sync callers.

    Prefer `sql_readiness_async_effect` for non-blocking ASGI/Tokio execution.
    """
    try:
        var wrt = web_runtime.try_clone()
        var tk = tokio_runtime.try_clone()
        var cl = sql_client.try_clone()
        return Effect[Bool, WebError, R].leaf_reason_with_storage[
            _SqlReadinessCapture, _exec_sql_readiness[R]
        ](construction, _SqlReadinessCapture(wrt^, tk^, cl^))
    except mem_err:
        raise WebError.memory(mem_err)
