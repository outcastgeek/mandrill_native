"""Pyramid `config.add_request_method(..., reify=True)` provider traits and regional reified storage.

Every reified per-request value is placed strictly into the consumer's `RegionAllocator`
(`RegionAllocation` inside `MerRequestState`) with deterministic typed destruction on request
teardown — zero global-heap `Box` escapes and zero leaked bytes.
"""

from std.sys import align_of, size_of
from effect import (
    Effect,
    HasMemory,
    MemoryError,
    RegionAllocation,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .actions import static_str_eq


# ---------------------------------------------------------------------------
# 1. Pyramid `add_request_method` Provider Traits
# ---------------------------------------------------------------------------


trait MerRequestMethodProvider:
    """Base contract for a Pyramid `config.add_request_method[name, Provider, reify=...]` provider.
    """

    comptime Value: Movable & Deinitable
    comptime REIFY: Bool


trait MerSyncRequestMethodProvider(MerRequestMethodProvider):
    """Synchronous per-request method/property provider evaluated against `mut Self.Env`."""

    comptime Env: HasMemory & Deinitable

    @staticmethod
    def compute(mut env: Self.Env) -> Self.Value:
        ...


trait MerEffectRequestMethodProvider(MerRequestMethodProvider):
    """Effectful per-request method/property provider returning `Effect[Self.Value, Self.Err, Self.Env]`."""

    comptime Env: HasMemory & Deinitable
    comptime Err: Movable & Deinitable

    @staticmethod
    def compute(mut env: Self.Env) -> Effect[Self.Value, Self.Err, Self.Env]:
        ...


# ---------------------------------------------------------------------------
# 2. Regional Type-Erased Reified Slot (`_ReifiedSlotEntry`) & Store
# ---------------------------------------------------------------------------


def _destroy_reified_pointee[T: Movable & Deinitable](raw_addr: Int):
    Pointer[T, MutUnsafeUntrackedOrigin](
        unsafe_from_address=raw_addr
    ).unsafe_deinit_pointee()


struct _ReifiedSlotEntry(Movable, UnsafeAuditedCapture):
    """One regionally-allocated, type-erased reified request property owned by `MerRequestState`."""

    var name: StaticString
    var _alloc: RegionAllocation
    var _destroy_fn: def(Int) thin -> None
    var _initialized: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        RegionAllocation.audit_capture()

    def __init__[
        T: Movable & Deinitable
    ](
        out self,
        name: StaticString,
        var value: T,
        alloc: RegionAllocator,
    ) raises MemoryError:
        require_owned_capture[T]()
        var sz = size_of[T]()
        var byte_count = sz if sz > 0 else 1
        var al = align_of[T]()
        var raw_alloc = alloc.allocate_bytes(byte_count, al)
        var raw_addr = Int(raw_alloc.mutable_span().unsafe_ptr())
        Pointer[T, MutUnsafeUntrackedOrigin](
            unsafe_from_address=raw_addr
        ).unsafe_write(value^)
        self.name = name
        self._alloc = raw_alloc^
        self._destroy_fn = _destroy_reified_pointee[T]
        self._initialized = True

    def __deinit__(deinit self):
        if self._initialized:
            var raw_addr = Int(self._alloc.mutable_span().unsafe_ptr())
            self._destroy_fn(raw_addr)

    def value_ref[T: Movable & Deinitable](ref self) -> ref[self] T:
        var raw_addr = Int(self._alloc.as_span().unsafe_ptr())
        return Pointer[T, origin_of(self)](unsafe_from_address=raw_addr)[]


struct MerReifiedMethodSlots(Movable, UnsafeAuditedCapture):
    """Per-request storage for `reify=True` request methods, backed by consumer `RegionAllocator`.

    Destroys all reified values in strict LIFO order before releasing their regional allocations
    back to `payload_alloc`, guaranteeing 0 leaked bytes on request teardown.
    """

    var _entries: List[_ReifiedSlotEntry]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _ReifiedSlotEntry.audit_capture()

    def __init__(out self):
        self._entries = List[_ReifiedSlotEntry]()

    def __deinit__(deinit self):
        while len(self._entries) > 0:
            _ = self._entries.pop()

    def count(self) -> Int:
        return len(self._entries)

    def has(self, name: StaticString) -> Bool:
        for i in range(len(self._entries)):
            if static_str_eq(self._entries[i].name, name):
                return True
        return False

    def store[
        T: Movable & Deinitable
    ](
        mut self,
        name: StaticString,
        var value: T,
        alloc: RegionAllocator,
    ) raises MemoryError:
        """Store or replace reified value under `name` inside `alloc`."""
        var entry = _ReifiedSlotEntry(name, value^, alloc)
        for i in range(len(self._entries)):
            if static_str_eq(self._entries[i].name, name):
                self._entries[i] = entry^
                return
        self._entries.append(entry^)

    def get[
        T: Movable & Deinitable
    ](ref self, name: StaticString) -> Optional[Pointer[T, origin_of(self)]]:
        """Borrow a previously reified value by `name`, or `None` if not yet computed."""
        for i in range(len(self._entries)):
            if static_str_eq(self._entries[i].name, name):
                return Pointer[T, origin_of(self)](
                    unsafe_from_address=Int(
                        self._entries[i]._alloc.as_span().unsafe_ptr()
                    )
                )
        return None

    def clear(mut self):
        """Destroy all reified entries in LIFO order and release their regional storage."""
        while len(self._entries) > 0:
            _ = self._entries.pop()
