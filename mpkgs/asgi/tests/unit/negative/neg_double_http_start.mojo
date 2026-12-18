"""Compile-fail test: double http.response.start must be rejected by linear typestate."""

from effect import Effect, EffectConstruction, MemoryError, PreparedMemory
from asgi import (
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


def _on_mem(err: MemoryError) -> AsgiError:
    return AsgiError.from_memory(err)


def _id_err(err: AsgiError) -> AsgiError:
    return err


def _after_start(
    var cap: Int,
    var started: HttpResponseHandle[HttpPhase.started, False, True],
    mut env: _Env,
) -> Effect[NoneType, AsgiError, _Env]:
    started^.abort()
    try:
        return Effect[NoneType, AsgiError, _Env].succeed[_on_mem](
            NoneType(), env.memory().try_clone()
        )
    except err:
        return Effect[NoneType, AsgiError, _Env].refused(err^, _on_mem)


def should_not_compile(
    conn: AsgiConnection, c: EffectConstruction[AsgiError, _Env]
):
    var h = HttpResponseHandle.begin(conn)
    _ = h^.start[200, False, Int, NoneType, AsgiError, _Env, _after_start](
        c, _id_err, 0
    )
    # Invalid: `h` was already consumed by `deinit self` above!
    _ = h^.start[200, False, Int, NoneType, AsgiError, _Env, _after_start](
        c, _id_err, 0
    )
