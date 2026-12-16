"""Prepared response lifetimes and separate accepted-read/driver authorities."""
from std.sys import size_of
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.defect import PreparedPanicPool, PreparedUtf8DiagnosticPool
from effect.memory.storage import (
    MemoryPlan,
    PreparedMemory,
    Partition,
    SlotPool,
    SharedSlot,
    MemoryError,
    _checked_add,
    _checked_mul,
)
from effect.runtime.cancellation import PreparedCancellationPool
from effect.http.body import HttpBodyMemory
from effect.http.headers import HttpHeadersMemory


@fieldwise_init
struct HttpResponseMemoryCapacity(ImplicitlyCopyable):
    var responses: Int
    var concurrent_reads: Int
    var drain_listeners: Int
    var cancellation_listeners: Int

    def validate(self) raises MemoryError:
        if (
            self.responses < 0
            or self.concurrent_reads <= 0
            or self.drain_listeners < 0
            or self.cancellation_listeners < 0
        ):
            raise MemoryError(MemoryError.InvalidRange)


# Compatibility names retain the existing HTTP surface over generic controls.
from effect.runtime.admission.prepared import PreparedProviderAdmission
from effect.runtime.admission.permits import (
    PreparedAdmissionPermit as HttpAdmissionPermit,
)
from effect.runtime.admission.permits import (
    PreparedCapacityPermit as HttpCapacityPermit,
)
from effect.runtime.admission.permits import (
    PreparedDriverPermit as HttpDriverPermit,
)
from effect.runtime.admission.drain import (
    PreparedProviderDrain as HttpProviderDrain,
)


struct _ResponseReadsRegion:
    pass


@fieldwise_init
struct HttpReadAdmission(Movable, UnsafeAuditedCapture):
    var _control: PreparedProviderAdmission

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedProviderAdmission]()

    @staticmethod
    def storage_bytes(listeners: Int) raises MemoryError -> Int:
        return PreparedProviderAdmission.storage_bytes(listeners)

    @staticmethod
    def prepare(
        plan: MemoryPlan, maximum: Int, listeners: Int
    ) raises MemoryError -> Self:
        return Self(PreparedProviderAdmission.prepare(plan, maximum, listeners))

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._control.try_clone())

    def reset_idle(mut self) raises MemoryError:
        self._control.reset_idle()

    def admit(self) raises MemoryError -> HttpAdmissionPermit:
        try:
            return self._control.admit()
        except error:
            raise error.to_memory_error()

    def stop_now(self):
        self._control.stop_now()

    def active(self) -> Int:
        return self._control.active()

    def is_open(self) -> Bool:
        return self._control.is_open()

    def admit_drain(self) raises MemoryError -> HttpProviderDrain:
        return self._control.admit_drain()


@fieldwise_init
struct HttpResponseMemory(Movable, UnsafeAuditedCapture):
    var bodies: HttpBodyMemory
    var reads: SlotPool[HttpReadAdmission]
    var lifetimes: PreparedCancellationPool
    var headers: HttpHeadersMemory
    var panics: PreparedPanicPool
    var utf8: PreparedUtf8DiagnosticPool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def storage_bytes(
        capacity: HttpResponseMemoryCapacity,
    ) raises MemoryError -> Int:
        capacity.validate()
        var reads = PreparedMemory.storage_bytes(
            capacity.responses, size_of[HttpReadAdmission]()
        )
        reads = _checked_add(
            reads,
            _checked_mul(
                capacity.responses,
                HttpReadAdmission.storage_bytes(capacity.drain_listeners),
            ),
        )
        return _checked_add(
            reads,
            PreparedCancellationPool.storage_bytes(
                capacity.responses, capacity.cancellation_listeners
            ),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: HttpResponseMemoryCapacity,
        headers: HttpHeadersMemory,
        panics: PreparedPanicPool,
        utf8: PreparedUtf8DiagnosticPool,
        bodies: HttpBodyMemory,
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(capacity)
        var rows = plan.partition(
            Partition[_ResponseReadsRegion](
                capacity.responses, size_of[HttpReadAdmission]()
            )
        )

        def initialize(
            index: Int,
        ) raises MemoryError {plan, capacity} -> HttpReadAdmission:
            return HttpReadAdmission.prepare(
                plan, capacity.concurrent_reads, capacity.drain_listeners
            )

        var reads = rows^.prepare_pool[HttpReadAdmission](initialize)
        var lifetimes = PreparedCancellationPool.prepare(
            plan, capacity.responses, capacity.cancellation_listeners
        )
        return Self(
            bodies.try_clone(),
            reads^,
            lifetimes^,
            headers.try_clone(),
            panics.try_clone(),
            utf8.try_clone(),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.bodies.try_clone(),
            self.reads.try_clone(),
            self.lifetimes.try_clone(),
            self.headers.try_clone(),
            self.panics.try_clone(),
            self.utf8.try_clone(),
        )
