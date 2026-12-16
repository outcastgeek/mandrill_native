"""Private payload publication and final-owner retirement over persistent slots."""
from std.atomic import Atomic, Ordering
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ..storage import MemoryError, SharedSlot, _record


struct _PayloadCell[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """One affine publisher initializes T before releasing immutable readers."""

    var ready: Atomic[Int64]
    var value: Optional[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Atomic[Int64]]()
        require_owned_capture[Optional[Self.T]]()

    def __init__(out self):
        require_owned_capture[Self.T]()
        self.ready = Atomic[Int64](0)
        self.value = None

    def is_published(self) -> Bool:
        """Acquire the sole writer's completed payload initialization."""
        return self.ready.load[ordering=Ordering.acquire]() != 0

    def publish(mut self, var value: Self.T) -> Optional[Self.T]:
        """Publish under exclusive cell access; return an already-ready input.

        Shared owners must use the explicitly unsafe publication-authority
        helper; they cannot obtain a mutable cell through the owner interface.
        """
        if self.is_published():
            return value^
        self.value = value^
        self.ready.store[ordering=Ordering.release](1)
        return None

    def set(mut self, var value: Self.T) -> Optional[Self.T]:
        return self.publish(value^)

    def take(mut self) -> Optional[Self.T]:
        """Clear publication before moving T under truly exclusive cell custody.
        """
        self.ready.store[ordering=Ordering.release](0)
        var value = self.value^
        self.value = None
        return value^

    def clear(mut self):
        """Destroy a payload only while the caller retains exclusive cell custody.
        """
        var value = self.take()
        _ = value^

    def __deinit__(deinit self):
        self.clear()


struct _PayloadOwner[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Count a cell owner and retire T before its final physical slot returns.
    """

    var _slot: Optional[SharedSlot[_PayloadCell[Self.T]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Optional[SharedSlot[_PayloadCell[Self.T]]]]()

    def __init__(
        out self, *, var unsafe_slot: SharedSlot[_PayloadCell[Self.T]]
    ):
        """Unsafe: transfer a live cell owner with its publication-role invariant.

        The slot comes from the checked pool, an empty selected-memory cell,
        or an existing payload owner. Only the affine reservation may authorize
        publication of an empty cell.
        """
        require_owned_capture[Self.T]()
        self._slot = unsafe_slot^

    def try_clone(self) raises MemoryError -> Self:
        """Retain this exact cell generation before any publication or transfer.
        """
        return Self(unsafe_slot=self._slot.value().try_clone())

    def cell(self) -> ref[self] _PayloadCell[Self.T]:
        """Borrow immutable cell state while this logical owner remains live."""
        # SAFETY: this live owner retains the exact slot for its whole borrow.
        # Retie the nested Optional field's narrower origin to this owner;
        # origin_of(self) is immutable, so no shared mutation is exposed.
        var pointer = Pointer(to=self._slot.value().value())
        return Pointer[_PayloadCell[Self.T], origin_of(self)](
            unsafe_from_address=Int(pointer)
        )[]

    def is_published(self) -> Bool:
        return self.cell().is_published()

    def _unsafe_publish(self, var value: Self.T) -> Optional[Self.T]:
        """Unsafe: caller holds the sole affine writer for this cell generation.

        Links expose no T before publication. The checked reservation retains
        its original owner through this one shared-mutation boundary.
        """
        # SAFETY: the caller's publication authority excludes competing writers;
        # this owner retains the cell until its release publication completes.
        return self._slot.value()._unsafe_mut_pointer()[].publish(value^)

    def generation(self) -> Int:
        ref slot = self._slot.value()
        # SAFETY: a live strong owner prevents physical return and generation
        # reuse, so this generation is immutable throughout the borrow.
        return _record(slot._unsafe_header, slot._unsafe_index)[].generation

    def same_cell(self, other: Self) -> Bool:
        ref left = self._slot.value()
        ref right = other._slot.value()
        return (
            left._unsafe_header == right._unsafe_header
            and left._unsafe_index == right._unsafe_index
            and self.generation() == other.generation()
        )

    def __deinit__(deinit self):
        if self._slot:
            var slot = self._slot.take()
            # into_last releases its metadata gate before returning exclusive
            # custody. No persistent pool owner may keep the published T alive.
            var last = slot^.into_last()
            if case .some(var lease) = last^:
                var payload = lease.value().take()
                # User destruction can reenter the pool. The held lease prevents
                # this cell from being checked out until destruction finishes.
                _ = payload^
                _ = lease^
