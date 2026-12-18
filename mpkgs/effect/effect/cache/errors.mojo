"""Cache selection failure channels retain their original diagnostic owners."""
from std.utils import Variant
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, FailureReason, Defect
from .shared import SharedValue, PreparedSharedValueReservation
from ..memory.storage import PreparedMemory, MemoryError, SharedErasedLease


struct CacheSelectionError[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[Defect, SharedValue[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(out self, var arm: Variant[Defect, SharedValue[Self.E]]):
        self._arm = arm^

    @staticmethod
    def defect(var value: Defect) -> Self:
        return Self(Variant[Defect, SharedValue[Self.E]](value^))

    @staticmethod
    def capacity(var value: SharedValue[Self.E]) -> Self:
        return Self(Variant[Defect, SharedValue[Self.E]](value^))

    def visit[
        B: Movable & Deinitable,
        D: def(Defect) -> B,
        C: def(SharedValue[Self.E]) -> B,
    ](self, defect: D, capacity: C) -> B:
        if self._arm.isa[Defect]():
            return defect(self._arm[Defect])
        return capacity(self._arm[SharedValue[Self.E]])

    def into_reason(deinit self) -> FailureReason[SharedValue[Self.E]]:
        if self._arm.isa[Defect]():
            return FailureReason[SharedValue[Self.E]].defected(
                self._arm^.unwrap[Defect]()
            )
        return FailureReason[SharedValue[Self.E]].expected(
            self._arm^.unwrap[SharedValue[Self.E]]()
        )

    def exit[
        A: Movable & Deinitable
    ](deinit self) -> Outcome[A, FailureReason[SharedValue[Self.E]]]:
        return Outcome[A, FailureReason[SharedValue[Self.E]]].failure(
            self^.into_reason()
        )


@fieldwise_init
struct _CapturedMemoryMapper[E: Movable & Deinitable](Movable):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], MemoryError
    ) thin -> SharedValue[Self.E]


@fieldwise_init
struct _ErrorAdapter[E: Movable & Deinitable, Mapper: def(MemoryError) -> E](
    Movable, UnsafeAuditedCapture
):
    var mapper: Self.Mapper
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Mapper]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct _TypedMemoryMapper[E: Movable & Deinitable](Movable):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], MemoryError
    ) thin raises MemoryError -> SharedValue[Self.E]


