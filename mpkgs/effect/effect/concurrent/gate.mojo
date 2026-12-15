"""An exclusive prepared gate built on weighted FIFO semaphore ownership."""

from ..memory.storage import MemoryError, PreparedMemory, CACHE_LINE_ALIGNMENT
from .semaphore import (
    PositiveWeight,
    PreparedSemaphore,
    PreparedSemaphoreAcquire,
    SemaphoreError,
)


struct PreparedGate(Movable):
    """An entry owns the single permit until release or destruction."""

    var _semaphore: PreparedSemaphore
    var _waiters: PreparedMemory

    def __init__(
        out self, state: PreparedMemory, waiters: PreparedMemory
    ) raises SemaphoreError:
        try:
            self._waiters = waiters.try_clone()
        except error:
            raise SemaphoreError(SemaphoreError.memory_refused, error^)
        self._semaphore = PreparedSemaphore(state, PositiveWeight(1), 1)

    def __init__(
        out self,
        *,
        var unsafe_semaphore: PreparedSemaphore,
        var waiters: PreparedMemory,
    ):
        """Transfer an existing exclusive semaphore and its waiter memory."""
        self._semaphore = unsafe_semaphore^
        self._waiters = waiters^

    @staticmethod
    def storage_bytes(waiters: Int) raises MemoryError -> Int:
        """Gate payload bytes. Backing alignment and region metadata are extra.
        """
        return PreparedSemaphore.storage_bytes(waiters)

    @staticmethod
    def preparation_bytes(
        waiters: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        return PreparedSemaphore.preparation_bytes(waiters, alignment)

    @staticmethod
    def prepare(
        memory: PreparedMemory,
        waiters: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises SemaphoreError -> Self:
        var semaphore = PreparedSemaphore.prepare(
            memory, PositiveWeight(1), 1, waiters, alignment
        )
        try:
            var selected = semaphore._waiters.value().try_clone()
            return Self(unsafe_semaphore=semaphore^, waiters=selected^)
        except error:
            raise SemaphoreError(SemaphoreError.memory_refused, error^)

    def try_clone(self) raises MemoryError -> Self:
        """Retain the gate state and selected waiter backing without allocation.
        """
        var waiters = self._waiters.try_clone()
        return Self(
            unsafe_semaphore=self._semaphore.try_clone(), waiters=waiters^
        )

    def enter(self) raises SemaphoreError -> PreparedSemaphoreAcquire:
        """Admit an exclusive FIFO entry whose pending owner can cancel."""
        return self._semaphore.acquire(PositiveWeight(1), self._waiters)

    def close_now(self) -> Bool:
        """Reject future and queued entries; current entries can still release.
        """
        return self._semaphore.close_now()
