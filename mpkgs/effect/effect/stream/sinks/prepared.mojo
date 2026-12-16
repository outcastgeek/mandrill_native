"""Reusable accumulator slots for native asynchronous borrowed-source folds."""
from std.builtin._coroutine import _suspend_async
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Exit
from ...core.outcome import FailureReason, Defect, LibraryDefect
from ...memory.layout import MemoryLayout
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryError,
    MemoryPlan,
    MemoryUsage,
    Partition,
    PreparedMemory,
    Region,
    SlotPool,
    PoolLease,
    _validate_alignment,
)
from ...runtime.poll import RunContext
from ...runtime.wake import _schedule_resume
from ..pull import PreparedStream, PreparedStreamPull


struct _FoldCells[S: Movable & Deinitable]:
    pass


struct PreparedFoldPool[S: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Preinitialized empty cells; each checkout owns one actual accumulator."""

    var _slots: SlotPool[Optional[Self.S]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[SlotPool[Optional[Self.S]]]()

    def __init__(out self, *, var unsafe_slots: SlotPool[Optional[Self.S]]):
        """Unsafe: every idle cell must be empty and exclusively pooled."""
        require_owned_capture[Self.S]()
        self._slots = unsafe_slots^

    @staticmethod
    def layout() -> MemoryLayout:
        return MemoryLayout.of[Optional[Self.S]]()

    @staticmethod
    def storage_bytes(
        folds: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        _validate_alignment(alignment, Self.layout().alignment())
        return PreparedMemory.storage_bytes(
            folds,
            Self.layout().size(),
            alignment,
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        folds: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Self:
        require_owned_capture[Self.S]()
        var layout = Self.layout()
        _validate_alignment(alignment, layout.alignment())
        var cells = plan.partition(
            Partition[_FoldCells[Self.S]](
                folds, layout.size(), alignment=alignment
            )
        )
        return Self.prepare(cells^)

    @staticmethod
    def prepare[
        Tag: AnyType
    ](var cells: Region[Tag]) raises MemoryError -> Self:
        require_owned_capture[Self.S]()

        def empty(index: Int) raises MemoryError -> Optional[Self.S]:
            return None

        return Self(unsafe_slots=cells^.prepare_pool[Optional[Self.S]](empty))

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_slots=self._slots.try_clone())

    def usage(self) -> MemoryUsage:
        return self._slots.usage()


struct PreparedFoldValue[S: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Completed state owns its pool lease until destruction or extraction."""

    var _state: Optional[PoolLease[Optional[Self.S]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[PoolLease[Optional[Self.S]]]()

    def __init__(
        out self,
        *,
        var unsafe_state: PoolLease[Optional[Self.S]],
        var value: Self.S,
    ):
        """Unsafe: transfer one exclusive empty cell from PreparedFoldPool."""
        require_owned_capture[Self.S]()
        unsafe_state.value() = value^
        self._state = unsafe_state^

    def __deinit__(deinit self):
        if case .some(ref state) = self._state:
            state.value() = None

    def value(ref self) -> ref[self] Self.S:
        # The exclusive lease keeps initialized S alive for this owner borrow.
        var pointer = Pointer(to=self._state.value().value().value())
        return Pointer[Self.S, origin_of(self)](
            unsafe_from_address=Int(pointer)
        )[]

    def with_value[
        B: Movable, Inspect: def(Self.S) -> B
    ](self, inspect: Inspect) -> B:
        return inspect(self._state.value().value().value())

    def into_value(deinit self) -> Self.S:
        """Extract S, empty the cell, then return the physical lease."""
        var state = self._state.take()
        var value = state.value().take()
        _ = state^
        return value^


struct _PreparedFold[
    P: PreparedStreamPull,
    S: Movable & Deinitable,
    Initial: def() -> S,
    Step: def(mut S, var P.Item) -> Exit[NoneType, P.Error],
    Capacity: def(MemoryError) -> P.Error,
    source_origin: MutOrigin,
    context_origin: MutOrigin,
    pool_origin: ImmOrigin,
](Movable):
    # These checked origins confine the awaitable to its borrowed source/run.
    # It deliberately supplies no ownership-audit escape for stored Effects.
    var source: Pointer[PreparedStream[Self.P], Self.source_origin]
    var context: Pointer[RunContext, Self.context_origin]
    var pool: Pointer[PreparedFoldPool[Self.S], Self.pool_origin]
    var initial: Optional[Self.Initial]
    var step: Self.Step
    var on_capacity: Self.Capacity
    var output: Optional[PreparedFoldValue[Self.S]]
    var done: Bool

    def __init__(
        out self,
        source: Pointer[PreparedStream[Self.P], Self.source_origin],
        context: Pointer[RunContext, Self.context_origin],
        pool: Pointer[PreparedFoldPool[Self.S], Self.pool_origin],
        var initial: Self.Initial,
        var step: Self.Step,
        var on_capacity: Self.Capacity,
    ):
        self.source = source
        self.context = context
        self.pool = pool
        self.initial = initial^
        self.step = step^
        self.on_capacity = on_capacity^
        self.output = None
        self.done = False

    def poll(
        mut self,
    ) -> Optional[Exit[PreparedFoldValue[Self.S], Self.P.Error]]:
        comptime Result = Exit[PreparedFoldValue[Self.S], Self.P.Error]
        if self.done:
            return None
        if not self.output:
            var state: PoolLease[Optional[Self.S]]
            try:
                state = self.pool[]._slots.try_checkout()
            except error:
                self.done = True
                self.initial = None
                return Result.failure(
                    FailureReason[Self.P.Error].expected(
                        self.on_capacity(error)
                    )
                )
            var initial = self.initial.take()
            self.output = PreparedFoldValue[Self.S](
                unsafe_state=state^, value=initial()
            )
        var next_item = self.source[].poll_next(self.context[])
        if not next_item:
            return None
        try:
            var item = next_item.take().take()
            if not item:
                self.done = True
                return Result.success(self.output.take())
            var stepped = self.step(self.output.value().value(), item.take())
            _ = stepped^.take()
            return None
        except reason:
            self.done = True
            self.output = None
            return Result.failure(reason^)

    @inline(.always)
    def __await__(mut self) -> Exit[PreparedFoldValue[Self.S], Self.P.Error]:
        if self.done:
            return Exit[PreparedFoldValue[Self.S], Self.P.Error].failure(
                FailureReason[Self.P.Error].defected(
                    Defect.library(LibraryDefect.FiberOutcomeConsumed)
                )
            )
        while True:
            self.context[]._wake_armed = False
            if case .some(var result) = self.poll():
                return result^
            if self.context[]._wake_armed and self.context[]._wake:
                _ = __await self.context[]._wake.value()
            else:
                _suspend_async(_schedule_resume)


def fold_prepared_stream[
    P: PreparedStreamPull,
    S: Movable & Deinitable,
    Initial: def() -> S,
    Step: def(mut S, var P.Item) -> Exit[NoneType, P.Error],
    Capacity: def(MemoryError) -> P.Error,
](
    mut source: PreparedStream[P],
    pool: PreparedFoldPool[S],
    mut context: RunContext,
    var initial: Initial,
    var step: Step,
    var on_capacity: Capacity,
) -> _PreparedFold[
    P,
    S,
    Initial,
    Step,
    Capacity,
    origin_of(source),
    origin_of(context),
    origin_of(pool),
]:
    """Build a cold borrowed awaitable; admit before initializer or first pull.

    The caller owns source/context/pool through await. Accumulator checkout
    refusal maps once during the first poll, before initializer or source work.
    """
    require_owned_capture[S]()
    require_owned_capture[P]()
    require_owned_capture[P.Item]()
    require_owned_capture[P.Error]()
    return _PreparedFold[
        P,
        S,
        Initial,
        Step,
        Capacity,
        origin_of(source),
        origin_of(context),
        origin_of(pool),
    ](
        Pointer(to=source),
        Pointer(to=context),
        Pointer(to=pool),
        initial^,
        step^,
        on_capacity^,
    )
