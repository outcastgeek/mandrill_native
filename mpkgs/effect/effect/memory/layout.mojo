"""Concrete compiler-derived size/alignment metadata; querying admits no storage."""
from std.sys import size_of, align_of


@fieldwise_init
struct MemoryLayout(ImplicitlyCopyable, Movable):
    var _size: Int
    var _alignment: Int

    @staticmethod
    def of[T: AnyType]() -> Self:
        return Self(size_of[T](), align_of[T]())

    def size(self) -> Int:
        return self._size

    def alignment(self) -> Int:
        return self._alignment

    def maximum(self, other: Self) -> Self:
        return Self(
            max(self._size, other._size), max(self._alignment, other._alignment)
        )
