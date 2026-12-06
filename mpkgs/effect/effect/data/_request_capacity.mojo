"""Prepared request capacity dimensions and checked derived counts."""
from ..memory.storage import MemoryError


@fieldwise_init
struct PreparedResolverCapacity(Copyable, Movable):
    var pending: Int
    var invocations: Int
    var requests_per_batch: Int
    var key_bytes: Int
    var group_bytes: Int
    var retained_values: Int
    var cleanup_copies: Int
    var cleanup_retained: Int
    var child_cancellation_listeners: Int

    def validate(self) raises MemoryError:
        if (
            self.pending < 0
            or self.invocations < 0
            or self.requests_per_batch < 0
            or self.key_bytes < 0
            or self.group_bytes < 0
            or self.retained_values < 0
            or self.cleanup_copies < 0
            or self.cleanup_retained < 0
            or self.child_cancellation_listeners < 0
        ):
            raise MemoryError(MemoryError.InvalidRange)
        if self.pending > Int.max - self.invocations or (
            self.invocations != 0
            and self.requests_per_batch
            > (Int.max - self.pending) // self.invocations
        ):
            raise MemoryError(MemoryError.ArithmeticOverflow)
