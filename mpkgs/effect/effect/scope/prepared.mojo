"""Reusable physical scope generations over the canonical phase/close engine."""
from std.sys import size_of, align_of
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.defect import PreparedPanicPool, PreparedPanicReservation
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    PreparedMemory,
    Partition,
    SlotPool,
    BufferLease,
    BorrowedMemory,
    MemoryError,
    _checked_add,
    _checked_mul,
)
from ..memory.cleanup import PreparedCleanupConfig
from .owner import ScopeOwner, ScopeFinalization, _ScopeMetadata, _Registration
from ..runtime.poll import RunContext
from .shared import SharedScope


@fieldwise_init
struct PreparedScopeDemand(ImplicitlyCopyable):
    var storage_payload: Int
    var allocation_requests: Int
    var maximum_retained_finalizers: Int
    var cleanup_accumulators: Int
    var panic_sites: Int


@fieldwise_init
struct PreparedScopeLimits(ImplicitlyCopyable):
    var finalizers: Int
    var segments: Int

    def batch_count(self, scopes: Int) raises MemoryError -> Int:
        if self.finalizers < 0 or self.segments < 0 or scopes < 0:
            raise MemoryError(MemoryError.InvalidRange)
        return _checked_mul(_checked_add(self.segments, 1), scopes)

    def demand[
        E: Movable & Deinitable
    ](self) raises MemoryError -> PreparedScopeDemand:
        return self.pool_demand[E](1)

    def pool_demand[
        E: Movable & Deinitable
    ](self, scopes: Int) raises MemoryError -> PreparedScopeDemand:
        var batches = self.batch_count(scopes)
        var bytes = PreparedScopePool[E].storage_bytes(scopes, self)
        return PreparedScopeDemand(
            bytes,
            _checked_add(batches, 3),
            _checked_mul(self.finalizers, batches),
            _checked_mul(scopes, 2),
            _checked_mul(scopes, 2),
        )


struct _ScopeRows:
    pass


struct _BatchRows:
    pass


struct _BatchBytes:
    pass


