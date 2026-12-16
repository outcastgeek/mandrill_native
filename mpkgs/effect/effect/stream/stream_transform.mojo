"""Admitted singleton transformation and cooperative filtering of typed pulls."""
from ..memory.buffer import PreparedValues
from ..memory.storage import PreparedMemory, MemoryError, Reservation, SlotLease
from ..core.outcome import FailureReason, CleanupRecord, Outcome
from ..scope.owner import finish_cleanup
from ..core.computation import Effect, HasMemory, Exit, _GraphState
from ..runtime.poll import RunContext, _ContinuationBorrow
from .pull import (
    PreparedStreamPull,
    StreamBatch,
    collect_stream,
    take_stream,
    _memory_failure,
)
from .sink import FoldValue, fold_stream
from ..core.capture import require_owned_capture, UnsafeAuditedCapture


struct MappedValue[B: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """The actual admitted stage output, retained until its downstream owner drops.
    """

    var _unsafe_owner: SlotLease[Self.B]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Unsafe owner evidence: the initialized stage lease owns exactly B."""
        require_owned_capture[Self.B]()
        require_owned_capture[SlotLease[Self.B]]()

    def __init__(out self, *, var unsafe_owner: SlotLease[Self.B]):
        """Unsafe: transfer one initialized output owner of exactly B.

        The payload must own its retained dependencies. Checked source/sink
        builders establish that before admission; this bridge assumes it.
        """
        self._unsafe_owner = unsafe_owner^

    def with_value[
        V: Movable, Inspect: def(Self.B) -> V
    ](self, inspect: Inspect) -> V:
        """Borrow mapped output; the returned V cannot borrow the callback input.
        """
        return inspect(self._unsafe_owner.value())

    def into_value(deinit self) -> Self.B:
        """Move B into caller ownership and return this stage's physical slot.
        """
        return self._unsafe_owner^.erase().unsafe_take[Self.B]()


struct MapPull[
    P: PreparedStreamPull,
    B: Movable & Deinitable,
    transform: def(var P.Item) thin -> Exit[B, P.Error],
](PreparedStreamPull, UnsafeAuditedCapture):
    """Reserve output before upstream work; each mapper consumes exactly one A.
    """

    comptime Item = MappedValue[Self.B]
    comptime Error = Self.P.Error
    var _source: Self.P
    var _memory: PreparedMemory
    var _output: Optional[Reservation[Self.B]]
    var _ended: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Unsafe layout: source/storage owners outlive every pending callback.
        """
        require_owned_capture[Self.P]()
        require_owned_capture[Self.P.Item]()
        require_owned_capture[Self.P.Error]()
        require_owned_capture[Self.B]()
        require_owned_capture[PreparedMemory]()
        require_owned_capture[Reservation[Self.B]]()

    def __init__(
        out self,
        var source: Self.P,
        var memory: PreparedMemory,
        var first: Reservation[Self.B],
    ):
        Self.audit_capture()
        self._source = source^
        self._memory = memory^
        self._output = first^
        self._ended = False

    @staticmethod
    def make[
        I: Movable & Deinitable,
        R: HasMemory,
        source_factory: def(I, mut R) thin -> Exit[Self.P, Self.Error],
        select_memory: def(mut R) thin -> Exit[PreparedMemory, Self.Error],
    ](input: I, mut env: R) -> Exit[Self, Self.Error]:
        """Select R's stage storage and admit output before constructing upstream.
        """
        var selected = select_memory(env)
        var memory: PreparedMemory
        try:
            memory = selected^.take()
        except error:
            return Exit[Self, Self.Error].failure(error^)
        var output: Reservation[Self.B]
        try:
            output = memory.reserve[Self.B]()
        except error:
            return Exit[Self, Self.Error].failure(
                _memory_failure[Self.Error](error)
            )
        var upstream = source_factory(input, env)
        try:
            return Exit[Self, Self.Error].success(
                Self(upstream^.take(), memory^, output^)
            )
        except error:
            return Exit[Self, Self.Error].failure(error^)

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.Item], Self.Error]]:
        if self._ended:
            return Exit[Optional[Self.Item], Self.Error].success(None)
        if context.interrupted():
            return Exit[Optional[Self.Item], Self.Error].failure(
                FailureReason[Self.Error].interrupted()
            )
        if not self._output:
            try:
                self._output = self._memory.reserve[Self.B]()
            except error:
                return Exit[Optional[Self.Item], Self.Error].failure(
                    _memory_failure[Self.Error](error)
                )
        var upstream = self._source.poll_next(context)
        if not upstream:
            return None
        try:
            var item = upstream.take().take()
            if not item:
                self._ended = True
                self._output = None
                return Exit[Optional[Self.Item], Self.Error].success(None)
            if context.interrupted():
                self._output = None
                return Exit[Optional[Self.Item], Self.Error].failure(
                    FailureReason[Self.Error].interrupted()
                )
            var mapped = Self.transform(item.take())
            var value = mapped^.take()
            var output = self._output.take()
            return Exit[Optional[Self.Item], Self.Error].success(
                Self.Item(unsafe_owner=output^.initialize(value^))
            )
        except error:
            self._output = None
            return Exit[Optional[Self.Item], Self.Error].failure(error^)

    def request_interrupt(mut self):
        self._source.request_interrupt()

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        # No callback has initialized this reservation, so it can retire before
        # upstream closes. Published MappedValue owners remain independent.
        self._output = None
        return self._source.poll_close(context)


