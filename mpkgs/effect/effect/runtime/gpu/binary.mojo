"""Cold, typed GPU buffer operations on the environment's MAX context.

Device allocations use MAX, while recipe, invocation and delivered host values
use PreparedMemory. The device-byte limit is an admission budget, not a claim
that MAX's allocator or kernel compiler uses prepared host storage.
"""
from layout import TileTensor, ImmTileTensor, MutTileTensor, row_major
from max.gpu.host import DeviceContext, DeviceBuffer
from std.math import ceildiv
from std.sys import size_of
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect
from ...core.outcome import Outcome
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot, SlotLease


from .provider import GPUError, HasGPU
from .work import GPUWork
from .operation import submit


@fieldwise_init
struct BinaryInputs[dtype: DType, count: Int](Movable):
    """Owning prepared host inputs; captures are retained across every run."""

    var left: SharedSlot[Array[Scalar[Self.dtype], Self.count]]
    var right: SharedSlot[Array[Scalar[Self.dtype], Self.count]]


comptime DEFAULT_BINARY_BLOCK_DIM: Int = 64


struct _BinaryWork[
    dtype: DType,
    count: Int,
    kernel: def(
        ImmTileTensor[dtype, type_of(row_major[count]()), ImmUnsafeUntrackedOrigin],
        ImmTileTensor[dtype, type_of(row_major[count]()), ImmUnsafeUntrackedOrigin],
        MutTileTensor[dtype, type_of(row_major[count]()), MutUnsafeUntrackedOrigin],
        Int32,
    ) thin -> None,
    block_dim: Int = DEFAULT_BINARY_BLOCK_DIM,
](GPUWork, UnsafeAuditedCapture):
    comptime A = SlotLease[Array[Scalar[Self.dtype], Self.count]]
    comptime E = GPUError
    var _inputs: BinaryInputs[Self.dtype, Self.count]
    var _output: Optional[Self.A]
    var _left: Optional[DeviceBuffer[Self.dtype]]
    var _right: Optional[DeviceBuffer[Self.dtype]]
    var _result: Optional[DeviceBuffer[Self.dtype]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the three stock MAX buffers retain owning upstream handles.
        # Both application inputs and the output are recursively checked owners.
        require_owned_capture[BinaryInputs[Self.dtype, Self.count]]()
        require_owned_capture[Self.A]()

    def __init__(
        out self,
        var inputs: BinaryInputs[Self.dtype, Self.count],
        var output: Self.A,
    ):
        self._inputs = inputs^
        self._output = output^
        self._left = None
        self._right = None
        self._result = None

    def enqueue(mut self, context: DeviceContext[]) raises:
        self._left = context.enqueue_create_buffer[Self.dtype](Self.count)
        self._right = context.enqueue_create_buffer[Self.dtype](Self.count)
        self._result = context.enqueue_create_buffer[Self.dtype](Self.count)
        context.enqueue_copy(
            self._left.value(), Span(self._inputs.left.value())
        )
        context.enqueue_copy(
            self._right.value(), Span(self._inputs.right.value())
        )
        comptime assert Self.block_dim > 0, "GPU block_dim must be positive"
        context.enqueue_function[Self.kernel](
            TileTensor(self._left.value(), row_major[Self.count]()).as_imm(),
            TileTensor(self._right.value(), row_major[Self.count]()).as_imm(),
            TileTensor(self._result.value(), row_major[Self.count]()),
            Int32(Self.count),
            grid_dim=ceildiv(Self.count, Self.block_dim),
            block_dim=Self.block_dim,
        )
        # SAFETY: output is exactly count initialized scalars. The generic
        # operation retains this lease until its accepted job receipt is terminal.
        context.enqueue_copy(
            Span(self._output.value().value()).unsafe_ptr(),
            self._result.value(),
        )

    def finish(mut self) -> Outcome[Self.A, Self.E]:
        return Outcome[Self.A, Self.E].success(self._output.take())


def _binary_factory[
    dtype: DType,
    count: Int,
    R: HasGPU,
    kernel: def(
        ImmTileTensor[dtype, type_of(row_major[count]()), ImmUnsafeUntrackedOrigin],
        ImmTileTensor[dtype, type_of(row_major[count]()), ImmUnsafeUntrackedOrigin],
        MutTileTensor[dtype, type_of(row_major[count]()), MutUnsafeUntrackedOrigin],
        Int32,
    ) thin -> None,
    block_dim: Int = DEFAULT_BINARY_BLOCK_DIM,
](inputs: BinaryInputs[dtype, count], mut env: R) raises MemoryError -> Outcome[
    _BinaryWork[dtype, count, kernel, block_dim], GPUError
]:
    var output = (
        env.gpu_memory()
        .reserve[Array[Scalar[dtype], count]]()
        .initialize(Array[Scalar[dtype], count](fill=0))
    )
    return Outcome[
        _BinaryWork[dtype, count, kernel, block_dim], GPUError
    ].success(
        _BinaryWork[dtype, count, kernel, block_dim](
            BinaryInputs(inputs.left.try_clone(), inputs.right.try_clone()),
            output^,
        )
    )


def _same_error(error: GPUError) -> GPUError:
    return error.copy()


def submit_binary[
    dtype: DType,
    count: Int,
    R: HasGPU,
    kernel: def(
        ImmTileTensor[dtype, type_of(row_major[count]()), ImmUnsafeUntrackedOrigin],
        ImmTileTensor[dtype, type_of(row_major[count]()), ImmUnsafeUntrackedOrigin],
        MutTileTensor[dtype, type_of(row_major[count]()), MutUnsafeUntrackedOrigin],
        Int32,
    ) thin -> None,
    on_memory: def(MemoryError) thin -> GPUError,
    block_dim: Int = DEFAULT_BINARY_BLOCK_DIM,
](
    var inputs: BinaryInputs[dtype, count], mut construction: PreparedMemory
) -> Effect[SlotLease[Array[Scalar[dtype], count]], GPUError, R]:
    """Specialize a portable binary kernel through the generic submit adapter.

    Three count-element device buffers are budgeted before MAX allocation. The
    output host lease is physically admitted through R before any GPU submission.
    The kernel must obey its typed buffer bounds, like any native Mojo kernel.
    """
    comptime assert block_dim > 0, "GPU block_dim must be positive"
    comptime assert count > 0 and count <= Int(
        Int32.max
    ), "GPU buffer length must fit positive Int32"
    comptime assert count <= Int.max // (
        3 * size_of[Scalar[dtype]]()
    ), "GPU byte demand overflow"
    return submit[
        BinaryInputs[dtype, count],
        _BinaryWork[dtype, count, kernel, block_dim],
        R,
        _binary_factory[dtype, count, R, kernel, block_dim],
        _same_error,
        on_memory,
    ](inputs^, 3 * count * size_of[Scalar[dtype]](), construction)
