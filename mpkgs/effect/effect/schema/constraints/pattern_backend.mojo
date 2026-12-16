"""Owning bridge to the selected regex-automata PikeVM implementation.

The typed native wrappers and Mojo records use selected R backing. The reused
engine's internal NFA and Vec allocations retain its native allocator boundary.
Only opaque owning handles cross this ABI. No application values are erased.
"""
from std.ffi import external_call, c_int, c_size_t
from std.collections import Array
from .pattern_policy import PatternPolicy
from ..pattern_cache_demand import PatternCacheWorkDemand
from ..issue import SchemaIssue, SchemaIssueKind
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    PreparedMemory,
    SharedSlot,
    Reservation,
    SlotLease,
    BufferLease,
    MemoryError,
)


def _status(code: c_int) raises MemoryError:
    if code == 0:
        return
    if code == 2:
        raise MemoryError(MemoryError.UnsupportedRunContract)
    if code == 3:
        raise MemoryError(MemoryError.ArithmeticOverflow)
    if code == 4:
        raise MemoryError(MemoryError.BackingAllocationFailed)
    raise MemoryError(MemoryError.InvalidLayout)


def _native_buffer[
    Size: StaticString, Alignment: StaticString
](controls: PreparedMemory) raises MemoryError -> BufferLease:
    var size = UInt(external_call[Size, c_size_t]())
    var alignment = UInt(external_call[Alignment, c_size_t]())
    if size > UInt(Int.max) or alignment > UInt(Int.max):
        raise MemoryError(MemoryError.ArithmeticOverflow)
    return controls.allocate_bytes(Int(size), Int(alignment))


@fieldwise_init
struct _Program(Movable):
    var handle: UInt
    var backing: BufferLease
    var controls: PreparedMemory

    def __deinit__(deinit self):
        if self.handle != 0:
            external_call["effect_pattern_drop", NoneType](
                c_size_t(self.handle)
            )
        _ = self.backing^
        _ = self.controls^