struct FilterPull[
    P: PreparedStreamPull,
    predicate: def(P.Item) thin -> Exit[Bool, P.Error],
](PreparedStreamPull, UnsafeAuditedCapture):
    """One predicate/pull per poll; rejected owned input retires without copying.
    """

    comptime Item = Self.P.Item
    comptime Error = Self.P.Error
    var _source: Self.P
    var _ended: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Unsafe layout: only the recursively checked upstream value is stored.
        """
        require_owned_capture[Self.P]()
        require_owned_capture[Self.P.Item]()
        require_owned_capture[Self.P.Error]()

    def __init__(out self, var source: Self.P):
        Self.audit_capture()
        self._source = source^
        self._ended = False

    @staticmethod
    def make[
        I: Movable & Deinitable,
        R: HasMemory,
        source_factory: def(I, mut R) thin -> Exit[Self.P, Self.Error],
    ](input: I, mut env: R) -> Exit[Self, Self.Error]:
        var upstream = source_factory(input, env)
        try:
            return Exit[Self, Self.Error].success(Self(upstream^.take()))
        except error:
            return Exit[Self, Self.Error].failure(error^)

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.Item], Self.Error]]:
        if self._ended:
            return Exit[Optional[Self.Item], Self.Error].success(None)
        if context.interrupted():
            return Exit[Optional[Self.Item], Self.Error].failure(
                FailureReason[Self.Error].interrupted()
            )
        var upstream = self._source.poll_next(context)
        if not upstream:
            return None
        try:
            var item = upstream.take().take()
            if not item:
                self._ended = True
                return Exit[Optional[Self.Item], Self.Error].success(None)
            if context.interrupted():
                return Exit[Optional[Self.Item], Self.Error].failure(
                    FailureReason[Self.Error].interrupted()
                )
            var accepted = Self.predicate(item.value())
            if accepted^.take():
                return Exit[Optional[Self.Item], Self.Error].success(item^)
            return None
        except error:
            return Exit[Optional[Self.Item], Self.Error].failure(error^)

    def request_interrupt(mut self):
        self._source.request_interrupt()

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        return self._source.poll_close(context)


struct MapEffectPull[
    P: PreparedStreamPull,
    B: Movable & Deinitable,
    R: HasMemory & Deinitable,
    transform: def(var P.Item, mut R) thin -> Effect[B, P.Error, R],
](PreparedStreamPull, UnsafeAuditedCapture):
    """Keep one owned environment and nested graph through each mapped effect.
    """

    comptime Item = MappedValue[Self.B]
    comptime Error = Self.P.Error
    var _source: Self.P
    var _environment: Self.R
    var _memory: PreparedMemory
    var _output: Optional[Reservation[Self.B]]
    var _recipe: Optional[Effect[Self.B, Self.Error, Self.R]]
    var _state: Optional[_GraphState[Self.B, Self.Error, Self.R]]
    var _ended: Bool
    var _closing_primary: Optional[Exit[NoneType, Self.Error]]
    var _close_cleanup: Optional[Reservation[CleanupRecord[Self.Error]]]
    var _interrupt_delivered: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.P.Item]()
        require_owned_capture[Self.Error]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var source: Self.P,
        var environment: Self.R,
        var memory: PreparedMemory,
        var output: Reservation[Self.B],
        var close_cleanup: Reservation[CleanupRecord[Self.Error]],
    ):
        Self.audit_capture()
        self._source = source^
        self._environment = environment^
        self._memory = memory^
        self._output = output^
        self._recipe = None
        self._state = None
        self._ended = False
        self._closing_primary = None
        self._close_cleanup = close_cleanup^
        self._interrupt_delivered = False

    def __deinit__(deinit self):
        # The enclosing PreparedStream drains close first. Preserve this order
        # even for constructor/unsafe direct owners: cursor borrows recipe/R.
        _ = self._state^
        _ = self._recipe^
        _ = self._source^
        _ = self._environment^

    @staticmethod
    def make[
        I: Movable & Deinitable,
        Outer: HasMemory,
        source_factory: def(I, mut Outer) thin -> Exit[Self.P, Self.Error],
        retain: def(mut Outer) thin -> Exit[Self.R, Self.Error],
        select_memory: def(mut Outer) thin -> Exit[PreparedMemory, Self.Error],
    ](input: I, mut env: Outer) -> Exit[Self, Self.Error]:
        try:
            var selected = select_memory(env)
            var memory = selected^.take()
            var output: Reservation[Self.B]
            var close_cleanup: Reservation[CleanupRecord[Self.Error]]
            try:
                output = memory.reserve[Self.B]()
                close_cleanup = memory.reserve[CleanupRecord[Self.Error]]()
            except error:
                return Exit[Self, Self.Error].failure(
                    _memory_failure[Self.Error](error)
                )
            var retained = retain(env)
            var environment = retained^.take()
            var upstream = source_factory(input, env)
            return Exit[Self, Self.Error].success(
                Self(
                    upstream^.take(),
                    environment^,
                    memory^,
                    output^,
                    close_cleanup^,
                )
            )
        except reason:
            return Exit[Self, Self.Error].failure(reason^)

    def request_interrupt(mut self):
        if not self._interrupt_delivered:
            self._interrupt_delivered = True
            self._source.request_interrupt()
            if case .some(ref state) = self._state:
                state._request_interrupt()

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.Item], Self.Error]]:
        if self._ended:
            return Exit[Optional[Self.Item], Self.Error].success(None)
        if not self._state:
            if context.interrupted():
                return Exit[Optional[Self.Item], Self.Error].failure(
                    FailureReason[Self.Error].interrupted()
                )
            if not self._output:
                try:
                    self._output = self._memory.reserve[Self.B]()
                except error:
                    return Exit[Optional[Self.Item], Self.Error].failure(
                        _memory_failure[Self.Error](error)
                    )
            var upstream = self._source.poll_next(context)
            if not upstream:
                return None
            try:
                var item = upstream.take().take()
                if not item:
                    self._ended = True
                    self._output = None
                    return Exit[Optional[Self.Item], Self.Error].success(None)
                self._recipe = Self.transform(item.take(), self._environment)
                self._state = _GraphState[Self.B, Self.Error, Self.R]()
            except reason:
                self._output = None
                return Exit[Optional[Self.Item], Self.Error].failure(reason^)
        var ready = self._state.value()._unsafe_poll(
            self._recipe.value(), self._environment, context
        )
        if not ready:
            return None
        self._state = None
        self._recipe = None
        try:
            var result = ready.take().take()
            var output = self._output.take()
            return Exit[Optional[Self.Item], Self.Error].success(
                Self.Item(unsafe_owner=output^.initialize(result^))
            )
        except reason:
            self._output = None
            return Exit[Optional[Self.Item], Self.Error].failure(reason^)

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        if not self._close_cleanup:
            return Exit[NoneType, Self.Error].success(None)
        # Settle accepted mapped work before retiring its upstream source/R.
        if self._state:
            self.request_interrupt()
            var child_context = RunContext()
            child_context.request_cancel()
            var frontier = _ContinuationBorrow(child_context, context)
            var ready = self._state.value()._unsafe_poll(
                self._recipe.value(), self._environment, child_context
            )
            _ = frontier^
            if not ready:
                return None
            self._state = None
            self._recipe = None
            self._output = None
            self._closing_primary = Exit[NoneType, Self.Error].success(None)
            try:
                _ = ready.take().take()
            except reason:
                # A plain child cancellation adds no cleanup to the enclosing
                # cancellation. Structured failures retain their owned custody.
                if not reason.is_interrupted():
                    self._closing_primary = Exit[NoneType, Self.Error].failure(
                        reason^
                    )
        if not self._closing_primary:
            self._closing_primary = Exit[NoneType, Self.Error].success(None)
        var closed = self._source.poll_close(context)
        if not closed:
            return None
        self._output = None
        self._ended = True
        return finish_cleanup(
            self._closing_primary.take(),
            closed.take(),
            self._close_cleanup.take(),
        )


struct ProvidedPull[
    P: PreparedStreamPull,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory & Deinitable,
    project: def(mut Outer) thin -> Exit[Inner, P.Error],
    pull: def(mut P, mut Inner, mut RunContext) thin -> Optional[
        Exit[Optional[P.Item], P.Error]
    ],
    close: def(mut P, mut Inner, mut RunContext) thin -> Optional[
        Exit[NoneType, P.Error]
    ],
](PreparedStreamPull, UnsafeAuditedCapture):
    """Project at opening and once per pull; cleanup retains opening's owner."""

    comptime Item = Self.P.Item
    comptime Error = Self.P.Error
    var _source: Self.P
    var _outer: Self.Outer
    var _opening: Self.Inner
    var _pull_environment: Optional[Self.Inner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.Item]()
        require_owned_capture[Self.Error]()
        require_owned_capture[Self.Inner]()
        require_owned_capture[Self.Outer]()

    def __init__(
        out self,
        var source: Self.P,
        var outer: Self.Outer,
        var opening: Self.Inner,
    ):
        Self.audit_capture()
        self._source = source^
        self._outer = outer^
        self._opening = opening^
        self._pull_environment = None

    def __deinit__(deinit self):
        _ = self._source^
        _ = self._pull_environment^
        _ = self._opening^
        _ = self._outer^

    @staticmethod
    def make[
        I: Movable & Deinitable,
        R: HasMemory,
        source_factory: def(I, mut Self.Inner) thin -> Exit[Self.P, Self.Error],
        retain: def(mut R) thin -> Exit[Self.Outer, Self.Error],
    ](input: I, mut env: R) -> Exit[Self, Self.Error]:
        try:
            var retained = retain(env)
            var outer = retained^.take()
            var projected = Self.project(outer)
            var opening = projected^.take()
            var upstream = source_factory(input, opening)
            return Exit[Self, Self.Error].success(
                Self(upstream^.take(), outer^, opening^)
            )
        except reason:
            return Exit[Self, Self.Error].failure(reason^)

    def request_interrupt(mut self):
        self._source.request_interrupt()

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.Item], Self.Error]]:
        if context.interrupted():
            return Exit[Optional[Self.Item], Self.Error].failure(
                FailureReason[Self.Error].interrupted()
            )
        if not self._pull_environment:
            var projected = Self.project(self._outer)
            try:
                self._pull_environment = projected^.take()
            except reason:
                return Exit[Optional[Self.Item], Self.Error].failure(reason^)
        var next_item = Self.pull(
            self._source, self._pull_environment.value(), context
        )
        if next_item:
            self._pull_environment = None
        return next_item^

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        # A pending pull keeps its selected environment through actual close.
        # The close role receives the exact owner selected at acquisition.
        var closed = Self.close(self._source, self._opening, context)
        if closed:
            self._pull_environment = None
        return closed^


