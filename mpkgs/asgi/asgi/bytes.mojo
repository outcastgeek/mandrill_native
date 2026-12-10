"""Zero-copy ASGI byte carrier bridging StaticString, consumer RegionAllocation, and Rust leases."""

from std.ffi import c_size_t
from effect import MemoryError, RegionAllocation, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from .ffi import (
    CAsgiForeignBytes,
    CAsgiMojoOwnedBytes,
    CAsgiSlice,
    ffi_foreign_bytes_release,
)
from .memory import pin_in_memory, unpin_and_drop

comptime ASGI_BYTES_STATIC = UInt8(0)
comptime ASGI_BYTES_MOJO_OWNED = UInt8(1)
comptime ASGI_BYTES_FOREIGN = UInt8(2)


def _release_mojo_owned_bytes(ctx: c_size_t) abi("C"):
    unpin_and_drop[RegionAllocation](ctx)


struct AsgiBytes(Movable, Sized, UnsafeAuditedCapture):
    """Affine zero-copy byte payload across Mojo and Rust.

    - `ASGI_BYTES_STATIC`: immutable `.rodata` slice (`Bytes::from_static`).
    - `ASGI_BYTES_MOJO_OWNED`: consumer `RegionAllocation` pinned inside `AsgiPayloadSegment`,
      transferred zero-copy to Rust `Bytes::from_owner` on accept and reclaimed by Hyper Drop
      (or reclaimed by `__deinit__` if dropped before Rust accepts).
    - `ASGI_BYTES_FOREIGN`: zero-copy lease from Rust `asgi.bridge` / `host.bodies`, either
      passed zero-copy back to Rust or released by `__deinit__` via `asgi_foreign_bytes_release`.
    """

    var _kind: UInt8
    var _data: c_size_t
    var _len: Int
    var _handle: c_size_t

    @staticmethod
    def audit_capture():
        # Owns either a 'static pointer, a pinned RegionAllocation slot handle, or a
        # Rust ForeignLease handle — never a borrowed stack/application reference.
        pass

    def __init__(
        out self,
        *,
        kind: UInt8,
        data: c_size_t,
        length: Int,
        handle: c_size_t,
    ):
        self._kind = kind
        self._data = data
        self._len = length
        self._handle = handle

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            if self._kind == ASGI_BYTES_MOJO_OWNED:
                unpin_and_drop[RegionAllocation](self._handle)
            elif self._kind == ASGI_BYTES_FOREIGN:
                ffi_foreign_bytes_release(self._handle)

    @staticmethod
    def empty() -> Self:
        return Self(
            kind=ASGI_BYTES_STATIC,
            data=c_size_t(0),
            length=0,
            handle=c_size_t(0),
        )

    @staticmethod
    def from_static(s: StaticString) -> Self:
        var raw = s.as_bytes()
        var addr = c_size_t(0)
        if len(raw) > 0:
            addr = c_size_t(Int(raw.unsafe_ptr()))
        return Self(
            kind=ASGI_BYTES_STATIC,
            data=addr,
            length=len(raw),
            handle=c_size_t(0),
        )

    @staticmethod
    def from_allocation(
        allocator: RegionAllocator, var alloc: RegionAllocation
    ) raises MemoryError -> Self:
        """Transfer a consumer `RegionAllocation` into zero-copy `AsgiBytes` (0 copies).
        """
        var n = len(alloc)
        if n == 0:
            _ = alloc^
            return Self.empty()
        var data_addr = c_size_t(Int(alloc.as_span().unsafe_ptr()))
        var handle = pin_in_memory[RegionAllocation](allocator.memory(), alloc^)
        return Self(
            kind=ASGI_BYTES_MOJO_OWNED,
            data=data_addr,
            length=n,
            handle=handle,
        )

    @staticmethod
    def copy_from_bytes(
        allocator: RegionAllocator, src: Span[UInt8, _]
    ) raises MemoryError -> Self:
        """Explicitly copy bytes into consumer's `AsgiPayloadSegment` and wrap zero-copy.
        """
        var n = len(src)
        if n == 0:
            return Self.empty()
        var alloc = allocator.allocate_bytes(n, 1)
        for i in range(n):
            alloc.set(i, src[i])
        return Self.from_allocation(allocator, alloc^)

    @staticmethod
    def from_foreign(raw: CAsgiForeignBytes) -> Self:
        return Self(
            kind=ASGI_BYTES_FOREIGN,
            data=raw.data,
            length=Int(raw.len),
            handle=raw.lease_handle,
        )

    def __len__(self) -> Int:
        return self._len

    def is_empty(self) -> Bool:
        return self._len == 0

    def kind(self) -> UInt8:
        return self._kind

    def byte_at(self, index: Int) -> UInt8:
        if index < 0 or index >= self._len or self._data == c_size_t(0):
            return UInt8(0)
        return Pointer[UInt8, ImmUntrackedOrigin](
            unsafe_from_address=Int(self._data)
        )[unsafe_offset=index]

    def equals_static(self, expected: StaticString) -> Bool:
        var raw = expected.as_bytes()
        if self._len != len(raw):
            return False
        for i in range(self._len):
            if self.byte_at(i) != raw[i]:
                return False
        return True

    def to_utf8_string(self) -> String:
        """Decode UTF-8 payload bytes losslessly into an owned `String`."""
        if self._len <= 0 or self._data == c_size_t(0):
            return String("")
        var span = Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](
                unsafe_from_address=Int(self._data)
            ),
            length=self._len,
        )
        return String(StringSpan(unsafe_from_utf8=span))

    def copy_to(
        self, allocator: RegionAllocator
    ) raises MemoryError -> RegionAllocation:
        """Explicitly copy bytes into a fresh `RegionAllocation` in caller's segment.
        """
        var alloc = allocator.allocate_bytes(self._len, 1)
        for i in range(self._len):
            alloc.set(i, self.byte_at(i))
        return alloc^

    def _as_static_slice(self) -> CAsgiSlice:
        return CAsgiSlice(self._data, c_size_t(self._len))

    def _peek_mojo_owned(self) -> CAsgiMojoOwnedBytes:
        return CAsgiMojoOwnedBytes(
            self._data,
            c_size_t(self._len),
            self._handle,
            _release_mojo_owned_bytes,
        )

    def _peek_foreign(self) -> CAsgiForeignBytes:
        return CAsgiForeignBytes(
            self._data,
            c_size_t(self._len),
            self._handle,
        )

    def _commit_transferred(mut self):
        """Called ONLY after Rust returns `ASGI_OK` confirming ownership transfer.
        """
        self._handle = c_size_t(0)
        self._data = c_size_t(0)
        self._len = 0
