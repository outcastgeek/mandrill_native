"""Allocation authority for an executable's default allocator callbacks."""

from std.atomic import Atomic, Ordering
from std.memory import forget_deinit, unsafe_memcpy
from .program_usage import ProgramAllocatorUsage, _ProgramCounters

from .program_root import prepare_process_root
from .storage import (
    MemoryError,
    PreparedMemory,
    SharedSlot,
    _BytePointer,
    _Gate,
    _HeaderPointer,
    _PROGRAM_ALLOCATION,
    _PROGRAM_RESIZING,
    _allocation_root,
    _data,
    _finish_return_locked,
    _lock,
    _record,
    _release,
    _retain,
    _unlock,
)


def _check_region(memory: PreparedMemory) raises MemoryError:
    var usage = memory.usage()
    if usage.closed:
        raise MemoryError(MemoryError.Closed)
    if not usage.sealed:
        raise MemoryError(MemoryError.Sealed)
    if (
        not memory._unsafe_header[].bounded
        or memory._unsafe_header[].persistent
    ):
        raise MemoryError(MemoryError.InvalidLayout)


@inline(.always)
def _contains(header: _HeaderPointer, pointer: _BytePointer) -> Bool:
    var start = UInt(Int(header)) + UInt(header[].start)
    var address = UInt(Int(pointer))
    var span_bytes: UInt
    var shift = header[].stride_shift
    if shift != 0:
        span_bytes = UInt(header[].capacity) << UInt(shift)
    else:
        span_bytes = UInt(header[].capacity) * UInt(header[].stride)
    return address >= start and (address - start) < span_bytes


