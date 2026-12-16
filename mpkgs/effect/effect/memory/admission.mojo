"""Checked finite cleanup demand for sources entering a mapped recipe.

The witness owns the original reason; it never copies or truncates cleanup
custody. Rejection transfers the complete unchanged source to its caller.
"""
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
)
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from .storage import MemoryError
from std.utils import Variant


struct TaskAdmissionError[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Keep physical admission facts distinct from an existing task outcome."""

    var _arm: Variant[MemoryError, FailureReason[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self, *, var arm: Variant[MemoryError, FailureReason[Self.E]]
    ):
        self._arm = arm^

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(arm=Variant[MemoryError, FailureReason[Self.E]](error^))

    @staticmethod
    def native(var reason: FailureReason[Self.E]) -> Self:
        return Self(arm=Variant[MemoryError, FailureReason[Self.E]](reason^))

    def into_parts(deinit self) -> Variant[MemoryError, FailureReason[Self.E]]:
        return self._arm^

    def into_reason(deinit self) -> FailureReason[Self.E]:
        if self._arm.isa[FailureReason[Self.E]]():
            return self._arm^.unwrap[FailureReason[Self.E]]()
        var error = self._arm^.unwrap[MemoryError]()
        return FailureReason[Self.E].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


struct BoundedFailureReason[E: Movable & Deinitable, cleanup_bound: Int](
    Movable
):
    """A reason whose complete cleanup count is at most cleanup_bound."""

    var _unsafe_reason: FailureReason[Self.E]

    def __init__(out self, *, var unsafe_reason: FailureReason[Self.E]):
        """Unsafe: the supplied complete reason must satisfy the type's bound.
        """
        self._unsafe_reason = unsafe_reason^

    @staticmethod
    def checked(
        var reason: FailureReason[Self.E],
    ) raises FailureReason[Self.E] -> Self:
        """Check without allocation; rejection preserves every source owner."""
        comptime assert (
            Self.cleanup_bound >= 0
        ), "cleanup bound must be nonnegative"
        if reason.cleanup_count() > Self.cleanup_bound:
            raise reason^
        return Self(unsafe_reason=reason^)

    @staticmethod
    def expected(var error: Self.E) -> Self:
        comptime assert (
            Self.cleanup_bound >= 0
        ), "cleanup bound must be nonnegative"
        return Self(unsafe_reason=FailureReason[Self.E].expected(error^))

    @staticmethod
    def refused(var reason: Refusal) -> Self:
        comptime assert (
            Self.cleanup_bound >= 0
        ), "cleanup bound must be nonnegative"
        return Self(unsafe_reason=FailureReason[Self.E].refused(reason^))

    @staticmethod
    def interrupted() -> Self:
        comptime assert (
            Self.cleanup_bound >= 0
        ), "cleanup bound must be nonnegative"
        return Self(unsafe_reason=FailureReason[Self.E].interrupted())

    @staticmethod
    def defected(var reason: Defect) -> Self:
        comptime assert (
            Self.cleanup_bound >= 0
        ), "cleanup bound must be nonnegative"
        return Self(unsafe_reason=FailureReason[Self.E].defected(reason^))

    @staticmethod
    def provider_failed(reason: ProviderFailure) -> Self:
        comptime assert (
            Self.cleanup_bound >= 0
        ), "cleanup bound must be nonnegative"
        return Self(unsafe_reason=FailureReason[Self.E].provider_failed(reason))

    def into_reason(deinit self) -> FailureReason[Self.E]:
        return self._unsafe_reason^


comptime BoundedExit[
    A: Movable & Deinitable, E: Movable & Deinitable, cleanup_bound: Int
] = Outcome[A, BoundedFailureReason[E, cleanup_bound]]
