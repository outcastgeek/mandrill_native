"""Affine payload publication, prepublication links, and immutable views."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import Outcome
from ..storage import MemoryError, PreparedMemory
from .storage import _PayloadCell, _PayloadOwner


struct PreparedPayloadReservation[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """The sole writer for one reserved generation; publication consumes it."""

    var _owner: _PayloadOwner[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[_PayloadOwner[Self.T]]()

    def __init__(out self, *, var unsafe_owner: _PayloadOwner[Self.T]):
        """Unsafe: transfer the sole unpublished writer for this exact owner."""
        Self.audit_capture()
        self._owner = unsafe_owner^

    @staticmethod
    def from_memory(memory: PreparedMemory) raises MemoryError -> Self:
        """Admit an empty cell directly from selected invocation storage.

        The same affine publication and final-owner retirement protocol applies
        to both this cell and cells retained by a prepared payload pool.
        """
        var cell = (
            memory.reserve[_PayloadCell[Self.T]]()
            .initialize(_PayloadCell[Self.T]())
            .share()
        )
        return Self(unsafe_owner=_PayloadOwner[Self.T](unsafe_slot=cell^))

    def try_link(self) raises MemoryError -> PreparedPayloadLink[Self.T]:
        """Retain this generation before publication without manufacturing T."""
        return PreparedPayloadLink[Self.T](unsafe_owner=self._owner.try_clone())

    def publish(
        deinit self, var value: Self.T
    ) -> Outcome[PreparedPayloadView[Self.T], Tuple[Self, Self.T]]:
        """Publish once; refusal returns the original writer and untouched T."""
        # Only this affine writer can reach the shared-cell mutation boundary.
        var rejected = self._owner._unsafe_publish(value^)
        if rejected:
            return Outcome[
                PreparedPayloadView[Self.T], Tuple[Self, Self.T]
            ].failure((self^, rejected.take()))
        return Outcome[
            PreparedPayloadView[Self.T], Tuple[Self, Self.T]
        ].success(PreparedPayloadView[Self.T](unsafe_owner=self._owner^))


struct PreparedPayloadLink[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Own a generation before its payload exists, without exposing a value."""

    var _owner: _PayloadOwner[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[_PayloadOwner[Self.T]]()

    def __init__(out self, *, var unsafe_owner: _PayloadOwner[Self.T]):
        """Unsafe: transfer one live owner of this exact payload generation."""
        Self.audit_capture()
        self._owner = unsafe_owner^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_owner=self._owner.try_clone())

    def into_view(deinit self) -> Outcome[PreparedPayloadView[Self.T], Self]:
        """Acquire publication or return this unchanged unpublished link."""
        if not self._owner.is_published():
            return Outcome[PreparedPayloadView[Self.T], Self].failure(self^)
        return Outcome[PreparedPayloadView[Self.T], Self].success(
            PreparedPayloadView[Self.T](unsafe_owner=self._owner^)
        )

    def _unsafe_into_view(deinit self) -> PreparedPayloadView[Self.T]:
        """Unsafe: validated prefix proof must establish published generation.

        The proof keeps this exact vector exclusively borrowed and the payload
        owned; consuming its next checked link needs no further retain.
        """
        return PreparedPayloadView[Self.T](unsafe_owner=self._owner^)


struct PreparedPayloadView[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Immutable payload ownership retaining its physical generation."""

    var _owner: _PayloadOwner[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[_PayloadOwner[Self.T]]()

    def __init__(out self, *, var unsafe_owner: _PayloadOwner[Self.T]):
        """Unsafe: transfer one live owner after observing Release publication.
        """
        Self.audit_capture()
        self._owner = unsafe_owner^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_owner=self._owner.try_clone())

    def same_payload(self, other: Self) -> Bool:
        return self._owner.same_cell(other._owner)

    def value(self) -> ref[self] Self.T:
        """Borrow immutably; safe views always retain a published Some value."""
        _ = self._owner.is_published()
        var pointer = Pointer(to=self._owner.cell().value.value())
        # The published view owns this payload throughout the returned borrow.
        return Pointer[Self.T, origin_of(self)](
            unsafe_from_address=Int(pointer)
        )[]

    def _matches_link(self, link: PreparedPayloadLink[Self.T]) -> Bool:
        return self._owner.same_cell(link._owner) and link._owner.is_published()
