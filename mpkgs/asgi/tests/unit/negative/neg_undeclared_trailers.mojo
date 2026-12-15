"""Compile-fail test: sending trailers when has_trailers=False must not compile."""

from effect import EffectConstruction, PreparedMemory
from asgi import (
    AsgiConnection,
    AsgiError,
    HTTP_AWAIT_TRAILERS,
    HasAsgiRequest,
    HeaderBuf,
    HttpResponseHandle,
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
    var h: HttpResponseHandle[HTTP_AWAIT_TRAILERS, False, True],
    c: EffectConstruction[AsgiError, _Env],
):
    # Invalid: has_trailers is False.
    _ = h^.send_trailers[AsgiError, _Env, 1](c, _id_err, HeaderBuf[1]())