@fieldwise_init
struct CompiledPattern(Movable, UnsafeAuditedCapture):
    var _owner: SharedSlot[_Program]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[_Program]]()

    @staticmethod
    def native_storage_bytes() -> UInt:
        return UInt(external_call["effect_pattern_program_size", c_size_t]())

    @staticmethod
    def native_storage_alignment() -> UInt:
        return UInt(external_call["effect_pattern_program_align", c_size_t]())

    @staticmethod
    def compile(
        source: StringSpan, policy: PatternPolicy, controls: PreparedMemory
    ) raises SchemaIssue -> Self:
        var depth = policy.checked_syntax_depth()
        var record: Reservation[_Program]
        try:
            record = controls.reserve[_Program]()
        except error:
            raise SchemaIssue.backing(error)
        var backing: BufferLease
        var selected: PreparedMemory
        try:
            selected = controls.try_clone()
            backing = _native_buffer[
                "effect_pattern_program_size", "effect_pattern_program_align"
            ](controls)
        except error:
            raise SchemaIssue.backing(error)
        var handle = UInt(backing.address())
        var bytes = source.as_bytes()
        var status = external_call["effect_pattern_compile", c_int](
            bytes.unsafe_ptr(),
            c_size_t(len(bytes)),
            c_size_t(policy.compiled_bytes()),
            depth,
            c_size_t(handle),
        )
        if status == 1:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        try:
            _status(status)
        except error:
            raise SchemaIssue.backing(error)
        return Self(
            record^.initialize(_Program(handle, backing^, selected^)).share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def state_count(self) -> UInt:
        return UInt(
            external_call["effect_pattern_state_count", c_size_t](
                c_size_t(self._owner.value().handle)
            )
        )

    def cache_work_demand(self) raises MemoryError -> PatternCacheWorkDemand:
        var counts = Array[UInt, 6](fill=UInt(0))
        _status(
            external_call["effect_pattern_cache_demand", c_int](
                c_size_t(self._owner.value().handle), Pointer(to=counts[0])
            )
        )
        return PatternCacheWorkDemand(
            counts[0], counts[1], counts[2], counts[3], counts[4], counts[5]
        )

    def prepare_warmup(self) raises MemoryError -> PatternWarmup:
        return self.prepare_warmup(self._owner.value().controls)

    def prepare_warmup(
        self, controls: PreparedMemory
    ) raises MemoryError -> PatternWarmup:
        var retained = self.try_clone()
        var backing = _native_buffer[
            "effect_pattern_warmup_size", "effect_pattern_warmup_align"
        ](controls)
        var handle = UInt(backing.address())
        _status(
            external_call["effect_pattern_warmup_new", c_int](
                c_size_t(self._owner.value().handle), c_size_t(handle)
            )
        )
        return PatternWarmup(handle, backing^, retained^)

    def create_cache(self) raises MemoryError -> PatternCache:
        return self.create_cache(self._owner.value().controls)

    def create_cache(
        self, controls: PreparedMemory
    ) raises MemoryError -> PatternCache:
        return self._create_cache(0, controls)

    def create_native_cache(
        self, warmup: PatternWarmup
    ) raises MemoryError -> PatternCache:
        return self.create_native_cache(warmup, self._owner.value().controls)

    def create_native_cache(
        self, warmup: PatternWarmup, controls: PreparedMemory
    ) raises MemoryError -> PatternCache:
        if self._owner.value().handle != warmup._program._owner.value().handle:
            raise MemoryError(MemoryError.InvalidLayout)
        return self._create_cache(warmup._unsafe_handle, controls)

    def _create_cache(
        self, warmup: UInt, controls: PreparedMemory
    ) raises MemoryError -> PatternCache:
        var retained = self.try_clone()
        var backing = _native_buffer[
            "effect_pattern_cache_size", "effect_pattern_cache_align"
        ](controls)
        var handle = UInt(backing.address())
        _status(
            external_call["effect_pattern_cache_new", c_int](
                c_size_t(self._owner.value().handle),
                c_size_t(warmup),
                c_size_t(handle),
            )
        )
        return PatternCache(handle, backing^, retained^)

    def search_with(
        self, mut cache: PatternCache, text: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Bool:
        if self._owner.value().handle != cache._program._owner.value().handle:
            raise SchemaIssue.backing(MemoryError(MemoryError.InvalidLayout))
        return cache.search(text)

    def search(
        self, text: Span[mut=False, UInt8, _], controls: PreparedMemory
    ) raises SchemaIssue -> Bool:
        var cache: SlotLease[PatternCache]
        try:
            var record = controls.reserve[PatternCache]()
            cache = record^.initialize(self.create_cache(controls))
        except error:
            raise SchemaIssue.backing(error)
        return cache.value().search(text)


@fieldwise_init
struct PatternWarmup(Movable, UnsafeAuditedCapture):
    var _unsafe_handle: UInt
    var _unsafe_backing: BufferLease
    var _program: CompiledPattern

    @staticmethod
    def native_storage_bytes() -> UInt:
        return UInt(external_call["effect_pattern_warmup_size", c_size_t]())

    @staticmethod
    def native_storage_alignment() -> UInt:
        return UInt(external_call["effect_pattern_warmup_align", c_size_t]())

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[BufferLease]()
        require_owned_capture[CompiledPattern]()

    def __deinit__(deinit self):
        if self._unsafe_handle != 0:
            external_call["effect_pattern_warmup_drop", NoneType](
                c_size_t(self._unsafe_handle)
            )
        _ = self._unsafe_backing^
        _ = self._program^


@fieldwise_init
struct PatternCache(Movable, UnsafeAuditedCapture):
    var _unsafe_handle: UInt
    var _unsafe_backing: BufferLease
    var _program: CompiledPattern

    @staticmethod
    def native_storage_bytes() -> UInt:
        return UInt(external_call["effect_pattern_cache_size", c_size_t]())

    @staticmethod
    def native_storage_alignment() -> UInt:
        return UInt(external_call["effect_pattern_cache_align", c_size_t]())

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[BufferLease]()
        require_owned_capture[CompiledPattern]()

    def __deinit__(deinit self):
        if self._unsafe_handle != 0:
            external_call["effect_pattern_cache_drop", NoneType](
                c_size_t(self._unsafe_handle)
            )
        _ = self._unsafe_backing^
        _ = self._program^

    def search(
        mut self, text: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Bool:
        try:
            _ = StringSpan(from_utf8=text)
        except:
            raise SchemaIssue(SchemaIssueKind.invalid_utf8)
        var result = external_call["effect_pattern_search", c_int](
            c_size_t(self._program._owner.value().handle),
            c_size_t(self._unsafe_handle),
            text.unsafe_ptr(),
            c_size_t(len(text)),
        )
        if result < 0:
            raise SchemaIssue.backing(
                MemoryError(MemoryError.BackingAllocationFailed)
            )
        return result != 0


comptime NativePatternCache = PatternCache