struct MapErrorPull[
    P: PreparedStreamPull,
    transform: def(var P.Error) thin -> P.Error,
](PreparedStreamPull, UnsafeAuditedCapture):
    """Same-type error mapping reuses every already-owned cleanup record."""

    comptime Item = Self.P.Item
    comptime Error = Self.P.Error
    var _source: Self.P

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.Item]()
        require_owned_capture[Self.Error]()

    def __init__(out self, var source: Self.P):
        Self.audit_capture()
        self._source = source^

    @staticmethod
    def make[
        I: Movable & Deinitable,
        R: HasMemory,
        source_factory: def(I, mut R) thin -> Exit[Self.P, Self.Error],
    ](input: I, mut env: R) -> Exit[Self, Self.Error]:
        var upstream = source_factory(input, env)
        try:
            return Exit[Self, Self.Error].success(Self(upstream^.take()))
        except reason:
            return Exit[Self, Self.Error].failure(
                reason^._map_error_reusing[Self.transform]()
            )

    def request_interrupt(mut self):
        self._source.request_interrupt()

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.Item], Self.Error]]:
        var ready = self._source.poll_next(context)
        if not ready:
            return None
        try:
            return Exit[Optional[Self.Item], Self.Error].success(
                ready.take().take()
            )
        except reason:
            return Exit[Optional[Self.Item], Self.Error].failure(
                reason^._map_error_reusing[Self.transform]()
            )

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        var ready = self._source.poll_close(context)
        if not ready:
            return None
        try:
            _ = ready.take().take()
            return Exit[NoneType, Self.Error].success(None)
        except reason:
            return Exit[NoneType, Self.Error].failure(
                reason^._map_error_reusing[Self.transform]()
            )


