"""Default server lifecycle/readiness hooks and Effect adapters for `@mpkgs/mer` (`mer.server.hooks`).

Provides:
- `BoundAddress = AsgiBoundAddress` so consumer `on_ready` callbacks never need to import from `asgi`.
- `noop_on_ready`, `noop_lifespan_hook`, and `noop_configure_extensions`.
- Internal `_use_mer_host` and `_announce_mer_ready` Effect adapters driving `AsgiServer.with_host`
  and `asgi_wait_for_shutdown` at 0% idle CPU.
- Internal `_mer_env_commit_uncommitted_error` committing uncommitted `MerError[E]` responses using
  the exact runtime `max_problem_bytes` resolved into `MerEnv` (zero compile-time magic byte caps).
"""

from effect import (
    Effect,
    EffectConstruction,
    HasCancellation,
    HasMemory,
    PreparedMemory,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    ASGI_SCOPE_HTTP,
    AsgiBoundAddress,
    AsgiExtensions,
    AsgiHost,
    HTTP_UNSTARTED,
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasTokioRuntime,
    HttpResponseHandle,
    asgi_wait_for_shutdown,
)
from ..app import mer_on_memory_error
from ..config import MerEnv
from ..http import MerError, MerResponse, commit_response_to_handle


# ---------------------------------------------------------------------------
# 1. Public `BoundAddress` Alias & Default No-Op Lifecycle / Readiness Hooks
# ---------------------------------------------------------------------------

comptime BoundAddress = AsgiBoundAddress


def noop_on_ready(addr: BoundAddress):
    """Default no-op readiness callback invoked once the ASGI TCP listener has bound.
    """
    _ = addr


def noop_lifespan_hook[R: HasMemory & Deinitable](mut env: R):
    """Default no-op ASGI lifespan startup or shutdown hook."""
    _ = env


def noop_configure_extensions[
    R: HasMemory & Deinitable
](mut exts: AsgiExtensions, mut env: R) raises:
    """Default no-op hook invoked after built-in extension setup and before server start.
    """
    _ = exts
    _ = env


# ---------------------------------------------------------------------------
# 2. Internal `AsgiServer.with_host` Readiness & Shutdown Effect Adapters
# ---------------------------------------------------------------------------


def _announce_mer_ready[
    E: Movable & Deinitable,
    R: HasCancellation
    & HasTokioRuntime
    & HasAsgiHostMemory
    & HasAsgiRequest
    & HasAsgiRequestBinding
    & Deinitable,
    OnReady: def(BoundAddress) thin -> None,
](addr: BoundAddress, var ignored: NoneType, mut env: R) -> Effect[
    NoneType, MerError[E], R
]:
    _ = ignored
    var c: EffectConstruction[MerError[E], R]
    try:
        c = EffectConstruction[MerError[E], R](
            env.asgi_driver_memory().try_clone(), mer_on_memory_error[E]
        )
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    OnReady(addr)
    return asgi_wait_for_shutdown[MerError[E], R](c)


def _use_mer_host[
    E: Movable & Deinitable,
    R: HasCancellation
    & HasTokioRuntime
    & HasAsgiHostMemory
    & HasAsgiRequest
    & HasAsgiRequestBinding
    & Deinitable,
    OnReady: def(BoundAddress) thin -> None,
](
    host: AsgiHost,
    construction: EffectConstruction[MerError[E], R],
) -> Effect[
    NoneType, MerError[E], R
]:
    var mem: PreparedMemory
    try:
        mem = construction.memory().try_clone()
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    return (
        Effect[NoneType, MerError[E], R]
        .succeed[mer_on_memory_error[E]](NoneType(), mem)
        .flat_map_with_storage[
            BoundAddress,
            NoneType,
            _announce_mer_ready[E, R, OnReady],
        ](construction, host.address())
    )


# ---------------------------------------------------------------------------
# 3. Runtime `MerEnv`-Aware Uncommitted Error Policy Handler (Zero Magic Caps)
# ---------------------------------------------------------------------------


