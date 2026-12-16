"""Reusable cache capture retaining the original deferred refusal authority."""
from std.utils import Variant
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, FailureReason
from ..memory.storage import MemoryError
from .runtime import Cache
from .errors import CacheRefusal
from .shared import SharedValue


struct CacheCapture[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var _arm: Variant[Cache[Self.K, Self.A, Self.E], CacheRefusal[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Cache[Self.K, Self.A, Self.E]]()

    def __init__(
        out self,
        var arm: Variant[Cache[Self.K, Self.A, Self.E], CacheRefusal[Self.E]],
    ):
        self._arm = arm^

    @staticmethod
    def ready(var cache: Cache[Self.K, Self.A, Self.E]) -> Self:
        return Self(
            Variant[Cache[Self.K, Self.A, Self.E], CacheRefusal[Self.E]](cache^)
        )

    @staticmethod
    def refused(var refusal: CacheRefusal[Self.E]) -> Self:
        return Self(
            Variant[Cache[Self.K, Self.A, Self.E], CacheRefusal[Self.E]](
                refusal^
            )
        )

    @staticmethod
    def new(cache: Cache[Self.K, Self.A, Self.E]) raises MemoryError -> Self:
        """Defer cache retention refusal while retaining its original mapper.

        Only inability to retain mapping authority itself remains a construction
        memory error. No application refusal callback runs during capture.
        """
        try:
            return Self.ready(cache.try_clone())
        except error:
            var mapper = cache.memory_mapper()
            return Self.refused(CacheRefusal[Self.E](error^, mapper^))

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[Cache[Self.K, Self.A, Self.E]]():
            return Self.new(self._arm[Cache[Self.K, Self.A, Self.E]])
        return Self.refused(self._arm[CacheRefusal[Self.E]].try_clone())

    def retain(
        self,
    ) raises FailureReason[SharedValue[Self.E]] -> Cache[
        Self.K, Self.A, Self.E
    ]:
        if self._arm.isa[CacheRefusal[Self.E]]():
            raise self._arm[CacheRefusal[Self.E]].resolve()
        ref cache = self._arm[Cache[Self.K, Self.A, Self.E]]
        try:
            return cache.try_clone()
        except error:
            raise cache.index_error(error)

    def retained_exit(
        self,
    ) -> Outcome[
        Cache[Self.K, Self.A, Self.E], FailureReason[SharedValue[Self.E]]
    ]:
        try:
            return Outcome[
                Cache[Self.K, Self.A, Self.E],
                FailureReason[SharedValue[Self.E]],
            ].success(self.retain())
        except reason:
            return Outcome[
                Cache[Self.K, Self.A, Self.E],
                FailureReason[SharedValue[Self.E]],
            ].failure(reason^)

    def index_error(
        self, error: MemoryError
    ) -> FailureReason[SharedValue[Self.E]]:
        if self._arm.isa[Cache[Self.K, Self.A, Self.E]]():
            return self._arm[Cache[Self.K, Self.A, Self.E]].index_error(error)
        return self._arm[CacheRefusal[Self.E]].map(error).into_reason()

    def visit[
        B: Movable & Deinitable,
        Ready: def(Cache[Self.K, Self.A, Self.E]) -> B,
        Refused: def(CacheRefusal[Self.E]) -> B,
    ](self, ready: Ready, refused: Refused) -> B:
        if self._arm.isa[Cache[Self.K, Self.A, Self.E]]():
            return ready(self._arm[Cache[Self.K, Self.A, Self.E]])
        return refused(self._arm[CacheRefusal[Self.E]])