struct StreamPlan[
    I: Movable & Deinitable,
    P: PreparedStreamPull,
    R: HasMemory,
    factory: def(I, mut R) thin -> Exit[P, P.Error],
](ImplicitlyCopyable, Movable):
    """Cold static element pipeline; runtime input binds only at collect/take.
    """

    def __init__(out self):
        pass

    def map[
        B: Movable & Deinitable,
        transform: def(var Self.P.Item) thin -> Exit[B, Self.P.Error],
        select_memory: def(mut Self.R) thin -> Exit[
            PreparedMemory, Self.P.Error
        ],
    ](self) -> StreamPlan[
        Self.I,
        MapPull[Self.P, B, transform],
        Self.R,
        MapPull[Self.P, B, transform].make[
            Self.I, Self.R, Self.factory, select_memory
        ],
    ]:
        return StreamPlan[
            Self.I,
            MapPull[Self.P, B, transform],
            Self.R,
            MapPull[Self.P, B, transform].make[
                Self.I, Self.R, Self.factory, select_memory
            ],
        ]()

    def map_effect[
        B: Movable & Deinitable,
        Inner: HasMemory & Deinitable,
        transform: def(var Self.P.Item, mut Inner) thin -> Effect[
            B, Self.P.Error, Inner
        ],
        retain: def(mut Self.R) thin -> Exit[Inner, Self.P.Error],
        select_memory: def(mut Self.R) thin -> Exit[
            PreparedMemory, Self.P.Error
        ],
    ](self) -> StreamPlan[
        Self.I,
        MapEffectPull[Self.P, B, Inner, transform],
        Self.R,
        MapEffectPull[Self.P, B, Inner, transform].make[
            Self.I, Self.R, Self.factory, retain, select_memory
        ],
    ]:
        return StreamPlan[
            Self.I,
            MapEffectPull[Self.P, B, Inner, transform],
            Self.R,
            MapEffectPull[Self.P, B, Inner, transform].make[
                Self.I, Self.R, Self.factory, retain, select_memory
            ],
        ]()

    def map_error[
        transform: def(var Self.P.Error) thin -> Self.P.Error,
    ](self) -> StreamPlan[
        Self.I,
        MapErrorPull[Self.P, transform],
        Self.R,
        MapErrorPull[Self.P, transform].make[Self.I, Self.R, Self.factory],
    ]:
        return StreamPlan[
            Self.I,
            MapErrorPull[Self.P, transform],
            Self.R,
            MapErrorPull[Self.P, transform].make[Self.I, Self.R, Self.factory],
        ]()

    def provide_some[
        Outer: HasMemory & Deinitable,
        project: def(mut Outer) thin -> Outcome[
            Self.R, FailureReason[Self.P.Error]
        ],
        retain: def(mut Outer) thin -> Exit[Outer, Self.P.Error],
        pull: def(mut Self.P, mut Self.R, mut RunContext) thin -> Optional[
            Exit[Optional[Self.P.Item], Self.P.Error]
        ],
        close: def(mut Self.P, mut Self.R, mut RunContext) thin -> Optional[
            Exit[NoneType, Self.P.Error]
        ],
    ](self) -> StreamPlan[
        Self.I,
        ProvidedPull[Self.P, Self.R, Outer, project, pull, close],
        Outer,
        ProvidedPull[Self.P, Self.R, Outer, project, pull, close].make[
            Self.I, Outer, Self.factory, retain
        ],
    ] where conforms_to(Self.R, HasMemory & Deinitable):
        return StreamPlan[
            Self.I,
            ProvidedPull[Self.P, Self.R, Outer, project, pull, close],
            Outer,
            ProvidedPull[Self.P, Self.R, Outer, project, pull, close].make[
                Self.I, Outer, Self.factory, retain
            ],
        ]()

    def filter[
        predicate: def(Self.P.Item) thin -> Exit[Bool, Self.P.Error],
    ](self) -> StreamPlan[
        Self.I,
        FilterPull[Self.P, predicate],
        Self.R,
        FilterPull[Self.P, predicate].make[Self.I, Self.R, Self.factory],
    ]:
        return StreamPlan[
            Self.I,
            FilterPull[Self.P, predicate],
            Self.R,
            FilterPull[Self.P, predicate].make[Self.I, Self.R, Self.factory],
        ]()

    def collect[
        capacity: Int,
        on_memory: def(MemoryError) thin -> Self.P.Error,
    ](self, var input: Self.I, mut construction: PreparedMemory) -> Effect[
        StreamBatch[Self.P.Item, capacity], Self.P.Error, Self.R
    ]:
        return collect_stream[
            Self.I, Self.P, Self.R, capacity, Self.factory, on_memory
        ](input^, construction)

    def fold[
        S: Movable & Deinitable,
        initial: def(mut Self.R) thin -> Exit[S, Self.P.Error],
        step: def(mut S, var Self.P.Item) thin -> Exit[Bool, Self.P.Error],
        on_memory: def(MemoryError) thin -> Self.P.Error,
    ](self, var input: Self.I, mut construction: PreparedMemory) -> Effect[
        FoldValue[S], Self.P.Error, Self.R
    ]:
        return fold_stream[
            Self.I, Self.P, S, Self.R, Self.factory, initial, step, on_memory
        ](input^, construction)

    def collect_prepared[
        initial: def(mut Self.R) thin -> Exit[
            PreparedValues[Self.P.Item], Self.P.Error
        ],
        on_memory: def(MemoryError) thin -> Self.P.Error,
    ](self, var input: Self.I, mut construction: PreparedMemory) -> Effect[
        FoldValue[PreparedValues[Self.P.Item]], Self.P.Error, Self.R
    ]:
        """Collect into an R-selected runtime-capacity owning value buffer."""
        return self.fold[
            PreparedValues[Self.P.Item],
            initial,
            Self._append_prepared,
            on_memory,
        ](input^, construction)

    @staticmethod
    def _append_prepared(
        mut values: PreparedValues[Self.P.Item], var item: Self.P.Item
    ) -> Exit[Bool, Self.P.Error]:
        try:
            values.append(item^)
            return Exit[Bool, Self.P.Error].success(True)
        except error:
            return Exit[Bool, Self.P.Error].failure(
                _memory_failure[Self.P.Error](error)
            )

    def run_for_each[
        Inner: HasMemory & Deinitable,
        consume: def(var Self.P.Item, mut Inner) thin -> Effect[
            NoneType, Self.P.Error, Inner
        ],
        retain: def(mut Self.R) thin -> Exit[Inner, Self.P.Error],
        select_memory: def(mut Self.R) thin -> Exit[
            PreparedMemory, Self.P.Error
        ],
        on_memory: def(MemoryError) thin -> Self.P.Error,
    ](self, var input: Self.I, mut construction: PreparedMemory) -> Effect[
        NoneType, Self.P.Error, Self.R
    ]:
        var mapped = self.map_effect[
            NoneType, Inner, consume, retain, select_memory
        ]()
        var folded = mapped.fold[
            NoneType, Self._unit_initial, Self._discard_unit, on_memory
        ](input^, construction)
        return folded^.map[NoneType, Self._take_unit, on_memory](construction)

    @staticmethod
    def _unit_initial(mut env: Self.R) -> Exit[NoneType, Self.P.Error]:
        return Exit[NoneType, Self.P.Error].success(None)

    @staticmethod
    def _discard_unit(
        mut state: NoneType, var item: MappedValue[NoneType]
    ) -> Exit[Bool, Self.P.Error]:
        _ = item^.into_value()
        return Exit[Bool, Self.P.Error].success(True)

    @staticmethod
    def _take_unit(var value: FoldValue[NoneType]) -> NoneType:
        return value^.into_value()

    def take[
        capacity: Int,
        on_memory: def(MemoryError) thin -> Self.P.Error,
    ](self, var input: Self.I, mut construction: PreparedMemory) -> Effect[
        StreamBatch[Self.P.Item, capacity], Self.P.Error, Self.R
    ]:
        return take_stream[
            Self.I, Self.P, Self.R, capacity, Self.factory, on_memory
        ](input^, construction)


def stream_plan[
    I: Movable & Deinitable,
    P: PreparedStreamPull,
    R: HasMemory,
    factory: def(I, mut R) thin -> Exit[P, P.Error],
]() -> StreamPlan[I, P, R, factory]:
    """Specialize a named source factory without running it or binding input."""
    return StreamPlan[I, P, R, factory]()
