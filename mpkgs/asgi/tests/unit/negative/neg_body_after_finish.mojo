"""Compile-fail test: sending body chunk after HttpPhase.complete must not compile."""

from effect import EffectConstruction, PreparedMemory
from asgi import (
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    HasAsgiRequest,
    HttpPhase,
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
    var h: HttpResponseHandle[HttpPhase.complete, False, True],
    c: EffectConstruction[AsgiError, _Env],
):
    # Invalid: phase is HttpPhase.complete, not HttpPhase.started or HttpPhase.body_streaming.
    _ = h^.send_body[False, AsgiError, _Env](
        c, _id_err, AsgiBytes.from_static("bad")
    )
