"""ASGI 3.0 lifespan startup and shutdown `Effect` hooks for `MerServer`."""

from std.collections.string import StringSpan
from effect import Effect, EffectConstruction, PreparedMemory
from effect_server_web import MAINT_DRAINING
from mer import MerError
from ..database import migrate_and_seed_cafe_db_effect
from ..env import (
    CafeEnv,
    register_cafe_otel_metrics_on_env,
    seed_cafe_identity_effect,
)
from .errors import CafeError, on_mer_cafe_mem


def _startup_finish(
    var cap: NoneType, var ignored: NoneType, mut env: CafeEnv
) -> Effect[NoneType, MerError[CafeError], CafeEnv]:
    _ = cap
    _ = ignored
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[NoneType, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    try:
        register_cafe_otel_metrics_on_env(env)
    except otel_err:
        return Effect[NoneType, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](
            MerError[CafeError].config(
                String("Failed to register Cafe OTel metrics: ")
                + String(otel_err)
            ),
            mem,
        )
    try:
        env.prom_host().set_gauge(
            StringSpan("cafe_memory_budget_mb"),
            StringSpan("Configured Full-Stack Cafe root memory budget in MiB"),
            Float64(env.app_state().stats.memory_mb),
        )
    except prom_err:
        return Effect[NoneType, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].from_web(prom_err), mem)
    env.app_state().stats.inc_started()
    return Effect[NoneType, MerError[CafeError], CafeEnv].succeed[
        on_mer_cafe_mem
    ](NoneType(), mem)


def _startup_after_db(
    var cap: NoneType, var ignored: NoneType, mut env: CafeEnv
) -> Effect[NoneType, MerError[CafeError], CafeEnv]:
    _ = cap
    _ = ignored
    var mer_c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        mer_c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except mem_err:
        return Effect[NoneType, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    return seed_cafe_identity_effect[CafeError](env).flat_map_once_with_storage[
        NoneType, NoneType, _startup_finish
    ](mer_c, NoneType())


def cafe_startup_effect(
    mut env: CafeEnv,
) -> Effect[NoneType, MerError[CafeError], CafeEnv]:
    """Run SQL migrations/seed, identity role/operator seed, OTel metrics, and Prometheus budget gauge.
    """
    var mer_c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        mer_c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except mem_err:
        return Effect[NoneType, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    return migrate_and_seed_cafe_db_effect[CafeError, CafeEnv](
        env
    ).flat_map_once_with_storage[NoneType, NoneType, _startup_after_db](
        mer_c, NoneType()
    )


def cafe_shutdown_effect(
    mut env: CafeEnv,
) -> Effect[NoneType, MerError[CafeError], CafeEnv]:
    """Drain maintenance/admission gates, record stopped counter, and print `CAFE_DRAINED` summary.
    """
    try:
        env.app_state().maintenance.set_mode(MAINT_DRAINING)
    except web_err:
        _ = web_err^
    env.app_state().ws_admission.close()
    env.app_state().stream_admission.close()
    env.app_state().stats.inc_stopped()
    var snap = env.app_state().stats.snapshot()
    print(
        "CAFE_DRAINED started="
        + String(snap.started)
        + " stopped="
        + String(snap.stopped)
        + " requests="
        + String(snap.requests_served)
        + " menu_cache_hits="
        + String(snap.menu_cache_hits)
        + " orders_collected="
        + String(snap.pickup_orders_collected)
        + " ws_messages="
        + String(snap.ws_messages_handled),
        flush=True,
    )
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[NoneType, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    return Effect[NoneType, MerError[CafeError], CafeEnv].succeed[
        on_mer_cafe_mem
    ](NoneType(), mem)