struct CacheMemoryMapper[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Original refusal authority; clones reuse the same admitted controls."""

    var _arm: Variant[
        NoneType,
        def(MemoryError) thin -> SharedValue[Self.E],
        _CapturedMemoryMapper[Self.E],
        _TypedMemoryMapper[Self.E],
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var arm: Variant[
            NoneType,
            def(MemoryError) thin -> SharedValue[Self.E],
            _CapturedMemoryMapper[Self.E],
            _TypedMemoryMapper[Self.E],
        ],
    ):
        self._arm = arm^

    @staticmethod
    def unmapped() -> Self:
        return Self(
            Variant[
                NoneType,
                def(MemoryError) thin -> SharedValue[Self.E],
                _CapturedMemoryMapper[Self.E],
                _TypedMemoryMapper[Self.E],
            ](NoneType())
        )

    @staticmethod
    def functions(mapper: def(MemoryError) thin -> SharedValue[Self.E]) -> Self:
        return Self(
            Variant[
                NoneType,
                def(MemoryError) thin -> SharedValue[Self.E],
                _CapturedMemoryMapper[Self.E],
                _TypedMemoryMapper[Self.E],
            ](mapper)
        )

    @staticmethod
    def captured[
        C: Movable & Deinitable,
        mapper: def(C, MemoryError) thin -> SharedValue[Self.E],
    ](var capture: C, controls: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[C]()
        var owner = controls.reserve[C]().initialize(capture^).erase().share()
        return Self._captured(owner^, Self._invoke[C, mapper])

    @staticmethod
    def _captured(
        var owner: SharedErasedLease,
        invoke: def(
            Pointer[UInt8, MutUnsafeUntrackedOrigin], MemoryError
        ) thin -> SharedValue[Self.E],
    ) -> Self:
        var callback = _CapturedMemoryMapper[Self.E](owner^, invoke)
        return Self(
            Variant[
                NoneType,
                def(MemoryError) thin -> SharedValue[Self.E],
                _CapturedMemoryMapper[Self.E],
                _TypedMemoryMapper[Self.E],
            ](callback^)
        )

    @staticmethod
    def _invoke[
        C: Movable & Deinitable,
        mapper: def(C, MemoryError) thin -> SharedValue[Self.E],
    ](
        capture: Pointer[UInt8, MutUnsafeUntrackedOrigin], error: MemoryError
    ) -> SharedValue[Self.E]:
        return mapper(capture.unsafe_bitcast[C]()[], error)

    @staticmethod
    def from_error[
        Mapper: def(MemoryError) -> Self.E
    ](var mapper: Mapper, controls: PreparedMemory) raises MemoryError -> Self:
        """Publish typed callback results using preadmitted selected-R storage.

        Publication refusal stays an exact memory defect; it never fabricates E
        or invokes the callback before the result cell is admitted.
        """
        require_owned_capture[Mapper]()
        var retained = controls.try_clone()
        var owner = (
            controls.reserve[_ErrorAdapter[Self.E, Mapper]]()
            .initialize(_ErrorAdapter[Self.E, Mapper](mapper^, retained^))
            .erase()
            .share()
        )
        var callback = _TypedMemoryMapper[Self.E](
            owner^, Self._invoke_error[Mapper]
        )
        return Self(
            Variant[
                NoneType,
                def(MemoryError) thin -> SharedValue[Self.E],
                _CapturedMemoryMapper[Self.E],
                _TypedMemoryMapper[Self.E],
            ](callback^)
        )

    @staticmethod
    def _invoke_error[
        Mapper: def(MemoryError) -> Self.E
    ](
        capture: Pointer[UInt8, MutUnsafeUntrackedOrigin], error: MemoryError
    ) raises MemoryError -> SharedValue[Self.E]:
        ref adapter = capture.unsafe_bitcast[_ErrorAdapter[Self.E, Mapper]]()[]
        var reservation = PreparedSharedValueReservation[Self.E](
            adapter.controls
        )
        return reservation^.publish(adapter.mapper(error))

    def is_mapped(self) -> Bool:
        return not self._arm.isa[NoneType]()

    def map(self, error: MemoryError) -> CacheSelectionError[Self.E]:
        if self._arm.isa[NoneType]():
            return CacheSelectionError[Self.E].defect(Defect.from_memory(error))
        if self._arm.isa[def(MemoryError) thin -> SharedValue[Self.E]]():
            return CacheSelectionError[Self.E].capacity(
                self._arm[def(MemoryError) thin -> SharedValue[Self.E]](error)
            )
        if self._arm.isa[_CapturedMemoryMapper[Self.E]]():
            ref callback = self._arm[_CapturedMemoryMapper[Self.E]]
            return CacheSelectionError[Self.E].capacity(
                callback.invoke(callback.owner._unsafe_data(), error)
            )
        ref callback = self._arm[_TypedMemoryMapper[Self.E]]
        try:
            return CacheSelectionError[Self.E].capacity(
                callback.invoke(callback.owner._unsafe_data(), error)
            )
        except publication_error:
            return CacheSelectionError[Self.E].defect(
                Defect.from_memory(publication_error)
            )

    def reason(self, error: MemoryError) -> FailureReason[SharedValue[Self.E]]:
        return self.map(error).into_reason()

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[NoneType]():
            return Self.unmapped()
        if self._arm.isa[def(MemoryError) thin -> SharedValue[Self.E]]():
            return Self.functions(
                self._arm[def(MemoryError) thin -> SharedValue[Self.E]]
            )
        if self._arm.isa[_CapturedMemoryMapper[Self.E]]():
            ref callback = self._arm[_CapturedMemoryMapper[Self.E]]
            return Self._captured(callback.owner.try_clone(), callback.invoke)
        ref callback = self._arm[_TypedMemoryMapper[Self.E]]
        var retained = _TypedMemoryMapper[Self.E](
            callback.owner.try_clone(), callback.invoke
        )
        return Self(
            Variant[
                NoneType,
                def(MemoryError) thin -> SharedValue[Self.E],
                _CapturedMemoryMapper[Self.E],
                _TypedMemoryMapper[Self.E],
            ](retained^)
        )


@fieldwise_init
struct _RefusalFunctions[E: Movable & Deinitable](Movable):
    var memory: def(MemoryError) thin -> SharedValue[Self.E]
    var active: def() thin -> SharedValue[Self.E]


@fieldwise_init
struct _RefusalCapture[E: Movable & Deinitable](Movable):
    var owner: SharedErasedLease
    var memory: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], MemoryError
    ) thin -> SharedValue[Self.E]
    var active: def(Pointer[UInt8, MutUnsafeUntrackedOrigin]) thin -> SharedValue[
        Self.E
    ]


struct PreparedCacheRefusals[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Separate prebuilt physical-memory and active-producer refusal results."""

    var _arm: Variant[_RefusalFunctions[Self.E], _RefusalCapture[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var arm: Variant[_RefusalFunctions[Self.E], _RefusalCapture[Self.E]],
    ):
        self._arm = arm^

    @staticmethod
    def functions(
        memory: def(MemoryError) thin -> SharedValue[Self.E],
        active: def() thin -> SharedValue[Self.E],
    ) -> Self:
        return Self(
            Variant[_RefusalFunctions[Self.E], _RefusalCapture[Self.E]](
                _RefusalFunctions[Self.E](memory, active)
            )
        )

    @staticmethod
    def captured[
        C: Movable & Deinitable,
        memory: def(C, MemoryError) thin -> SharedValue[Self.E],
        active: def(C) thin -> SharedValue[Self.E],
    ](var capture: C, controls: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[C]()
        var owner = controls.reserve[C]().initialize(capture^).erase().share()
        var callbacks = _RefusalCapture[Self.E](
            owner^, Self._memory[C, memory], Self._active[C, active]
        )
        return Self(
            Variant[_RefusalFunctions[Self.E], _RefusalCapture[Self.E]](
                callbacks^
            )
        )

    @staticmethod
    def _memory[
        C: Movable & Deinitable,
        callback: def(C, MemoryError) thin -> SharedValue[Self.E],
    ](
        capture: Pointer[UInt8, MutUnsafeUntrackedOrigin], error: MemoryError
    ) -> SharedValue[Self.E]:
        return callback(capture.unsafe_bitcast[C]()[], error)

    @staticmethod
    def _active[
        C: Movable & Deinitable, callback: def(C) thin -> SharedValue[Self.E]
    ](capture: Pointer[UInt8, MutUnsafeUntrackedOrigin]) -> SharedValue[Self.E]:
        return callback(capture.unsafe_bitcast[C]()[])

    def memory(self, error: MemoryError) -> SharedValue[Self.E]:
        if self._arm.isa[_RefusalFunctions[Self.E]]():
            return self._arm[_RefusalFunctions[Self.E]].memory(error)
        ref callbacks = self._arm[_RefusalCapture[Self.E]]
        return callbacks.memory(callbacks.owner._unsafe_data(), error)

    def active(self) -> SharedValue[Self.E]:
        if self._arm.isa[_RefusalFunctions[Self.E]]():
            return self._arm[_RefusalFunctions[Self.E]].active()
        ref callbacks = self._arm[_RefusalCapture[Self.E]]
        return callbacks.active(callbacks.owner._unsafe_data())

    def memory_mapper(self) raises MemoryError -> CacheMemoryMapper[Self.E]:
        if self._arm.isa[_RefusalFunctions[Self.E]]():
            return CacheMemoryMapper[Self.E].functions(
                self._arm[_RefusalFunctions[Self.E]].memory
            )
        ref callbacks = self._arm[_RefusalCapture[Self.E]]
        return CacheMemoryMapper[Self.E]._captured(
            callbacks.owner.try_clone(), callbacks.memory
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[_RefusalFunctions[Self.E]]():
            ref callbacks = self._arm[_RefusalFunctions[Self.E]]
            return Self.functions(callbacks.memory, callbacks.active)
        ref callbacks = self._arm[_RefusalCapture[Self.E]]
        var retained = _RefusalCapture[Self.E](
            callbacks.owner.try_clone(), callbacks.memory, callbacks.active
        )
        return Self(
            Variant[_RefusalFunctions[Self.E], _RefusalCapture[Self.E]](
                retained^
            )
        )


@fieldwise_init
struct CacheRefusal[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Original retention refusal and the unchanged mapping authority."""

    var error: MemoryError
    var mapper: CacheMemoryMapper[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def resolve(self) -> FailureReason[SharedValue[Self.E]]:
        return self.mapper.reason(self.error)

    def map(self, error: MemoryError) -> CacheSelectionError[Self.E]:
        return self.mapper.map(error)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.error.copy(), self.mapper.try_clone())
