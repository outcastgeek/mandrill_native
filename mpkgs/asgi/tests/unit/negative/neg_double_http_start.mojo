"""Compile-fail test: double http.response.start must be rejected by linear typestate."""

from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    MemoryError,
    PreparedMemory,
)
from asgi import AsgiConnection, AsgiError, HasAsgiRequest, HttpResponseHandle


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


def should_not_compile(
    conn: AsgiConnection, c: EffectConstruction[AsgiError, _Env]
):
    var h = HttpResponseHandle.begin(conn)
    _ = h^.start[200, False, AsgiError, _Env](c, _id_err)
    # Invalid: `h` was already consumed by `deinit self` above!
    _ = h^.start[200, False, AsgiError, _Env](c, _id_err)
