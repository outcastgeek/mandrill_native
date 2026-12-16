"""Cold scoped openers and effectful readers over the existing Effect kernel.

Factories receive the caller's scope and establish their resource boundary there.
A reader retains cursor/services, never a borrowed environment. Each pull runs
its Effect in the consumer's R; no nested executor or retained copy of R exists.
"""
from std.builtin.rebind import rebind, rebind_var
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
    Reservation,
    SlotLease,
)
from ..memory.buffer import PreparedValues
from ..scope.shared import SharedScope


struct Chunk[A: Movable & Deinitable](Movable, Sized, UnsafeAuditedCapture):
    """An inline item, an owning batch, or End; an empty batch is not End."""

    var _kind: Int
    var _one: Optional[Self.A]
    var _values: Optional[PreparedValues[Self.A]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()

    def __init__(
        out self,
        *,
        kind: Int,
        var one: Optional[Self.A],
        var values: Optional[PreparedValues[Self.A]],
    ):
        self._kind = kind
        self._one = one^
        self._values = values^

    @staticmethod
    def one(var value: Self.A) -> Self:
        return Self(kind=1, one=value^, values=None)

    @staticmethod
    def values(var values: PreparedValues[Self.A]) -> Self:
        return Self(kind=2, one=None, values=values^)

    @staticmethod
    def end() -> Self:
        return Self(kind=3, one=None, values=None)

    @staticmethod
    def One(var value: Self.A) -> Self:
        return Self.one(value^)

    @staticmethod
    def Values(var values: PreparedValues[Self.A]) -> Self:
        return Self.values(values^)

    @staticmethod
    def End() -> Self:
        return Self.end()

    def is_end(self) -> Bool:
        return self._kind == 3

    def __len__(self) -> Int:
        if self._kind == 1:
            return Int(Bool(self._one))
        if self._kind == 2:
            return len(self._values.value())
        return 0

    def take_next(mut self) -> Optional[Self.A]:
        if self._kind == 1:
            if self._one:
                return self._one.take()
            return None
        if self._kind == 2:
            return self._values.value().pop_front()
        return None

    def into_iter(deinit self) -> ChunkIntoIter[Self.A]:
        return ChunkIntoIter[Self.A](self^)


@fieldwise_init
struct ChunkIntoIter[A: Movable & Deinitable](
    Iterator, Movable, Sized, UnsafeAuditedCapture
):
    """Allocation-free owned iterator preserving inline and batch chunk storage.
    """

    comptime Element = Self.A
    var _chunk: Chunk[Self.A]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()

    def __len__(self) -> Int:
        return len(self._chunk)

    def next(mut self) -> Optional[Self.A]:
        return self._chunk.take_next()

    def __next__(mut self) raises StopIteration -> Self.A:
        if case .some(var item) = self.next():
            return item^
        raise StopIteration()


trait EffectStreamReader(Deinitable, Movable):
    comptime Item: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Environment: HasMemory

    def read(
        self, construction: EffectConstruction[Self.Error, Self.Environment]
    ) -> Effect[Chunk[Self.Item], Self.Error, Self.Environment]:
        ...

    def close(
        self, construction: EffectConstruction[Self.Error, Self.Environment]
    ) -> Effect[NoneType, Self.Error, Self.Environment]:
        ...


struct StreamReader[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var _pull: Effect[Chunk[Self.A], Self.E, Self.R]
    var _close: Effect[NoneType, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        *,
        var unsafe_pull: Effect[Chunk[Self.A], Self.E, Self.R],
        var unsafe_close: Effect[NoneType, Self.E, Self.R],
    ):
        self._pull = unsafe_pull^
        self._close = unsafe_close^

    @staticmethod
    def new(
        var pull: Effect[Chunk[Self.A], Self.E, Self.R],
        var close: Effect[NoneType, Self.E, Self.R],
        construction: EffectConstruction[Self.E, Self.R],
    ) raises MemoryError -> Self:
        Self.audit_capture()
        if pull._refusal:
            raise pull._refusal.value().copy()
        if close._refusal:
            raise close._refusal.value().copy()
        var memory = construction.memory().try_clone()
        _ = pull.try_clone_recipe(memory)
        _ = close.try_clone_recipe(memory)
        return Self(unsafe_pull=pull^, unsafe_close=close^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_pull=self._pull.try_clone_shared(),
            unsafe_close=self._close.try_clone_shared(),
        )

    def pull(self) -> Effect[Chunk[Self.A], Self.E, Self.R]:
        try:
            return self._pull.try_clone_shared()
        except error:
            return Effect[Chunk[Self.A], Self.E, Self.R].refused(
                error^, self._pull._on_memory
            )

    def read(
        self, construction: EffectConstruction[Self.E, Self.R]
    ) -> Effect[Chunk[Self.A], Self.E, Self.R]:
        # The already assembled reader keeps its original construction policy.
        return self.pull()

    def close(self) -> Effect[NoneType, Self.E, Self.R]:
        try:
            return self._close.try_clone_shared()
        except error:
            return Effect[NoneType, Self.E, Self.R].refused(
                error^, self._close._on_memory
            )

    def close_with(
        self, construction: EffectConstruction[Self.E, Self.R]
    ) -> Effect[NoneType, Self.E, Self.R]:
        return self.close()


struct _ReaderCell[P: EffectStreamReader](Movable, UnsafeAuditedCapture):
    var reservation: Optional[Reservation[Self.P]]
    var source: Optional[SlotLease[Self.P]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()

    def __init__(out self, var reservation: Reservation[Self.P]):
        self.reservation = reservation^
        self.source = None


@fieldwise_init
struct _Call[P: EffectStreamReader, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var cell: SharedSlot[_ReaderCell[Self.P]]
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.E]()


def _unit[
    E: Movable & Deinitable, R: HasMemory
](capture: NoneType, mut env: R) -> Outcome[NoneType, E]:
    return .success(None)


def _read[
    P: EffectStreamReader,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    closing: Bool,
](call: _Call[P, E, R], var ready: NoneType, mut env: R) -> Effect[
    NoneType if closing else Chunk[A], E, R
]:
    comptime assert (
        P.Item == A and P.Error == E and P.Environment == R
    ), "stream reader item, error and environment roles must match"
    comptime Output = NoneType if closing else Chunk[A]
    ref source = call.cell.value().source.value().value()
    comptime if closing:
        return rebind_var[Effect[Output, E, R]](
            source.close(
                rebind[EffectConstruction[P.Error, P.Environment]](
                    call.construction
                )
            )
        )
    else:
        return rebind_var[Effect[Output, E, R]](
            source.read(
                rebind[EffectConstruction[P.Error, P.Environment]](
                    call.construction
                )
            )
        )


struct _Attempt[
    P: EffectStreamReader,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var capture: SharedErasedLease
    var scope: Optional[SharedScope[Self.E]]
    var construction: EffectConstruction[Self.E, Self.R]
    var cell: SharedSlot[_ReaderCell[Self.P]]
    var reader: Optional[StreamReader[Self.A, Self.E, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var capture: SharedErasedLease,
        var scope: SharedScope[Self.E],
        var construction: EffectConstruction[Self.E, Self.R],
        var cell: SharedSlot[_ReaderCell[Self.P]],
        var reader: StreamReader[Self.A, Self.E, Self.R],
    ):
        self.capture = capture^
        self.scope = scope^
        self.construction = construction^
        self.cell = cell^
        self.reader = reader^


def _invoke[
    P: EffectStreamReader,
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    make: def(C, var SharedScope[E], EffectConstruction[E, R]) thin -> Effect[
        P, E, R
    ],
](
    owner: SharedSlot[_Attempt[P, A, E, R]], var ready: NoneType, mut env: R
) -> Effect[P, E, R]:
    var pointer = owner._unsafe_mut_pointer()
    ref captured = pointer[].capture._unsafe_data().unsafe_bitcast[C]()[]
    return make(captured, pointer[].scope.take(), pointer[].construction)


def _publish[
    P: EffectStreamReader,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](owner: SharedSlot[_Attempt[P, A, E, R]], var source: P) -> StreamReader[
    A, E, R
]:
    var pointer = owner._unsafe_mut_pointer()
    var cell = pointer[].cell._unsafe_mut_pointer()
    cell[].source = cell[].reservation.take().initialize(source^)
    return pointer[].reader.take()


def _open_factory[
    P: EffectStreamReader,
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    make: def(C, var SharedScope[E], EffectConstruction[E, R]) thin -> Effect[
        P, E, R
    ],
](
    var capture: SharedErasedLease,
    var scope: SharedScope[E],
    construction: EffectConstruction[E, R],
) -> Effect[StreamReader[A, E, R], E, R]:
    comptime Result = Effect[StreamReader[A, E, R], E, R]
    comptime assert (
        P.Item == A and P.Error == E and P.Environment == R
    ), "stream reader item, error and environment roles must match"
    require_owned_capture[P]()
    require_owned_capture[C]()
    try:
        var source = construction.memory().reserve[P]()
        var cell = (
            construction.memory()
            .reserve[_ReaderCell[P]]()
            .initialize(_ReaderCell[P](source^))
            .share()
        )
        var pulling = Effect[NoneType, E, R]._leaf_with_storage[
            NoneType, _unit[E, R]
        ](construction, None)
        var pull = pulling^.flat_map_with_storage[
            _Call[P, E, R], Chunk[A], _read[P, A, E, R, False]
        ](
            construction,
            _Call[P, E, R](cell.try_clone(), construction.try_clone()),
        )
        var closing = Effect[NoneType, E, R]._leaf_with_storage[
            NoneType, _unit[E, R]
        ](construction, None)
        var close = closing^.flat_map_with_storage[
            _Call[P, E, R], NoneType, _read[P, A, E, R, True]
        ](
            construction,
            _Call[P, E, R](cell.try_clone(), construction.try_clone()),
        )
        var reader = StreamReader[A, E, R].new(pull^, close^, construction)
        var attempt = (
            construction.memory()
            .reserve[_Attempt[P, A, E, R]]()
            .initialize(
                _Attempt[P, A, E, R](
                    capture^, scope^, construction.try_clone(), cell^, reader^
                )
            )
            .share()
        )
        var seed = Effect[NoneType, E, R]._leaf_with_storage[
            NoneType, _unit[E, R]
        ](construction, None)
        var made = seed^.flat_map_with_storage[
            SharedSlot[_Attempt[P, A, E, R]], P, _invoke[P, C, A, E, R, make]
        ](construction, attempt.try_clone())
        return made^.map_with_storage[
            SharedSlot[_Attempt[P, A, E, R]],
            StreamReader[A, E, R],
            _publish[P, A, E, R],
        ](construction, attempt^)
    except error:
        return Result.construction_refused(construction, error^)


@fieldwise_init
struct _OpenRequest[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var owner: SharedErasedLease
    var scope: SharedScope[Self.E]
    var construction: EffectConstruction[Self.E, Self.R]
    var invoke: def(
        var SharedErasedLease,
        var SharedScope[Self.E],
        EffectConstruction[Self.E, Self.R],
    ) thin -> Effect[StreamReader[Self.A, Self.E, Self.R], Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _deferred_open[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](request: _OpenRequest[A, E, R], var ready: NoneType, mut env: R) -> Effect[
    StreamReader[A, E, R], E, R
]:
    try:
        return request.invoke(
            request.owner.try_clone(),
            request.scope.try_clone(),
            request.construction,
        )
    except error:
        return Effect[StreamReader[A, E, R], E, R].construction_refused(
            request.construction, error^
        )


struct Stream[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var _owner: Optional[SharedErasedLease]
    var _open: Optional[
        def(
            var SharedErasedLease,
            var SharedScope[Self.E],
            EffectConstruction[Self.E, Self.R],
        ) thin -> Effect[StreamReader[Self.A, Self.E, Self.R], Self.E, Self.R]
    ]
    var _construction: Optional[EffectConstruction[Self.E, Self.R]]
    var _refusal: Optional[MemoryError]
    var _mapper: def(MemoryError) thin -> Self.E

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        *,
        var owner: Optional[SharedErasedLease],
        open: Optional[
            def(
                var SharedErasedLease,
                var SharedScope[Self.E],
                EffectConstruction[Self.E, Self.R],
            ) thin -> Effect[
                StreamReader[Self.A, Self.E, Self.R], Self.E, Self.R
            ]
        ],
        var construction: Optional[EffectConstruction[Self.E, Self.R]],
        var refusal: Optional[MemoryError],
        mapper: def(MemoryError) thin -> Self.E,
    ):
        self._owner = owner^
        self._open = open
        self._construction = construction^
        self._refusal = refusal^
        self._mapper = mapper

    @staticmethod
    def refused(
        var error: MemoryError, mapper: def(MemoryError) thin -> Self.E
    ) -> Self:
        return Self(
            owner=None,
            open=None,
            construction=None,
            refusal=error^,
            mapper=mapper,
        )

    @staticmethod
    def from_effect_factory[
        P: EffectStreamReader,
        C: Movable & Deinitable,
        make: def(
            C, var SharedScope[Self.E], EffectConstruction[Self.E, Self.R]
        ) thin -> Effect[P, Self.E, Self.R],
    ](var capture: C, construction: EffectConstruction[Self.E, Self.R]) -> Self:
        comptime assert (
            P.Item == Self.A and P.Error == Self.E and P.Environment == Self.R
        ), "stream reader item, error and environment roles must match"
        require_owned_capture[P]()
        require_owned_capture[C]()
        Self.audit_capture()
        try:
            var selected = construction.try_clone()
            var owner = (
                construction.memory()
                .reserve[C]()
                .initialize(capture^)
                .share()
                .erase()
            )
            return Self(
                owner=owner^,
                open=Self._open_typed[P, C, make],
                construction=selected^,
                refusal=None,
                mapper=construction._on_memory,
            )
        except error:
            return Self.refused(error^, construction._on_memory)

    @staticmethod
    def _open_typed[
        P: EffectStreamReader,
        C: Movable & Deinitable,
        make: def(
            C, var SharedScope[Self.E], EffectConstruction[Self.E, Self.R]
        ) thin -> Effect[P, Self.E, Self.R],
    ](
        var capture: SharedErasedLease,
        var scope: SharedScope[Self.E],
        construction: EffectConstruction[Self.E, Self.R],
    ) -> Effect[StreamReader[Self.A, Self.E, Self.R], Self.E, Self.R]:
        return _open_factory[P, C, Self.A, Self.E, Self.R, make](
            capture^, scope^, construction
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._refusal:
            return Self.refused(self._refusal.value().copy(), self._mapper)
        return Self(
            owner=self._owner.value().try_clone(),
            open=self._open,
            construction=self._construction.value().try_clone(),
            refusal=None,
            mapper=self._mapper,
        )

    def clone(self) -> Self:
        try:
            return self.try_clone()
        except error:
            return Self.refused(error^, self._mapper)

    def open(
        self, scope: SharedScope[Self.E]
    ) -> Effect[StreamReader[Self.A, Self.E, Self.R], Self.E, Self.R]:
        comptime Result = Effect[
            StreamReader[Self.A, Self.E, Self.R], Self.E, Self.R
        ]
        if self._refusal:
            return Result.refused(self._refusal.value().copy(), self._mapper)
        try:
            ref construction = self._construction.value()
            var request = _OpenRequest[Self.A, Self.E, Self.R](
                self._owner.value().try_clone(),
                scope.try_clone(),
                construction.try_clone(),
                self._open.value(),
            )
            var seed = Effect[NoneType, Self.E, Self.R]._leaf_with_storage[
                NoneType, _unit[Self.E, Self.R]
            ](construction, None)
            return seed^.flat_map_with_storage[
                _OpenRequest[Self.A, Self.E, Self.R],
                StreamReader[Self.A, Self.E, Self.R],
                _deferred_open[Self.A, Self.E, Self.R],
            ](construction, request^)
        except error:
            return Result.refused(error^, self._mapper)