@fieldwise_init
struct PreparedScopeOwner[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _owner: ScopeOwner[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def handle(self) raises MemoryError -> SharedScope[Self.E]:
        return SharedScope[Self.E](
            unsafe_state=self._owner._metadata.value().try_clone()
        )

    def into_owner(deinit self) -> ScopeOwner[Self.E]:
        return self._owner^


@fieldwise_init
struct PreparedScopePool[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _scopes: SlotPool[_ScopeMetadata[Self.E]]
    var _batches: SlotPool[BufferLease]
    var callbacks: PreparedMemory
    var limits: PreparedScopeLimits
    var cleanup: Optional[PreparedCleanupConfig[Self.E]]
    var panic_pool: Optional[PreparedPanicPool]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    @staticmethod
    def _batch_bytes(limits: PreparedScopeLimits) raises MemoryError -> Int:
        return PreparedMemory.storage_bytes(
            limits.finalizers,
            size_of[_Registration[Self.E]](),
            max(CACHE_LINE_ALIGNMENT, align_of[_Registration[Self.E]]()),
        )

    @staticmethod
    def storage_bytes(
        scopes: Int, limits: PreparedScopeLimits
    ) raises MemoryError -> Int:
        var batches = limits.batch_count(scopes)
        var bytes = PreparedMemory.storage_bytes(
            scopes,
            size_of[_ScopeMetadata[Self.E]](),
            max(CACHE_LINE_ALIGNMENT, align_of[_ScopeMetadata[Self.E]]()),
        )
        bytes = _checked_add(
            bytes, PreparedMemory.storage_bytes(batches, size_of[BufferLease]())
        )
        return _checked_add(
            bytes,
            PreparedMemory.storage_bytes(
                batches,
                Self._batch_bytes(limits),
                max(CACHE_LINE_ALIGNMENT, align_of[_Registration[Self.E]]()),
            ),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        scopes: Int,
        limits: PreparedScopeLimits,
        callbacks: PreparedMemory,
    ) raises MemoryError -> Self:
        Self.audit_capture()
        _ = Self.storage_bytes(scopes, limits)
        var count = limits.batch_count(scopes)
        var bytes = plan.partition(
            Partition[_BatchBytes](
                count,
                Self._batch_bytes(limits),
                max(CACHE_LINE_ALIGNMENT, align_of[_Registration[Self.E]]()),
            )
        )
        var batches = plan.partition(
            Partition[_BatchRows](count, size_of[BufferLease]())
        )
        var width = Self._batch_bytes(limits)

        def initialize_batch(
            index: Int,
        ) raises MemoryError {bytes, width} -> BufferLease:
            return bytes._memory.allocate_bytes(
                width,
                max(CACHE_LINE_ALIGNMENT, align_of[_Registration[Self.E]]()),
            )

        var batch_pool = batches^.prepare_pool[BufferLease](initialize_batch)
        var rows = plan.partition(
            Partition[_ScopeRows](
                scopes,
                size_of[_ScopeMetadata[Self.E]](),
                max(CACHE_LINE_ALIGNMENT, align_of[_ScopeMetadata[Self.E]]()),
            )
        )

        def initialize_scope(
            index: Int,
        ) raises MemoryError {batch_pool, callbacks, limits} -> _ScopeMetadata[
            Self.E
        ]:
            var batch = batch_pool.try_checkout()
            var pointer = Pointer[UInt8, MutUnsafeUntrackedOrigin](
                unsafe_from_address=batch.value().address()
            )
            var borrowed = BorrowedMemory[MutUnsafeUntrackedOrigin](
                pointer,
                len(batch.value()),
                limits.finalizers,
                size_of[_Registration[Self.E]](),
                max(CACHE_LINE_ALIGNMENT, align_of[_Registration[Self.E]]()),
            )
            var registrations = borrowed^._unsafe_into_memory()
            batch^._unsafe_transfer_to_plan(registrations._unsafe_header)
            var state = _ScopeMetadata[Self.E](
                callbacks.try_clone(), limits.finalizers, callbacks.try_clone()
            )
            state.registration_memory = registrations^
            state.phase = 2
            state.close_started = True
            return state^

        var scope_pool = rows^.prepare_pool[_ScopeMetadata[Self.E]](
            initialize_scope
        )
        return Self(
            scope_pool^, batch_pool^, callbacks.try_clone(), limits, None, None
        )

    def with_cleanup(
        deinit self, var cleanup: PreparedCleanupConfig[Self.E]
    ) -> Self:
        self.cleanup = cleanup^
        return self^

    def with_panic_diagnostics(
        deinit self, var pool: PreparedPanicPool
    ) raises MemoryError -> Self:
        if pool.capacity() < _checked_mul(self.capacity(), 2):
            raise MemoryError(MemoryError.NoSlot)
        self.panic_pool = pool^
        return self^

    def try_clone(self) raises MemoryError -> Self:
        var cleanup: Optional[PreparedCleanupConfig[Self.E]] = None
        var panic: Optional[PreparedPanicPool] = None
        if self.cleanup:
            cleanup = self.cleanup.value().try_clone()
        if self.panic_pool:
            panic = self.panic_pool.value().try_clone()
        return Self(
            self._scopes.try_clone(),
            self._batches.try_clone(),
            self.callbacks.try_clone(),
            self.limits,
            cleanup^,
            panic^,
        )

    def capacity(self) -> Int:
        return self._scopes.usage().capacity

    def active(self) -> Int:
        return self._scopes.usage().active

    def close(self):
        self._scopes.close()

    def reserve_panic(
        self,
    ) raises MemoryError -> Optional[PreparedPanicReservation]:
        if self.panic_pool:
            return self.panic_pool.value().try_reserve()
        return None

    def cleanup_config(
        ref self,
    ) raises MemoryError -> ref[self] PreparedCleanupConfig[Self.E]:
        if not self.cleanup:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        return Pointer[PreparedCleanupConfig[Self.E], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.cleanup.value()))
        )[]

    def checkout(self) raises MemoryError -> PreparedScopeOwner[Self.E]:
        return self.checkout(application=self.callbacks)

    def checkout(
        self, *, application: PreparedMemory
    ) raises MemoryError -> PreparedScopeOwner[Self.E]:
        if self.cleanup:
            self.cleanup.value().validate_frames()
            if self.callbacks.same_backing(self.cleanup.value().frames):
                raise MemoryError(MemoryError.ControlPoolAlias)
        var app = application.try_clone()
        var callbacks = self.callbacks.try_clone()
        var slot = self._scopes.try_checkout()
        if (
            Bool(slot.value().head)
            or Bool(slot.value().children)
            or slot.value().reserved != 0
        ):
            raise MemoryError(MemoryError.Busy)
        if slot.value().registration_memory.value().usage().active != 0:
            raise MemoryError(MemoryError.Busy)
        var old_report: Optional[ScopeFinalization[Self.E]] = None
        if slot.value().report:
            old_report = slot.value().report.take()
        var old_context: Optional[RunContext] = None
        if slot.value().cleanup_context:
            old_context = slot.value().cleanup_context.take()
        slot.value().memory = app^
        slot.value().resource_memory = callbacks^
        slot.value().phase = 0
        slot.value().busy = False
        slot.value().close_started = False
        slot.value().registered = 0
        slot.value().reserved = 0
        slot.value().status = 1
        var owner = ScopeOwner[Self.E](suspending_releases=True)
        owner._metadata = slot^.share()
        owner._metadata_owner = True
        var result = PreparedScopeOwner[Self.E](owner^)
        _ = old_report^
        _ = old_context^
        return result^
