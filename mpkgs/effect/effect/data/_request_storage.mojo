"""R-backed reusable value, error, result, scratch and cleanup destinations."""
from std.sys import size_of, align_of
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import RuntimeErrorMapTarget, CleanupRecord
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    Partition,
    MemoryError,
    BufferLease,
    _validate_alignment,
)
from ..memory.cleanup import PreparedCleanupPool
from ._request_roles import RequestResolverError


struct _ValueTag:
    pass


struct _ErrorTag:
    pass


struct _ResultTag:
    pass


struct _ScratchTag:
    pass


def _add(left: Int, right: Int) raises MemoryError -> Int:
    if left < 0 or right < 0 or left > Int.max - right:
        raise MemoryError(MemoryError.ArithmeticOverflow)
    return left + right


def _mul(left: Int, right: Int) raises MemoryError -> Int:
    if left < 0 or right < 0 or (left != 0 and right > Int.max // left):
        raise MemoryError(MemoryError.ArithmeticOverflow)
    return left * right


def _partition_charge(
    total: Int,
    count: Int,
    width: Int,
    alignment: Int = CACHE_LINE_ALIGNMENT,
) raises MemoryError -> Int:
    # Each child begins at the plan's selected alignment; include worst-case
    # inter-partition padding in the advertised sufficient physical budget.
    return _add(
        _add(total, alignment - 1),
        PreparedMemory.storage_bytes(count, width, alignment),
    )


struct _PreparedPools[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var values: PreparedMemory
    var errors: PreparedMemory
    var results: PreparedMemory
    var scratch: PreparedMemory
    var cleanup: PreparedCleanupPool[RequestResolverError[Self.E]]
    var retained: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def cleanup_alignment() -> Int:
        return max(
            CACHE_LINE_ALIGNMENT,
            max(
                align_of[CleanupRecord[RequestResolverError[Self.E]]](),
                max(
                    align_of[BufferLease](),
                    PreparedCleanupPool[RequestResolverError[Self.E]]
                    .frame_layout()
                    .alignment(),
                ),
            ),
        )

    @staticmethod
    def cleanup_bytes(retained: Int) raises MemoryError -> Int:
        return PreparedCleanupPool[RequestResolverError[Self.E]].outcome_bytes(
            retained, Self.cleanup_alignment()
        )

    @staticmethod
    def storage_bytes(
        values: Int,
        copies: Int,
        retained: Int,
        invocations: Int,
        result_bytes: Int,
        scratch_bytes: Int,
        result_alignment: Int = CACHE_LINE_ALIGNMENT,
        scratch_alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Int:
        _validate_alignment(result_alignment, 1)
        _validate_alignment(scratch_alignment, 1)
        var alignment = max(
            max(
                Self.cleanup_alignment(),
                max(align_of[Self.A](), align_of[Self.E]()),
            ),
            max(result_alignment, scratch_alignment),
        )
        var total = PreparedMemory.storage_bytes(0, 0, alignment)
        total = _partition_charge(
            total,
            values,
            max(1, size_of[Self.A]()),
            max(CACHE_LINE_ALIGNMENT, align_of[Self.A]()),
        )
        total = _partition_charge(
            total,
            _mul(values, _add(retained, 2)),
            max(1, size_of[Self.E]()),
            max(CACHE_LINE_ALIGNMENT, align_of[Self.E]()),
        )
        total = _partition_charge(
            total,
            invocations,
            max(1, result_bytes),
            max(CACHE_LINE_ALIGNMENT, result_alignment),
        )
        total = _partition_charge(
            total,
            _mul(invocations, 8),
            max(1, scratch_bytes),
            max(CACHE_LINE_ALIGNMENT, scratch_alignment),
        )
        # The canonical cleanup pool partitions its byte and owner domains.
        # Preserve the same two worst-case alignment charges as the plan.
        return _add(
            total,
            _add(
                2 * (Self.cleanup_alignment() - 1),
                PreparedCleanupPool[RequestResolverError[Self.E]].storage_bytes(
                    copies, retained, Self.cleanup_alignment()
                ),
            ),
        )

    def __init__(
        out self,
        memory: PreparedMemory,
        values: Int,
        copies: Int,
        retained: Int,
        invocations: Int,
        result_bytes: Int,
        scratch_bytes: Int,
        result_alignment: Int = CACHE_LINE_ALIGNMENT,
        scratch_alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError:
        Self.audit_capture()
        var total = Self.storage_bytes(
            values,
            copies,
            retained,
            invocations,
            result_bytes,
            scratch_bytes,
            result_alignment,
            scratch_alignment,
        )
        var plan = MemoryPlan(
            total,
            backing=memory,
            alignment=max(
                max(
                    Self.cleanup_alignment(),
                    max(align_of[Self.A](), align_of[Self.E]()),
                ),
                max(result_alignment, scratch_alignment),
            ),
        )
        var value_region = plan.partition(
            Partition[_ValueTag](
                values,
                max(1, size_of[Self.A]()),
                max(CACHE_LINE_ALIGNMENT, align_of[Self.A]()),
            )
        )
        var error_region = plan.partition(
            Partition[_ErrorTag](
                _mul(values, _add(retained, 2)),
                max(1, size_of[Self.E]()),
                max(CACHE_LINE_ALIGNMENT, align_of[Self.E]()),
            )
        )
        var result_region = plan.partition(
            Partition[_ResultTag](
                invocations,
                max(1, result_bytes),
                max(CACHE_LINE_ALIGNMENT, result_alignment),
            )
        )
        var scratch_region = plan.partition(
            Partition[_ScratchTag](
                _mul(invocations, 8),
                max(1, scratch_bytes),
                max(CACHE_LINE_ALIGNMENT, scratch_alignment),
            )
        )
        self.values = value_region^._seal_backing()
        self.errors = error_region^._seal_backing()
        self.results = result_region^._seal_backing()
        self.scratch = scratch_region^._seal_backing()
        self.cleanup = PreparedCleanupPool[
            RequestResolverError[Self.E]
        ].prepare(plan, copies, retained, Self.cleanup_alignment())
        self.retained = retained

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_values=self.values.try_clone(),
            unsafe_errors=self.errors.try_clone(),
            unsafe_results=self.results.try_clone(),
            unsafe_scratch=self.scratch.try_clone(),
            unsafe_cleanup=self.cleanup.try_clone(),
            retained=self.retained,
        )

    def __init__(
        out self,
        *,
        var unsafe_values: PreparedMemory,
        var unsafe_errors: PreparedMemory,
        var unsafe_results: PreparedMemory,
        var unsafe_scratch: PreparedMemory,
        var unsafe_cleanup: PreparedCleanupPool[RequestResolverError[Self.E]],
        retained: Int,
    ):
        self.values = unsafe_values^
        self.errors = unsafe_errors^
        self.results = unsafe_results^
        self.scratch = unsafe_scratch^
        self.cleanup = unsafe_cleanup^
        self.retained = retained

    def target(
        self, control: PreparedMemory
    ) raises MemoryError -> RuntimeErrorMapTarget[RequestResolverError[Self.E]]:
        return self.cleanup.target(control)