struct _MerEnvErrCapture[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var err: MerError[Self.E]

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(out self, var err: MerError[Self.E]):
        self.err = err^

    def take_error(deinit self) -> MerError[Self.E]:
        return self.err^


def _run_mer_env_commit_uncommitted_error[
    E: Movable & Deinitable,
    Ext: UInt32,
    IdCaps: UInt32,
    IdPolicies: UInt32,
    TaskWidth: Int,
    MaxHeaders: Int,
](
    var cap: _MerEnvErrCapture[E],
    var ignored: NoneType,
    mut env: MerEnv[Ext, IdCaps, IdPolicies, TaskWidth],
) -> Effect[NoneType, MerError[E], MerEnv[Ext, IdCaps, IdPolicies, TaskWidth]]:
    comptime EnvType = MerEnv[Ext, IdCaps, IdPolicies, TaskWidth]
    _ = ignored
    var err = cap^.take_error()
    var ctrl: PreparedMemory
    var pay: RegionAllocator
    try:
        ctrl = env.memory().try_clone()
        pay = env.asgi_payload_allocator().try_clone()
    except mem_err:
        _ = err^
        return Effect[NoneType, MerError[E], EnvType].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var maybe_conn = env.asgi_connection()
    if not maybe_conn:
        _ = err^
        return Effect[NoneType, MerError[E], EnvType].succeed[
            mer_on_memory_error[E]
        ](NoneType(), ctrl)
    var conn = maybe_conn.value()
    var scope = conn.scope()
    if scope.kind() != ASGI_SCOPE_HTTP:
        _ = err^
        return Effect[NoneType, MerError[E], EnvType].succeed[
            mer_on_memory_error[E]
        ](NoneType(), ctrl)
    var max_problem_bytes = env.svc().max_problem_bytes
    var http_err = err.to_http_error()
    _ = err^
    var resp: MerResponse
    if max_problem_bytes > 0:
        try:
            resp = MerResponse.from_http_error(
                http_err, pay, max_problem_bytes, as_problem_json=True
            )
        except asgi_err:
            _ = asgi_err
            resp = MerResponse.text(
                String(http_err.title), http_err.status_code
            )
    else:
        resp = MerResponse.text(String(http_err.title), http_err.status_code)
    var handle = HttpResponseHandle[HTTP_UNSTARTED].begin(conn)
    return commit_response_to_handle[E, EnvType, MaxHeaders](
        resp^, handle^, ctrl, pay
    )


def _mer_env_commit_uncommitted_error[
    E: Movable & Deinitable,
    Ext: UInt32,
    IdCaps: UInt32,
    IdPolicies: UInt32,
    TaskWidth: Int,
    MaxHeaders: Int,
](
    var err: MerError[E],
    construction: EffectConstruction[
        MerError[E], MerEnv[Ext, IdCaps, IdPolicies, TaskWidth]
    ],
) -> Effect[NoneType, MerError[E], MerEnv[Ext, IdCaps, IdPolicies, TaskWidth]]:
    """Commit an uncommitted `MerError[E]` using `env.svc().max_problem_bytes` from `MerResolvedPlan`.
    """
    comptime assert MaxHeaders > 0, "MaxHeaders must be > 0"
    comptime EnvType = MerEnv[Ext, IdCaps, IdPolicies, TaskWidth]
    var storage: PreparedMemory
    try:
        storage = construction.memory().try_clone()
    except mem_err:
        _ = err^
        return Effect[NoneType, MerError[E], EnvType].refused(
            mem_err^, mer_on_memory_error[E]
        )
    return (
        Effect[NoneType, MerError[E], EnvType]
        .succeed[mer_on_memory_error[E]](NoneType(), storage)
        .flat_map_once_with_storage[
            _MerEnvErrCapture[E],
            NoneType,
            _run_mer_env_commit_uncommitted_error[
                E, Ext, IdCaps, IdPolicies, TaskWidth, MaxHeaders
            ],
        ](construction, _MerEnvErrCapture[E](err^))
    )
