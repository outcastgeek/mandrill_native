"""Atomic fixed-vector quotas retained with actual R-funded resource owners."""
from std.atomic import Atomic
from std.memory import ImmPointer, Pointer
from std.utils import Variant
from std.utils.lock import BlockingSpinLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from .storage import PreparedMemory, MemoryError, SharedSlot


@fieldwise_init
struct _Bytes(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Slots(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Frames(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Finalizers(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Children(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _OutputFrames(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Connections(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Streams(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _DependencySlots(ImplicitlyCopyable):
    pass


comptime _Units = Variant[
    _Bytes,
    _Slots,
    _Frames,
    _Finalizers,
    _Children,
    _OutputFrames,
    _Connections,
    _Streams,
    _DependencySlots,
]


@fieldwise_init
struct CapacityUnit(Equatable, ImplicitlyCopyable, Writable):
    var _arm: _Units
    comptime Bytes = Self(_Units(_Bytes()))
    comptime Slots = Self(_Units(_Slots()))
    comptime Frames = Self(_Units(_Frames()))
    comptime Finalizers = Self(_Units(_Finalizers()))
    comptime Children = Self(_Units(_Children()))
    comptime OutputFrames = Self(_Units(_OutputFrames()))
    comptime Connections = Self(_Units(_Connections()))
    comptime Streams = Self(_Units(_Streams()))
    comptime DependencySlots = Self(_Units(_DependencySlots()))

    def code(self) -> Int:
        if self._arm.isa[_Bytes]():
            return 0
        if self._arm.isa[_Slots]():
            return 1
        if self._arm.isa[_Frames]():
            return 2
        if self._arm.isa[_Finalizers]():
            return 3
        if self._arm.isa[_Children]():
            return 4
        if self._arm.isa[_OutputFrames]():
            return 5
        if self._arm.isa[_Connections]():
            return 6
        if self._arm.isa[_Streams]():
            return 7
        return 8

    def __eq__(self, other: Self) -> Bool:
        return self.code() == other.code()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.code())


@fieldwise_init
struct ResourceCapacity(ImplicitlyCopyable):
    var unit: CapacityUnit
    var work: UInt
    var control: UInt


@fieldwise_init
struct AdmissionUsage[N: Int](Copyable, Movable):
    var capacities: Array[ResourceCapacity, Self.N]
    var available_work: Array[UInt, Self.N]
    var available_control: Array[UInt, Self.N]
    var closed: Bool
    var high_water_work: Array[UInt, Self.N]
    var high_water_control: Array[UInt, Self.N]
    var rejected_work: UInt64
    var rejected_control: UInt64


struct _State[N: Int](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var capacities: Array[ResourceCapacity, Self.N]
    var work: Array[UInt, Self.N]
    var control: Array[UInt, Self.N]
    var closed: Bool
    var peak_work: Array[UInt, Self.N]
    var peak_control: Array[UInt, Self.N]
    var rejected_work: Atomic[UInt64]
    var rejected_control: Atomic[UInt64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Fixed arrays and stock atomic/lock state own no borrowed payloads.
        pass

    def __init__(out self, capacities: Array[ResourceCapacity, Self.N]):
        self.gate = BlockingSpinLock()
        self.capacities = capacities.copy()
        self.work = Array[UInt, Self.N](fill=0)
        self.control = Array[UInt, Self.N](fill=0)
        self.peak_work = Array[UInt, Self.N](fill=0)
        self.peak_control = Array[UInt, Self.N](fill=0)
        self.closed = False
        self.rejected_work = Atomic[UInt64](0)
        self.rejected_control = Atomic[UInt64](0)
        for index in range(Self.N):
            self.work[index] = capacities[index].work
            self.control[index] = capacities[index].control


struct _Guard[N: Int, origin: ImmOrigin](Movable):
    var owner: ImmPointer[SharedSlot[_State[Self.N]], Self.origin]
    var accepted: Bool
    var token: Int

    def __init__(
        out self,
        owner: ImmPointer[SharedSlot[_State[Self.N]], Self.origin],
        try_only: Bool = False,
    ):
        self.owner = owner
        var marker = 0
        var key = Int(Pointer(to=marker)) | 1
        self.token = key
        var state = owner[]._unsafe_mut_pointer()
        if try_only:
            var expected = Int64(BlockingSpinLock.unlocked)
            self.accepted = state[].gate.counter.compare_exchange[
                success_ordering=.acquire, failure_ordering=.relaxed
            ](expected, Int64(key))
        else:
            state[].gate.lock(key)
            self.accepted = True

    def __deinit__(deinit self):
        if self.accepted:
            var state = self.owner[]._unsafe_mut_pointer()
            _ = state[].gate.unlock(self.token)
        _ = self.owner[]._unsafe_index


def _restore[
    N: Int
](
    owner: SharedSlot[_State[N]],
    mut work: Array[UInt, N],
    mut control: Array[UInt, N],
):
    var gate = _Guard(Pointer(to=owner))
    var state = owner._unsafe_mut_pointer()
    for index in range(N):
        state[].work[index] += work[index]
        state[].control[index] += control[index]
        work[index] = 0
        control[index] = 0
    _ = gate^
    _ = owner


def _reject[N: Int](owner: SharedSlot[_State[N]], control: Bool):
    var state = owner._unsafe_mut_pointer()
    if control:
        var previous = state[].rejected_control.load()
        while previous != UInt64.max:
            if state[].rejected_control.compare_exchange(
                previous, previous + 1
            ):
                break
    else:
        var previous = state[].rejected_work.load()
        while previous != UInt64.max:
            if state[].rejected_work.compare_exchange(previous, previous + 1):
                break
    _ = owner


def _capacity(
    resource: Int, requested: UInt, available: UInt, control: Bool
) -> MemoryError:
    return MemoryError(
        MemoryError.CapacityExceeded,
        Int(requested),
        Int(available),
        resource=resource,
        control=control,
    )


@fieldwise_init
struct Admission[N: Int](Movable, UnsafeAuditedCapture):
    var _state: SharedSlot[_State[Self.N]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def prepare(
        memory: PreparedMemory, capacities: Array[ResourceCapacity, Self.N]
    ) raises MemoryError -> Self:
        return Self(
            memory.reserve[_State[Self.N]]()
            .initialize(_State[Self.N](capacities))
            .share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def capacities(self) -> Array[ResourceCapacity, Self.N]:
        return self._state.value().capacities.copy()

    def _reserve(
        self,
        work: Array[UInt, Self.N],
        control: Array[UInt, Self.N],
        control_only: Bool,
    ) raises MemoryError -> AdmissionBundle[Self.N]:
        try:
            var owner = self._state.try_clone()
            var gate = _Guard(Pointer(to=self._state), True)
            if not gate.accepted:
                raise MemoryError(MemoryError.Busy)
            var state = self._state._unsafe_mut_pointer()
            if state[].closed and not control_only:
                raise MemoryError(MemoryError.Closed)
            for index in range(Self.N):
                if work[index] > state[].work[index]:
                    raise _capacity(
                        index, work[index], state[].work[index], False
                    )
            for index in range(Self.N):
                if control[index] > state[].control[index]:
                    raise _capacity(
                        index, control[index], state[].control[index], True
                    )
            for index in range(Self.N):
                state[].work[index] -= work[index]
                state[].control[index] -= control[index]
                state[].peak_work[index] = max(
                    state[].peak_work[index],
                    state[].capacities[index].work - state[].work[index],
                )
                state[].peak_control[index] = max(
                    state[].peak_control[index],
                    state[].capacities[index].control - state[].control[index],
                )
            _ = gate^
            return AdmissionBundle[Self.N](
                unsafe_state=owner^,
                unsafe_work=work.copy(),
                unsafe_control=control.copy(),
            )
        except error:
            _reject(self._state, control_only)
            raise error^

    def reserve(
        self, work: Array[UInt, Self.N], control: Array[UInt, Self.N]
    ) raises MemoryError -> AdmissionBundle[Self.N]:
        return self._reserve(work, control, False)

    def reserve_control(
        self, control: Array[UInt, Self.N]
    ) raises MemoryError -> AdmissionBundle[Self.N]:
        return self._reserve(Array[UInt, Self.N](fill=0), control, True)

    def reserve_backed[
        A: Movable & Deinitable, Acquire: def() raises MemoryError -> A
    ](
        self,
        work: Array[UInt, Self.N],
        control: Array[UInt, Self.N],
        acquire: Acquire,
    ) raises MemoryError -> BackedAdmission[Self.N, A]:
        var owner = acquire()
        var bundle = self.reserve(work, control)
        return BackedAdmission[Self.N, A](owner^, bundle^)

    def reserve_control_backed[
        A: Movable & Deinitable, Acquire: def() raises MemoryError -> A
    ](
        self, control: Array[UInt, Self.N], acquire: Acquire
    ) raises MemoryError -> BackedAdmission[Self.N, A]:
        var owner = acquire()
        var bundle = self.reserve_control(control)
        return BackedAdmission[Self.N, A](owner^, bundle^)

    def close(self):
        var gate = _Guard(Pointer(to=self._state))
        self._state._unsafe_mut_pointer()[].closed = True
        _ = gate^

    def usage(self) -> AdmissionUsage[Self.N]:
        var gate = _Guard(Pointer(to=self._state))
        ref state = self._state.value()
        var usage = AdmissionUsage[Self.N](
            state.capacities.copy(),
            state.work.copy(),
            state.control.copy(),
            state.closed,
            state.peak_work.copy(),
            state.peak_control.copy(),
            state.rejected_work.load(),
            state.rejected_control.load(),
        )
        _ = gate^
        return usage^


struct AdmissionBundle[N: Int](Movable, UnsafeAuditedCapture):
    var _state: SharedSlot[_State[Self.N]]
    var _work: Array[UInt, Self.N]
    var _control: Array[UInt, Self.N]

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_State[Self.N]],
        var unsafe_work: Array[UInt, Self.N],
        var unsafe_control: Array[UInt, Self.N],
    ):
        """Unsafe: these exact counts were already committed to this owner."""
        self._state = unsafe_state^
        self._work = unsafe_work^
        self._control = unsafe_control^

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def work(self) -> Array[UInt, Self.N]:
        return self._work.copy()

    def control(self) -> Array[UInt, Self.N]:
        return self._control.copy()

    def split(
        mut self, work: Array[UInt, Self.N], control: Array[UInt, Self.N]
    ) raises MemoryError -> Self:
        for index in range(Self.N):
            if work[index] > self._work[index]:
                raise _capacity(index, work[index], self._work[index], False)
        for index in range(Self.N):
            if control[index] > self._control[index]:
                raise _capacity(
                    index, control[index], self._control[index], True
                )
        var owner = self._state.try_clone()
        for index in range(Self.N):
            self._work[index] -= work[index]
            self._control[index] -= control[index]
        return Self(
            unsafe_state=owner^,
            unsafe_work=work.copy(),
            unsafe_control=control.copy(),
        )

    def release_work(mut self):
        var control = Array[UInt, Self.N](fill=0)
        _restore(self._state, self._work, control)

    def __deinit__(deinit self):
        _restore(self._state, self._work, self._control)


@fieldwise_init
struct BackedAdmission[N: Int, A: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _owner: Self.A
    var _bundle: AdmissionBundle[Self.N]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()

    def owner(self) -> ref[self] Self.A:
        return self._owner

    def work(self) -> Array[UInt, Self.N]:
        return self._bundle.work()

    def control(self) -> Array[UInt, Self.N]:
        return self._bundle.control()

    def __deinit__(deinit self):
        # Actual backing retires before its admission counters become available.
        _ = self._owner^
        _ = self._bundle^
