"""Linear ASGI 3.0 Lifespan startup -> park -> shutdown handler."""

from effect import Effect, EffectConstruction
from asgi import (
    AsgiError,
    AsgiEvent,
    LIFESPAN_DONE,
    LIFESPAN_RUNNING,
    LifespanHandle,
    asgi_receive,
)
from .env import GatewayEnv
from .policy import id_err, on_mem


def _drop_lifespan_done(
    cap: Int, var done: LifespanHandle[LIFESPAN_DONE]
) -> NoneType:
    return None


def _lifespan_take_and_finish(
    cap: Optional[LifespanHandle[LIFESPAN_RUNNING]],
    var ev: AsgiEvent,
    mut env: GatewayEnv,
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    var c: EffectConstruction[AsgiError, GatewayEnv]
    try:
        c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), on_mem
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, on_mem)
    var mut_cap = Pointer[
        Optional[LifespanHandle[LIFESPAN_RUNNING]], MutUntrackedOrigin
    ](unsafe_from_address=Int(Pointer(to=cap)))
    if mut_cap[] and ev.is_lifespan_shutdown():
        _ = env.state_slot()._unsafe_mut_pointer()[].stopped.fetch_add(1)
        var handle = mut_cap[].take()
        return handle^.shutdown_complete[AsgiError, GatewayEnv](
            c, id_err
        ).map_with_storage[Int, NoneType, _drop_lifespan_done](c, 0)
    return Effect[NoneType, AsgiError, GatewayEnv].succeed[on_mem](
        NoneType(), c.memory()
    )


def _lifespan_wait_shutdown(
    cap: Int,
    var running: LifespanHandle[LIFESPAN_RUNNING],
    mut env: GatewayEnv,
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    try:
        var c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), on_mem
        )
        return asgi_receive[AsgiError, GatewayEnv](
            c, id_err
        ).flat_map_with_storage[
            Optional[LifespanHandle[LIFESPAN_RUNNING]],
            NoneType,
            _lifespan_take_and_finish,
        ](
            c, Optional(running^)
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, on_mem)


def _lifespan_on_startup(
    cap: Int, var ev: AsgiEvent, mut env: GatewayEnv
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    var c: EffectConstruction[AsgiError, GatewayEnv]
    try:
        c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), on_mem
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, on_mem)
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[NoneType, AsgiError, GatewayEnv].succeed[on_mem](
            NoneType(), c.memory()
        )
    if ev.is_lifespan_startup():
        _ = env.state_slot()._unsafe_mut_pointer()[].started.fetch_add(1)
        return (
            LifespanHandle.begin(conn)
            .startup_complete[AsgiError, GatewayEnv](c, id_err)
            .flat_map_with_storage[Int, NoneType, _lifespan_wait_shutdown](c, 0)
        )
    return Effect[NoneType, AsgiError, GatewayEnv].succeed[on_mem](
        NoneType(), c.memory()
    )


def handle_lifespan(
    c: EffectConstruction[AsgiError, GatewayEnv],
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    """Receive `lifespan.startup`, commit startup complete, wait for shutdown, and clean up.
    """
    return asgi_receive[AsgiError, GatewayEnv](c, id_err).flat_map_with_storage[
        Int, NoneType, _lifespan_on_startup
    ](c, 0)
