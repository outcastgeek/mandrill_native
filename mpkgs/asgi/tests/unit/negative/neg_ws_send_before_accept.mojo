"""Compile-fail test: sending WebSocket frame before accept() must not compile."""

from effect import EffectConstruction, PreparedMemory
from asgi import (
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    HasAsgiRequest,
    WS_CONNECTING,
    WsSessionHandle,
)


struct _Env(HasAsgiRequest):
    var mem: PreparedMemory
    var conn: Optional[AsgiConnection]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem

    def asgi_connection(self) -> Optional[AsgiConnection]:
        return self.conn


def _id_err(err: AsgiError) -> AsgiError:
    return err


def should_not_compile(
    var ws: WsSessionHandle[WS_CONNECTING],
    c: EffectConstruction[AsgiError, _Env],
):
    # Invalid: WebSocket phase is WS_CONNECTING, not WS_OPEN.
    _ = ws^.send_text[AsgiError, _Env](c, _id_err, AsgiBytes.from_static("hi"))
