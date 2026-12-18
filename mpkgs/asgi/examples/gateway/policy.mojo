"""Expected-error (422) & defect (500) AsgiPolicy configuration for the gateway."""

from effect import Effect, EffectConstruction, Exit, MemoryError
from asgi import AsgiError, AsgiPolicy, HostPolicy, HttpPhase, HttpResponseHandle
from .env import GatewayEnv


def on_mem(err: MemoryError) -> AsgiError:
    return AsgiError.from_memory(err)


def id_err(err: AsgiError) -> AsgiError:
    return err


def drop_http_done(
    cap: Int, var done: HttpResponseHandle[HttpPhase.complete, False, True]
) -> NoneType:
    return None


def _record_on_error(
    cap: Int, mut env: GatewayEnv
) -> Exit[NoneType, AsgiError]:
    _ = env.state_slot()._unsafe_mut_pointer()[].on_error_hits.fetch_add(1)
    return Exit[NoneType, AsgiError].success(None)


def _send_422(
    cap: Int, var ignored: NoneType, mut env: GatewayEnv
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    try:
        var c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), on_mem
        )
        guard case .some(conn) = env.asgi_connection() else:
            return Effect[NoneType, AsgiError, GatewayEnv].succeed[on_mem](
                NoneType(), c.memory()
            )
        return (
            HttpResponseHandle.begin(conn)
            .complete_static[422, "text/plain", AsgiError, GatewayEnv](
                c, id_err, "expected domain error"
            )
            .map_with_storage[Int, NoneType, drop_http_done](c, 0)
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, on_mem)


def policy_on_error(
    var err: AsgiError, c: EffectConstruction[AsgiError, GatewayEnv]
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    return (
        Effect[NoneType, AsgiError, GatewayEnv]
        .leaf_reason_with_storage[Int, _record_on_error](c, 0)
        .flat_map_with_storage[Int, NoneType, _send_422](c, 0)
    )


def build_gateway_policy() -> AsgiPolicy[AsgiError, GatewayEnv]:
    return AsgiPolicy[AsgiError, GatewayEnv](
        HostPolicy(UInt32(3000), True, True),
        id_err,
        policy_on_error,
        None,
    )
