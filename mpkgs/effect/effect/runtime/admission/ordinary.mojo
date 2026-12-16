"""Ordinary admission over the same selected-memory prepared controls."""
from std.sys import size_of
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...concurrent.latch import PreparedLatch
from ...memory.storage import (
    MemoryError,
    MemoryPlan,
    PreparedMemory,
    Partition,
    Reservation,
)
from .capacity import AdmissionCapacity
from .state import _AdmissionState
from .prepared import PreparedProviderAdmission, _AdmissionRegion, _DrainRegion
from .permits import PreparedAdmissionPermit
from .errors import PreparedAdmissionError
from .ordinary_drain import ProviderDrain


@fieldwise_init
struct ProviderAdmissionReservation(Movable, UnsafeAuditedCapture):
    """Admitted header and notification backing before capacity selection."""

    var _record: Reservation[_AdmissionState]
    var _drained: PreparedLatch

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Reservation[_AdmissionState]]()
        require_owned_capture[PreparedLatch]()

    def initialize(
        deinit self, capacity: AdmissionCapacity
    ) -> ProviderAdmission:
        return ProviderAdmission(
            unsafe_prepared=PreparedProviderAdmission._initialize_reserved(
                self._record^, self._drained^, capacity
            )
        )


struct ProviderAdmission(Movable, UnsafeAuditedCapture):
    """Selected-memory admission with fallible retention and explicit shutdown.
    """

    var _prepared: PreparedProviderAdmission

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedProviderAdmission]()

    def __init__(out self, *, var unsafe_prepared: PreparedProviderAdmission):
        """Transfer an already initialized admission generation."""
        self._prepared = unsafe_prepared^

    @staticmethod
    def storage_bytes(listeners: Int) raises MemoryError -> Int:
        return PreparedProviderAdmission.storage_bytes(listeners)

    @staticmethod
    def nested_storage_bytes(listeners: Int) raises MemoryError -> Int:
        return PreparedProviderAdmission.nested_storage_bytes(listeners)

    @staticmethod
    def reserve(
        plan: MemoryPlan, listeners: Int
    ) raises MemoryError -> ProviderAdmissionReservation:
        _ = Self.storage_bytes(listeners)
        var controls = plan.partition(
            Partition[_AdmissionRegion](1, size_of[_AdmissionState]())
        )
        var drains = plan.partition(
            Partition[_DrainRegion](1, PreparedLatch.storage_bytes(listeners))
        )
        var record = controls._memory.reserve[_AdmissionState]()
        var latch = PreparedLatch.prepare(drains._memory, listeners)
        return ProviderAdmissionReservation(record^, latch^)

    @staticmethod
    def reserve(
        memory: PreparedMemory, listeners: Int
    ) raises MemoryError -> ProviderAdmissionReservation:
        var plan = MemoryPlan(
            Self.nested_storage_bytes(listeners), backing=memory
        )
        var reserved = Self.reserve(plan, listeners)
        _ = plan^.seal()
        return reserved^

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: AdmissionCapacity, listeners: Int
    ) raises MemoryError -> Self:
        return Self(
            unsafe_prepared=PreparedProviderAdmission._prepare(
                plan, capacity, listeners
            )
        )

    @staticmethod
    def prepare(
        memory: PreparedMemory, capacity: AdmissionCapacity, listeners: Int
    ) raises MemoryError -> Self:
        return Self(
            unsafe_prepared=PreparedProviderAdmission._prepare(
                memory, capacity, listeners
            )
        )

    @staticmethod
    def try_new(
        memory: PreparedMemory, capacity: AdmissionCapacity, listeners: Int
    ) raises MemoryError -> Self:
        return Self.prepare(memory, capacity, listeners)

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_prepared=self._prepared.try_clone())

    def admit(self) raises PreparedAdmissionError -> PreparedAdmissionPermit:
        return self._prepared.admit()

    def is_open(self) -> Bool:
        return self._prepared.is_open()

    def active(self) -> Int:
        return self._prepared.active()

    def stop(self) raises MemoryError -> ProviderDrain:
        return self.try_stop()

    def stop_now(self):
        """Close admission immediately without reserving a `ProviderDrain` owner.
        """
        self._prepared.stop_now()

    def try_stop(self) raises MemoryError -> ProviderDrain:
        # A refused retain must leave the original generation open.
        var owner = self._prepared._state.try_clone()
        self._prepared.stop_now()
        return ProviderDrain(unsafe_state=owner^)

    def stop_owned(deinit self) -> ProviderDrain:
        var prepared = self._prepared^
        prepared.stop_now()
        return ProviderDrain(unsafe_state=prepared^._into_state())
