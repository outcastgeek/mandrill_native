"""Linear ASGI 3.0 Lifespan startup -> park -> shutdown handler."""

from effect import Effect, EffectConstruction
from asgi import AsgiError, asgi_run_lifespan
from .env import GatewayEnv
from .policy import id_err, on_mem


def _on_gateway_startup(mut env: GatewayEnv):
    _ = env.state_slot()._unsafe_mut_pointer()[].started.fetch_add(1)


def _on_gateway_shutdown(mut env: GatewayEnv):
    _ = env.state_slot()._unsafe_mut_pointer()[].stopped.fetch_add(1)


def handle_lifespan(
    c: EffectConstruction[AsgiError, GatewayEnv],
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    """Receive `lifespan.startup`, commit startup complete, wait for shutdown, and clean up.
    """
    return asgi_run_lifespan[
        AsgiError,
        GatewayEnv,
        id_err,
        on_mem,
        _on_gateway_startup,
        _on_gateway_shutdown,
    ](c)