struct ProgramAllocator(Movable):
    """Retain the sealed region selected for an executable's raw allocations.

    Share this authority through a stable owner for callback use. Install it at
    the executable boundary and retain it until all matching frees finish.
    All payload and bookkeeping reservations use the selected region.
    """

    var _unsafe_memory: PreparedMemory
    var _unsafe_activation: Optional[SharedSlot[Atomic[Int64]]]
    var _process_bound: Bool
    var _counters: _ProgramCounters

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        _check_region(memory)
        self._unsafe_memory = memory.try_clone()
        self._unsafe_activation = None
        self._process_bound = False
        self._counters = _ProgramCounters()

    def __init__(
        out self,
        *,
        var unsafe_bootstrap: PreparedMemory,
        var unsafe_activation: SharedSlot[Atomic[Int64]],
    ):
        """Unsafe: transfer sole publication authority with an empty state."""
        self._unsafe_memory = unsafe_bootstrap^
        self._unsafe_activation = unsafe_activation^
        self._process_bound = False
        self._counters = _ProgramCounters()

    @staticmethod
    def with_bootstrap(
        bootstrap: PreparedMemory, control: PreparedMemory
    ) raises MemoryError -> Self:
        """Use a bounded bootstrap until the executable publishes its R region.
        """
        _check_region(bootstrap)
        _check_region(control)
        var owner = bootstrap.try_clone()
        var slot = control.reserve[Atomic[Int64]]()
        var activation = slot^.initialize(Atomic(Int64(0))).share()
        return Self(unsafe_bootstrap=owner^, unsafe_activation=activation^)

    @staticmethod
    def with_process_root(
        total_bytes: Int, slot_bytes: Int = 256, alignment: Int = 4096
    ) raises MemoryError -> Self:
        """Prepare one bounded root before constructing the application's R.

        The total includes this adapter and the root's control, records and
        aligned cells. Preparation is eager at the executable boundary. It
        neither installs runtime callbacks nor selects a global allocator.
        """
        var root = prepare_process_root[Self](
            total_bytes, slot_bytes, alignment
        )
        return Self(root)

    def activate(self, memory: PreparedMemory) raises MemoryError:
        """Retain and publish one sealed region without allocating from it."""
        guard case .some(ref activation) = self._unsafe_activation else:
            raise MemoryError(MemoryError.Busy)
        var state = activation._unsafe_mut_pointer()
        if state[].load[ordering=Ordering.acquire]() != 0:
            raise MemoryError(MemoryError.Busy)
        _check_region(memory)
        if self._process_bound and not self._unsafe_memory._shares_allocation(
            memory
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var bootstrap = self._unsafe_memory._unsafe_header
        var header = memory._unsafe_header
        # A nested plan can share a physical root without having disjoint
        # address ranges. Free dispatch requires unambiguous provenance.
        if (
            bootstrap == header
            or _contains(bootstrap, _data(header, 0))
            or _contains(header, _data(bootstrap, 0))
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var gate = _Gate(header)
        if header[].closed:
            raise MemoryError(MemoryError.Closed)
        _retain(header)
        var expected = Int64(0)
        var published = state[].compare_exchange[
            success_ordering=Ordering.release, failure_ordering=Ordering.relaxed
        ](expected, Int64(Int(header)))
        _ = gate
        if not published:
            _release(header)
            raise MemoryError(MemoryError.Busy)

    def unsafe_install_process[
        Install: def(Pointer[Self, ImmStaticOrigin]) raises MemoryError -> None,
    ](
        var self,
        control: PreparedMemory,
        var install: Install,
    ) raises MemoryError -> Pointer[Self, ImmStaticOrigin]:
        """Pin the authority in the application plan for a process-wide hook.

        On success the control cell and its owners remain charged until exit.
        The executable must provide a process-lifetime backing region and
        install a verified hook. If installation raises, it must leave no
        callbacks or allocations using the authority. The control reservation
        then rolls back. This method never selects a runtime hook itself.
        """
        _check_region(control)
        if not control._shares_allocation(self._unsafe_memory):
            raise MemoryError(MemoryError.InvalidLayout)
        if case .some(ref activation) = self._unsafe_activation:
            if not activation._shares_allocation(control):
                raise MemoryError(MemoryError.InvalidLayout)
        if case .some(active) = self._active_header():
            if _allocation_root(active) != _allocation_root(
                control._unsafe_header
            ):
                raise MemoryError(MemoryError.InvalidLayout)
        var reserved = control.reserve[Self]()
        self._process_bound = True
        var owner = reserved^.initialize(self^)
        # SAFETY: the pin is published only by a successful installer, after
        # which the owning cell is deliberately kept for the process lifetime.
        var address = Pointer[Self, ImmStaticOrigin](
            unsafe_from_address=owner.address()
        )
        install(address)
        forget_deinit(owner^)
        return address

    @inline(.always)
    def _active_header(self) -> Optional[_HeaderPointer]:
        if case .some(ref activation) = self._unsafe_activation:
            var address = activation.value().load[ordering=Ordering.acquire]()
            if address != 0:
                # One successful publication permanently retains this header.
                return _HeaderPointer(unsafe_from_address=Int(address))
        return None

    def active_region(self) raises MemoryError -> Optional[PreparedMemory]:
        """Retain the selected execution region for explicit allocation.

        A bootstrapping allocator returns None until activation publishes the
        execution region. A directly configured allocator is already active.
        """
        if not self._unsafe_activation:
            return self._unsafe_memory.try_clone()
        if case .some(header) = self._active_header():
            var gate = _Gate(header)
            _retain(header)
            _ = gate
            return PreparedMemory(unsafe_header=header)
        return None

    def active_alignment(self) -> Optional[Int]:
        """Return the selected process alignment; bootstrap alone is inactive.
        """
        if not self._unsafe_activation:
            return self._unsafe_memory._unsafe_header[].alignment
        if case .some(header) = self._active_header():
            return header[].alignment
        return None

    def usage(self) -> ProgramAllocatorUsage:
        """Sample embedded global-interface traffic without allocating storage.

        Explicit region allocations are excluded. Concurrent counters are
        sampled separately, as in the source allocator's relaxed snapshot.
        """
        var bootstrap_reserved = 0
        var process_reserved = 0
        if self._unsafe_activation:
            bootstrap_reserved = self._unsafe_memory._unsafe_header[].committed
            if case .some(header) = self._active_header():
                process_reserved = header[].committed
        else:
            process_reserved = self._unsafe_memory._unsafe_header[].committed
        return self._counters.snapshot(bootstrap_reserved, process_reserved)

    @inline(.always)
    def _is_bootstrap(self, header: _HeaderPointer) -> Bool:
        # Provenance is permanent, including frees after process activation.
        return (
            Bool(self._unsafe_activation)
            and header == self._unsafe_memory._unsafe_header
        )

    def __deinit__(deinit self):
        if case .some(header) = self._active_header():
            _release(header)

    def unsafe_allocate(
        self, size: Int, alignment: Int = 1
    ) raises MemoryError -> _BytePointer:
        """Return raw ownership after physical admission. Pair with deallocate.
        """
        var header = self._active_header().or_else(
            self._unsafe_memory._unsafe_header
        )
        var bootstrap = self._is_bootstrap(header)
        self._counters.allocation_attempt(bootstrap)
        var pointer: _BytePointer
        try:
            pointer = PreparedMemory._allocate_bytes_in(
                header, size, alignment
            )._unsafe_transfer_to_program_allocator()
        except error:
            self._counters.allocation_refused(bootstrap)
            raise error^
        self._counters.allocation_succeeded(size, bootstrap)
        return pointer

    @inline(.always)
    def owns_address(self, pointer: _BytePointer) -> Bool:
        """Test address range for free dispatch. Interior addresses also match.
        """
        return Bool(self._region_for(pointer))

    @inline(.always)
    def _region_for(self, pointer: _BytePointer) -> Optional[_HeaderPointer]:
        var bootstrap = self._unsafe_memory._unsafe_header
        if _contains(bootstrap, pointer):
            return bootstrap
        if case .some(header) = self._active_header():
            if _contains(header, pointer):
                return header
        return None

    @inline(.always)
    def _locate(
        self, pointer: _BytePointer
    ) raises MemoryError -> Tuple[_HeaderPointer, Int]:
        guard case .some(header) = self._region_for(pointer) else:
            raise MemoryError(MemoryError.InvalidRange)
        var offset = UInt(Int(pointer)) - UInt(Int(_data(header, 0)))
        var shift = header[].stride_shift
        if shift != 0:
            if (offset & (UInt(header[].stride) - 1)) != 0:
                raise MemoryError(MemoryError.InvalidRange)
            return (header, Int(offset >> UInt(shift)))
        if offset % UInt(header[].stride) != 0:
            raise MemoryError(MemoryError.InvalidRange)
        return (header, Int(offset // UInt(header[].stride)))

    def unsafe_deallocate(self, pointer: _BytePointer) raises MemoryError:
        """Return a live raw allocation to its original region after last use.

        Only accepted retirements count as frees; rejected checked pointer
        misuse is outside Rust GlobalAlloc's valid-input contract.
        """
        var header, index = self._locate(pointer)
        var key = _lock(header)
        var record = _record(header, index)
        if record[].owners == _PROGRAM_RESIZING:
            _unlock(header, key)
            raise MemoryError(MemoryError.Busy)
        if record[].owners != _PROGRAM_ALLOCATION:
            _unlock(header, key)
            raise MemoryError(MemoryError.InvalidRange)
        var payload = record[].bytes
        self._counters.deallocated(payload, self._is_bootstrap(header))
        _finish_return_locked(header, key, index)

    def unsafe_resize(
        self, pointer: _BytePointer, size: Int, alignment: Int = 1
    ) raises MemoryError -> _BytePointer:
        """Resize a raw allocation without weakening its requested alignment.

        A stronger alignment may be requested. Refusal preserves the original.
        An exclusive record claim prevents concurrent free/resize during copying;
        competing operations receive Busy. Clients must not access the payload
        while it is resized, or use the original pointer after success.
        """
        var header, index = self._locate(pointer)
        if size <= 0 or alignment < 1 or alignment & (alignment - 1) != 0:
            raise MemoryError(MemoryError.InvalidLayout)
        var gate = _Gate(header)
        var record = _record(header, index)
        if record[].owners == _PROGRAM_RESIZING:
            raise MemoryError(MemoryError.Busy)
        if record[].owners != _PROGRAM_ALLOCATION:
            raise MemoryError(MemoryError.InvalidRange)
        var retained = min(record[].bytes, size)
        var original_payload = record[].bytes
        var required_alignment = max(record[].next, alignment)
        record[].owners = _PROGRAM_RESIZING
        _ = gate^
        var replacement: _BytePointer
        try:
            replacement = self.unsafe_allocate(size, required_alignment)
        except error:
            var restore = _Gate(header)
            record[].owners = _PROGRAM_ALLOCATION
            _ = restore^
            raise error^
        unsafe_memcpy(dest=replacement, src=pointer, count=retained)
        var retire_key = _lock(header)
        self._counters.deallocated(original_payload, self._is_bootstrap(header))
        _finish_return_locked(header, retire_key, index)
        return replacement
