"""Affine initialized bytes from one retained, phase-checked memory region."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from .storage import BufferLease, MemoryError, PreparedMemory, _Gate, _record


struct RegionAllocation(Movable, Sized, UnsafeAuditedCapture):
    """Retain the selected region and its exclusive initialized byte range.

    Empty allocations retain only their region owner. Resizing requests a new
    range from that same region before replacing the original allocation.
    """

    comptime _InteriorOrigin[origin: Origin] = origin._get_owned_interior[
        "bytes"
    ]

    var _memory: PreparedMemory
    var _bytes: Optional[BufferLease]
    var _size: Int
    var _alignment: Int
    var _preparation: Bool
    var _retained: Bool

    @staticmethod
    def audit_capture():
        # SAFETY: checked construction pairs an initialized byte owner with its
        # retained selected region. Neither field carries an application borrow.
        require_owned_capture[PreparedMemory]()
        require_owned_capture[Optional[BufferLease]]()

    def __init__(
        out self,
        memory: PreparedMemory,
        size: Int,
        alignment: Int = 1,
        *,
        preparation: Bool = False,
    ) raises MemoryError:
        """Admit the owner and complete layout before publishing any byte range.
        """
        var retained = memory.try_clone()
        # SAFETY: retained keeps this exact header alive throughout the common
        # storage admission. Zero-sized admission returns no physical byte cell.
        var bytes = PreparedMemory._allocate_region_bytes(
            retained._unsafe_header, size, alignment, preparation
        )
        self._memory = retained^
        self._bytes = bytes^
        self._size = size
        self._alignment = alignment
        self._preparation = preparation
        self._retained = False

    @staticmethod
    def allocate(
        memory: PreparedMemory,
        size: Int,
        alignment: Int = 1,
        *,
        preparation: Bool = False,
    ) raises MemoryError -> Self:
        """Allocate zero-initialized bytes, including a no-cell empty owner."""
        return Self(memory, size, alignment, preparation=preparation)

    def __len__(self) -> Int:
        return self._size

    def size(self) -> Int:
        """Return the initialized byte length."""
        return self._size

    def alignment(self) -> Int:
        """Return the checked minimum alignment of this allocation."""
        return self._alignment

    def _mark_retained(mut self):
        self._retained = True
        if case .some(bytes) = self._bytes:
            var header = bytes._unsafe_lease._unsafe_header
            var index = bytes._unsafe_lease._unsafe_index
            # SAFETY: this exclusive BufferLease retains this exact record.
            # shared marks retained accounting here; no alias or owner is added.
            var gate = _Gate(header)
            var record = _record(header, index)
            if not record[].shared:
                record[].shared = True
                header[].retained += record[].bytes
                header[].retained_cells += record[].span
            _ = gate^

    def retain(deinit self) -> Self:
        """Mark escaped/output bytes retained once, without creating an alias.

        Empty owners have no retained payload; their retained intent follows
        a later successful resize. Destruction returns the existing accounting.
        """
        self._mark_retained()
        return self^

    def get(self, index: Int) raises MemoryError -> UInt8:
        """Read one initialized byte, refusing indices outside this owner."""
        if index < 0 or index >= self._size:
            raise MemoryError(MemoryError.InvalidRange, index, self._size)
        guard case .some(bytes) = self._bytes else:
            raise MemoryError(MemoryError.InvalidLayout)
        return bytes.get(index)

    def set(mut self, index: Int, value: UInt8) raises MemoryError:
        """Write one initialized byte under exclusive allocation ownership."""
        if index < 0 or index >= self._size:
            raise MemoryError(MemoryError.InvalidRange, index, self._size)
        guard case .some(ref bytes) = self._bytes else:
            raise MemoryError(MemoryError.InvalidLayout)
        bytes.set(index, value)

    def fill(mut self, value: UInt8):
        """Fill the initialized range; empty allocations perform no write."""
        if case .some(ref bytes) = self._bytes:
            bytes.fill(value)

    def _unsafe_ptr[
        origin: Origin, //
    ](ref[origin] self) -> Pointer[UInt8, Self._InteriorOrigin[origin]]:
        # SAFETY: nonempty storage is retained by the exclusive BufferLease.
        # Empty storage uses a nonnull aligned sentinel, never dereferenced.
        var raw = Pointer[UInt8, MutUntrackedOrigin](
            unsafe_from_address=self._alignment
        )
        if case .some(bytes) = self._bytes:
            raw = Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=bytes.address()
            )
        # SAFETY: follow PreparedValues' owned-interior origin pattern: views
        # borrow this exact owner, and mutation/resize invalidates those views.
        return Pointer(
            to=raw._get_ref_with_unsafe_interior_origin["bytes", origin]()
        )

    def as_span(ref self) -> Span[UInt8, Self._InteriorOrigin[origin_of(self)]]:
        """Borrow initialized bytes with this allocation's checked origin."""
        # SAFETY: checked construction initializes every byte in this length.
        return Span(unsafe_ptr=self._unsafe_ptr(), length=self._size)

    def mutable_span[
        origin: MutOrigin
    ](ref[origin] self) -> Span[mut=True, UInt8, Self._InteriorOrigin[origin]]:
        """Borrow the initialized range exclusively for mutation."""
        # SAFETY: the exclusive receiver owns this initialized byte range.
        return Span(unsafe_ptr=self._unsafe_ptr(), length=self._size)

    def resize(mut self, size: Int, alignment: Int = 1) raises MemoryError:
        """Preserve prefix/alignment, zero growth, and keep self on refusal.

        The replacement obeys the original phase and same regional admission;
        the previous range stays live until every replacement byte is ready.
        """
        var target_alignment = alignment
        # Keep malformed alignment intact so common storage validation rejects
        # it instead of max() silently repairing an invalid caller request.
        if alignment >= 1 and alignment & (alignment - 1) == 0:
            target_alignment = max(self._alignment, alignment)
        var replacement = Self.allocate(
            self._memory, size, target_alignment, preparation=self._preparation
        )
        for index in range(min(self._size, size)):
            replacement.set(index, self.get(index))
        if self._retained:
            replacement._mark_retained()
        self = replacement^
