"""Compile-fail test: sending WebSocket frame before accept() must not compile."""

from effect import Effect, EffectConstruction, MemoryError, PreparedMemory
from asgi import (
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    HasAsgiRequest,
    WebSocketHandle,
    WsPhase,
)


struct _Env(HasAsgiRequest):
    var mem: PreparedMemory
    var conn: Optional[AsgiConnection]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem

    def asgi_connection(self) -> Optional[AsgiConnection]:
        return self.conn


def _on_mem(err: MemoryError) -> AsgiError:
    return AsgiError.from_memory(err)


def _id_err(err: AsgiError) -> AsgiError:
    return err


def _after_ws(
    var cap: Int,
    var open_ws: WebSocketHandle[WsPhase.open],
    mut env: _Env,
) -> Effect[NoneType, AsgiError, _Env]:
    open_ws^.abort()
    try:
        return Effect[NoneType, AsgiError, _Env].succeed[_on_mem](
            NoneType(), env.memory().try_clone()
        )
    except err:
        return Effect[NoneType, AsgiError, _Env].refused(err^, _on_mem)


def should_not_compile(
    var ws: WebSocketHandle[WsPhase.connecting],
    c: EffectConstruction[AsgiError, _Env],
):
    # Invalid: WebSocket phase is WsPhase.connecting, not WsPhase.open.
    _ = ws^.send_text[Int, NoneType, AsgiError, _Env, _after_ws](
        c, _id_err, AsgiBytes.from_static("hi"), 0
    )
