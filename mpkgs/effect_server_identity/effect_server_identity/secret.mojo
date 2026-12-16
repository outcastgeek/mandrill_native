"""Move-only, non-Copyable regional `SecretBytes` with volatile byte zeroization on drop.

Every non-empty `SecretBytes` is allocated strictly inside a consumer-owned `RegionAllocator`
inside `R` (zero Mojo global-heap allocations). Prevents accidental credential duplication in
Mojo and guarantees LLVM `-O3` dead-store elimination cannot elide wiping of passwords, TOTP
secrets, recovery codes, or tokens by delegating zeroing to Rust's
`effect_identity_zeroize_bytes` (`write_volatile` + `SeqCst` fence).
"""

from std.ffi import c_size_t
from std.sys import align_of
from effect import MemoryError, RegionAllocation, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from .ffi import CIdentitySlice, ffi_identity_zeroize_bytes


struct SecretBytes(Movable, UnsafeAuditedCapture):
    """Move-only regional secret byte buffer zeroized via volatile stores + `SeqCst` fence on `__deinit__`.
    """

    var _region: Optional[RegionAllocation]
    var _len: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        """Construct an empty `SecretBytes` without allocating."""
        self._region = None
        self._len = 0

    def __init__(out self, var alloc: RegionAllocation):
        """Take ownership of a consumer `RegionAllocation` and zeroize it on drop.
        """
        var n = len(alloc)
        self._region = alloc^
        self._len = n

    def __init__(
        out self, var alloc: RegionAllocation, length: Int
    ) raises MemoryError:
        """Take ownership of a consumer `RegionAllocation` exposing an explicit `length` prefix.
        """
        if length < 0 or length > len(alloc):
            raise MemoryError(MemoryError.InvalidRange, length, len(alloc))
        self._region = alloc^
        self._len = length

    @staticmethod
    def from_region[
        origin: ImmOrigin
    ](
        allocator: RegionAllocator, span: Span[UInt8, origin]
    ) raises MemoryError -> Self:
        """Allocate secret storage strictly inside consumer's `RegionAllocator`.
        """
        var n = len(span)
        var alloc = allocator.allocate_bytes(n, align_of[UInt8]())
        if n > 0:
            var dst = alloc.mutable_span()
            for i in range(n):
                dst[i] = span[i]
        return Self(alloc^)

    @staticmethod
    def from_region_static(
        allocator: RegionAllocator, text: StaticString
    ) raises MemoryError -> Self:
        return Self.from_region(allocator, text.as_bytes())

    @staticmethod
    def from_region_str(
        allocator: RegionAllocator, text: String
    ) raises MemoryError -> Self:
        return Self.from_region(allocator, text.as_bytes())

    def byte_len(self) -> Int:
        return self._len

    def is_empty(self) -> Bool:
        return self._len == 0

    def raw_address(self) -> c_size_t:
        """Return stable backing buffer address (0 if empty) for zeroing audit checks.
        """
        if self._len == 0:
            return c_size_t(0)
        if case .some(ref reg) = self._region:
            return c_size_t(Int(reg.as_span().unsafe_ptr()))
        return c_size_t(0)

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        """Borrow live secret bytes zero-copy without heap allocation."""
        var addr = self.raw_address()
        if self._len <= 0 or addr == c_size_t(0):
            return Span[mut=False, UInt8, origin_of(self)]()
        return Span[mut=False, UInt8, origin_of(self)](
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(addr)
            ),
            length=self._len,
        )

    def as_str_span(self) -> StringSpan[origin_of(self)]:
        """Borrow live UTF-8 secret bytes zero-copy without heap allocation."""
        return StringSpan(unsafe_from_utf8=self.as_span())

    def as_c_slice(self) -> CIdentitySlice:
        """Borrow as `CIdentitySlice` strictly while `self` remains live."""
        if self._len == 0:
            return CIdentitySlice.empty()
        return CIdentitySlice(self.raw_address(), c_size_t(self._len))

    def copy_to_string(self) -> String:
        """Explicit opt-in UTF-8 copy (caller owns lifecycle of resulting `String`).
        """
        return self.as_c_slice().to_string()

    def try_clone_in_region(
        self, allocator: RegionAllocator
    ) raises MemoryError -> Self:
        """Clone secret bytes directly into a freshly allocated zeroized `RegionAllocation`.

        Avoids creating an unzeroed global heap `String`; both the original and
        cloned `SecretBytes` wipe their backing allocations in `__deinit__`.
        """
        return Self.from_region(allocator, self.as_span())

    def zeroize(mut self):
        """Explicitly wipe all secret bytes using Rust volatile zeroing + `SeqCst` fence.
        """
        if case .some(ref reg) = self._region:
            var sp = reg.as_span()
            if len(sp) > 0:
                ffi_identity_zeroize_bytes(
                    c_size_t(Int(sp.unsafe_ptr())), c_size_t(len(sp))
                )
        self._len = 0

    def __deinit__(deinit self):
        self.zeroize()
