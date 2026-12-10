"""Compile-fail test: sending body chunk after HTTP_DONE must not compile."""

from effect import EffectConstruction, MemoryError, PreparedMemory
from asgi import (
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    HTTP_DONE,
    HasAsgiRequest,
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
    var h: HttpResponseHandle[HTTP_DONE, False, True],
    c: EffectConstruction[AsgiError, _Env],
):
    # Invalid: phase is HTTP_DONE, not HTTP_STREAMING.
    _ = h^.send_chunk[AsgiError, _Env](c, _id_err, AsgiBytes.from_static("bad"))
