from effect.services.telemetry import Logger, Logging
from effect.services.diagnostics import (
    Diagnostics,
    DiagnosticCapacity,
    DiagnosticOverflow,
)
from effect.memory.storage import PreparedMemory


@fieldwise_init
struct Borrowed[origin: ImmOrigin](Logging):
    comptime prepared = False
    var value: Pointer[Int, Self.origin]


def main() raises:
    var storage = PreparedMemory(4, 2048)
    var values = PreparedMemory(2, 4096)
    var diagnostics = Diagnostics(
        .unbounded(), .discard_oldest, storage, values
    )
    var local = 7
    # expected-error: stored capture contains a borrowed reference
    var logger = Logger(
        .info, diagnostics^, Borrowed(Pointer(to=local).as_imm()), storage
    )
    _ = logger^
