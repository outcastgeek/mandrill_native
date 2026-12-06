"""Typed work retained through the selected MAX completion boundary."""
from max.gpu.host import DeviceContext
from ...core.outcome import Outcome


trait GPUWork(Deinitable, Movable):
    """Caller-owned typed GPU work retained through stream settlement.

    enqueue may allocate through the selected stock context and submit arbitrary
    typed kernels/transfers. It must retain every buffer and transfer source in
    self. finish runs only after a successful stream wait and transfers its result,
    returning its typed A/E. device_bytes passed to submit must cover all buffers
    this work allocates; kernel bounds and this declaration are caller contracts.
    """

    comptime A: Movable & Deinitable
    comptime E: Movable & Deinitable

    def enqueue(mut self, context: DeviceContext[]) raises:
        ...

    def finish(mut self) -> Outcome[Self.A, Self.E]:
        ...
