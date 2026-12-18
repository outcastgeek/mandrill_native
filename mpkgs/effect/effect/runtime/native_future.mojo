"""Linear native coroutine execution with admitted Effect results and completion.

Compiler coroutine frames and AsyncRT chains retain their pinned upstream
allocation boundary. Every Effect-specific owner/result/control is selected
from R before the native coroutine factory is invoked.
"""
from std.atomic import Atomic
from std.memory import Pointer
from std.builtin.rebind import rebind
from std.builtin._coroutine import Coroutine, AnyCoroutine, _coro_destroy_fn
from std.runtime._asyncrt import (
    _AsyncContext,
    _Chain,
    _init_asyncrt_chain,
    _del_asyncrt_chain,
    _async_complete,
    _async_wait,
    _async_execute,
)
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, Exit, EffectConstruction
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ..memory.storage import (
    PreparedMemory,
    HasMemory,
    MemoryError,
    Reservation,
    SharedSlot,
    SharedErasedLease,
    ErasedLease,
    SlotLease,
)
from ..memory.layout import MemoryLayout
from .poll import RunContext, PendingOperation, _InheritedCancellation
from .wake import _RunWake
from .trace import TraceContext
from ..scope.shared import SharedScope
from .cancellation import Cancellation


from .native_context import (
    FutureCancellation,
    FutureContext,
    FutureFactory,
    OnceFutureFactory,
    _NativeFactory,
)
from .graph_future.factory import GraphFutureFactory
from .graph_future.context import GraphFutureContext


struct _FutureRecipe[
    C: Movable & Deinitable, M: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var capture: Optional[Self.C]
    var mapper: Optional[ErasedLease]
    var on_memory: def(MemoryError) thin -> Self.E
    var claimed: Atomic[Int64]
    var require_frames: Bool

    def __init__(
        out self,
        var capture: Self.C,
        var mapper: ErasedLease,
        on_memory: def(MemoryError) thin -> Self.E,
        require_frames: Bool,
    ):
        self.capture = capture^
        self.mapper = mapper^
        self.on_memory = on_memory
        self.claimed = Atomic[Int64](0)
        self.require_frames = require_frames

    def __init__(
        out self,
        *,
        var empty_mapper: ErasedLease,
        on_memory: def(MemoryError) thin -> Self.E,
    ):
        self.capture = None
        self.mapper = empty_mapper^
        self.on_memory = on_memory
        self.claimed = Atomic[Int64](0)
        self.require_frames = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.M]()
        require_owned_capture[Self.E]()


struct _NativeState[V: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var pending: Optional[Reservation[Self.V]]
    var result: Optional[SlotLease[Self.V]]
    var ready: Atomic[Int64]
    var chain: _Chain
    var chain_initialized: Bool
    var callback_owner: Optional[SharedErasedLease]
    var wake: Optional[_RunWake]
    var context: FutureContext

    def __init__(
        out self,
        var result: Reservation[Self.V],
        var wake: Optional[_RunWake],
        var context: FutureContext,
    ):
        self.pending = result^
        self.result = None
        self.ready = Atomic[Int64](0)
        self.chain = _Chain()
        self.chain_initialized = False
        self.callback_owner = None
        self.wake = wake^
        self.context = context^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: result owns exact V; erased callback_owner is a counted alias
        # of this exact initialized state, removed before completion publication.
        require_owned_capture[Self.V]()

    def __deinit__(deinit self):
        if self.chain_initialized:
            _del_asyncrt_chain(Pointer(to=self.chain))


def _complete[V: Movable & Deinitable](payload: _Chain):
    var pointer = payload.storage.value().unsafe_bitcast[_NativeState[V]]()
    # SAFETY: callback_owner retains the exact stable state until all callback
    # accesses and wake publication finish, even if its driver retires meanwhile.
    var owner = pointer[].callback_owner.take()
    var completed = pointer[].pending.take()
    pointer[].result = completed^._unsafe_finish_external_write()
    pointer[].ready.store(1)
    _async_complete(Pointer(to=pointer[].chain))
    if case .some(ref wake) = pointer[].wake:
        wake.notify()
    _ = owner^


def _join[V: Movable & Deinitable](state: ErasedLease, handle: AnyCoroutine):
    # The completion chain is the pinned AsyncRT wait boundary; no suspended
    # native frame is force-destroyed, including driver loss and abandonment.
    var pointer = state._unsafe_data().unsafe_bitcast[_NativeState[V]]()
    _async_wait(Pointer(to=pointer[].chain))
    _coro_destroy_fn(handle)
    _ = state


struct _NativeOperation[
    C: _NativeFactory & Deinitable,
    M: Movable & Deinitable,
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    transform: def(var ErasedLease, var C.Value) thin -> Exit[Value, ErrorType],
](PendingOperation, UnsafeAuditedCapture):
    comptime R = Self.C.Environment
    comptime V = Self.C.Value
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var recipe: SharedSlot[_FutureRecipe[Self.C, Self.M, Self.ErrorType]]
    var state: ErasedLease
    var cancellation: FutureCancellation
    var handle: Optional[AnyCoroutine]
    var readiness_error: Optional[MemoryError]
    var failure: Optional[Self.E]
    var listener: Optional[_RunWake]
    var done: Bool
    var invocation: Optional[SlotLease[Self.C]]
    var mapper: Optional[ErasedLease]
    var graph: Optional[SharedSlot[GraphFutureContext[Self.ErrorType, Self.R]]]
    var graph_invocation: Optional[SharedErasedLease]
    var _graph_env: Optional[Pointer[Self.R, MutUnsafeUntrackedOrigin]]
    var _graph_loss: Optional[RunContext]

    def __init__(
        out self,
        var recipe: SharedSlot[_FutureRecipe[Self.C, Self.M, Self.ErrorType]],
        var state: ErasedLease,
        var cancellation: FutureCancellation,
    ):
        self.recipe = recipe^
        self.state = state^
        self.cancellation = cancellation^
        self.handle = None
        self.readiness_error = None
        self.failure = None
        self.listener = None
        self.done = False
        self.invocation = None
        self.mapper = None
        self.graph = None
        self.graph_invocation = None
        self._graph_env = None
        self._graph_loss = None

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.M]()
        require_owned_capture[Self.V]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.ErrorType]()
        require_owned_capture[Self.R]()
        comptime if conforms_to(Self.C, GraphFutureFactory):
            require_owned_capture[Self.C.GraphInvocation]()

    @staticmethod
    def execution_layout() -> MemoryLayout:
        """Concrete pending/native records, including the invocation-local lane.

        Individual bind result types are checked by their actual typed request
        reservations; a factory can include those in its graph context layout.
        No request count or result type is inferred from the coroutine output.
        """
        var layout = Effect[
            Self.A, Self.ErrorType, Self.R
        ].pending_execution_layout[Self]()
        comptime if conforms_to(Self.C, GraphFutureFactory):
            comptime assert (
                Self.C.GraphError == Self.ErrorType
            ), "graph future error must match its enclosing Effect"
            layout = (
                layout.maximum(MemoryLayout.of[_NativeState[Self.V]]())
                .maximum(MemoryLayout.of[Self.V]())
                .maximum(Self.C.graph_context_layout())
                .maximum(MemoryLayout.of[Self.C.GraphInvocation]())
            )
        return layout

    def _close_graph(mut self):
        if self.graph:
            # Constructor-paired with the actual enclosing Effect cursor's R.
            # The native body only holds graph/context borrows, never this R.
            var environment = self._graph_env.value()
            self.graph.value().value()._lane.close_and_settle(
                environment[], self._graph_loss.value()
            )

    def _close_invocation_scope(mut self):
        # Preparation pairs this retained controller with the original request,
        # independently of later moves/replacement of the factory's context.
        self.cancellation._request.close()

    def __deinit__(deinit self):
        if self.graph and not self.done:
            self.cancellation.request()
        # Settle graph requests before waiting for a body awaiting their result.
        self._close_graph()
        if self.handle:
            self.cancellation.request()
            var handle = self.handle.take()
            _join[Self.V](self.state, handle)
        else:
            var pointer = self.state._unsafe_data().unsafe_bitcast[
                _NativeState[Self.V]
            ]()
            if pointer[].callback_owner:
                self._abort_prepared()
        self._close_invocation_scope()
        # Typed invocation metadata can borrow/own the base graph context.
        # Destroy it only after the native frame, and before that base context.
        _ = self.graph_invocation^
        _ = self.graph^
        _ = self.state^

    @staticmethod
    def prepare_empty(
        memory: PreparedMemory,
        mut environment: Self.R,
        context: RunContext,
        on_memory: def(MemoryError) thin -> Self.ErrorType,
        var mapper: Self.M,
    ) raises MemoryError -> Self:
        """Admit a plain native invocation without entering its factory."""
        Self.audit_capture()
        var mapped = (
            memory.reserve[Self.M]().initialize(mapper^)._unsafe_erase()
        )
        var recipe = (
            memory.reserve[_FutureRecipe[Self.C, Self.M, Self.ErrorType]]()
            .initialize(
                _FutureRecipe[Self.C, Self.M, Self.ErrorType](
                    empty_mapper=mapped^, on_memory=on_memory
                )
            )
            .share()
        )
        var mapper_owner = (
            recipe.value().mapper.value()._unsafe_try_clone_shared()
        )
        var state_slot = memory.reserve[_NativeState[Self.V]]()
        var result = memory.reserve[Self.V]()
        var future_context = FutureContext._prepare(context, memory)
        var cancellation = future_context.cancellation.try_clone()
        var wake: Optional[_RunWake] = None
        var listener: Optional[_RunWake] = None
        if context._wake:
            wake = context._wake.value().try_clone()
            listener = context._wake.value().try_clone()
        var state = (
            state_slot
            ^.initialize(
                _NativeState[Self.V](result^, wake^, future_context^)
            )._unsafe_erase()
        )
        var pointer = state._unsafe_data().unsafe_bitcast[
            _NativeState[Self.V]
        ]()
        var callback_owner = state._unsafe_try_clone_shared().share()
        _init_asyncrt_chain(Pointer(to=pointer[].chain))
        pointer[].chain_initialized = True
        pointer[].callback_owner = callback_owner^
        var operation = Self(recipe^, state^, cancellation^)
        operation.mapper = mapper_owner^
        operation.listener = listener^
        return operation^

    def start_prepared(
        mut self, var factory: Self.C, ref environment: Self.R
    ) raises MemoryError:
        """Install and enter a plain factory using only pre-admitted controls.

        The caller pins both this operation and environment through native join.
        This path dispatches FutureFactory.make, not GraphFutureFactory.make_graph.
        """
        var recipe = self.recipe._unsafe_mut_pointer()
        var expected = Int64(0)
        if not recipe[].claimed.compare_exchange(expected, 1):
            raise MemoryError(MemoryError.Closed)
        if self.cancellation.is_requested():
            self._abort_prepared()
            self.failure = Self.E.interrupted()
            return
        recipe[].capture = factory^
        var pointer = self.state._unsafe_data().unsafe_bitcast[
            _NativeState[Self.V]
        ]()
        try:
            var future = (
                recipe[].capture.value().make(environment, pointer[].context)
            )
            self.handle = Self._start(self.state, future^)
        except error:
            self._abort_prepared()
            raise error^

    @staticmethod
    def _prepare(
        recipe: SharedSlot[_FutureRecipe[Self.C, Self.M, Self.ErrorType]],
        mut env: Self.R,
        context: RunContext,
        *,
        once: Bool = False,
    ) raises MemoryError -> Self:
        if recipe.value().require_frames and not context._work_frames:
            raise MemoryError(MemoryError.MissingRuntimeStorage)
        var graph_env: Optional[Pointer[Self.R, MutUnsafeUntrackedOrigin]] = None
        var graph_loss: Optional[RunContext] = None
        comptime if conforms_to(Self.C, GraphFutureFactory):
            comptime assert (
                Self.C.GraphError == Self.ErrorType
            ), "graph future error must match its enclosing Effect"
            graph_env = Pointer[Self.R, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=env))
            )
            graph_loss = context._cleanup_context()
        var memory = context.work_memory(env.memory())
        comptime if conforms_to(Self.C, GraphFutureFactory):
            # Validate the same compiler geometry exposed by the factory's
            # execution-layout API against this invocation's actual R authority.
            var layout = Self.execution_layout()
            if layout.alignment() > memory._unsafe_header[].alignment:
                raise MemoryError(
                    MemoryError.UnsupportedAlignment,
                    layout.alignment(),
                    memory._unsafe_header[].alignment,
                )
            if layout.size() > memory._unsafe_header[].slot_bytes:
                raise MemoryError(
                    MemoryError.ValueTooLarge,
                    layout.size(),
                    memory._unsafe_header[].slot_bytes,
                )
        var retained = recipe.try_clone()
        var mapper: Optional[ErasedLease] = None
        if not once:
            mapper = recipe.value().mapper.value()._unsafe_try_clone_shared()
        var state_slot = memory.reserve[_NativeState[Self.V]]()
        var result = memory.reserve[Self.V]()
        var future_context = FutureContext._prepare(context, memory)
        var cancellation = future_context.cancellation.try_clone()
        var wake: Optional[_RunWake] = None
        if case .some(ref selected) = context._wake:
            wake = selected.try_clone()
        var state = (
            state_slot
            ^.initialize(
                _NativeState[Self.V](result^, wake^, future_context^)
            )._unsafe_erase()
        )
        var pointer = state._unsafe_data().unsafe_bitcast[
            _NativeState[Self.V]
        ]()
        var callback_owner = state._unsafe_try_clone_shared().share()
        _init_asyncrt_chain(Pointer(to=pointer[].chain))
        pointer[].chain_initialized = True
        pointer[].callback_owner = callback_owner^
        var operation = Self(retained^, state^, cancellation^)
        operation.mapper = mapper^
        operation._graph_env = graph_env^
        operation._graph_loss = graph_loss^
        return operation^

    def _abort_prepared(mut self):
        # Only used before native ownership exists (factory raised or once lost).
        self._close_graph()
        var pointer = self.state._unsafe_data().unsafe_bitcast[
            _NativeState[Self.V]
        ]()
        _async_complete(Pointer(to=pointer[].chain))
        pointer[].callback_owner = None
        self.graph_invocation = None
        self._close_invocation_scope()

    @staticmethod
    @inline(.always)
    def _start[
        origins: OriginSet
    ](
        state: ErasedLease, var future: Coroutine[Self.V, origins]
    ) -> AnyCoroutine:
        var pointer = state._unsafe_data().unsafe_bitcast[
            _NativeState[Self.V]
        ]()
        # SAFETY: pinned native coroutine context is the same two pointer-sized
        # callback/payload fields used by AsyncRT._AsyncContext. The state is
        # held by both this operation and its completion callback owner.
        var callback = future._get_ctx[_AsyncContext]()
        callback[].callback = _complete[Self.V]
        callback[].chain.storage = pointer.unsafe_bitcast[Int]()
        future._set_result_slot(
            pointer[].pending.value()._unsafe_external_pointer()
        )
        var handle = future^._take_handle()
        _async_execute[Self.V](handle, -1)
        _ = state
        return handle

    @staticmethod
    def make(
        recipe: SharedSlot[_FutureRecipe[Self.C, Self.M, Self.ErrorType]],
        mut env: Self.R,
        context: RunContext,
    ) raises MemoryError -> Self:
        var operation = Self._prepare(recipe, env, context)
        var pointer = operation.state._unsafe_data().unsafe_bitcast[
            _NativeState[Self.V]
        ]()
        try:
            comptime if conforms_to(Self.C, GraphFutureFactory):
                comptime assert (
                    Self.C.GraphError == Self.ErrorType
                ), "graph future error must match its enclosing Effect"
                var selected = EffectConstruction[Self.ErrorType, Self.R](
                    pointer[].context.work.try_clone(), recipe.value().on_memory
                )
                var scope = recipe.value().capture.value().graph_scope()
                var prepared = GraphFutureContext[
                    Self.ErrorType, Self.R
                ].prepare(
                    selected,
                    rebind[SharedScope[Self.ErrorType]](scope),
                    pointer[].context.cancellation,
                    context,
                )
                operation.graph = (
                    pointer[]
                    .context.work.reserve[
                        GraphFutureContext[Self.ErrorType, Self.R]
                    ]()
                    .initialize(prepared^)
                    .share()
                )
                require_owned_capture[Self.C.GraphInvocation]()
                var invocation_slot = pointer[].context.work.reserve[
                    Self.C.GraphInvocation
                ]()
                var prepared_invocation = (
                    recipe.value()
                    .capture.value()
                    .prepare_graph(
                        rebind[GraphFutureContext[Self.C.GraphError, Self.R]](
                            operation.graph.value().value()
                        )
                    )
                )
                var invocation = (
                    invocation_slot^.initialize(prepared_invocation^).share()
                )
                # The erased alias is ownership-only. Dispatch borrows the
                # concrete pinned value directly; no application/context cast.
                operation.graph_invocation = invocation.try_clone().erase()
                var future = (
                    recipe.value()
                    .capture.value()
                    .make_graph(invocation.value(), pointer[].context)
                )
                operation.handle = Self._start(operation.state, future^)
            else:
                var future = (
                    recipe.value().capture.value().make(env, pointer[].context)
                )
                operation.handle = Self._start(operation.state, future^)
        except error:
            operation._abort_prepared()
            raise error^
        return operation^

    @staticmethod
    def make_once(
        recipe: SharedSlot[_FutureRecipe[Self.C, Self.M, Self.ErrorType]],
        mut env: Self.R,
        context: RunContext,
    ) raises MemoryError -> Self:
        var operation = Self._prepare(recipe, env, context, once=True)
        var pointer = operation.state._unsafe_data().unsafe_bitcast[
            _NativeState[Self.V]
        ]()
        try:
            # Keep factory fields at one admitted address through native join.
            var storage = pointer[].context.work.reserve[Self.C]()
            var recipe_pointer = recipe._unsafe_mut_pointer()
            var expected = Int64(0)
            if not recipe_pointer[].claimed.compare_exchange(expected, 1):
                operation._abort_prepared()
                operation.failure = Self.E.defected(
                    Defect.library(LibraryDefect.FutureFactoryConsumed)
                )
                return operation^
            operation.mapper = recipe_pointer[].mapper.take()
            operation.invocation = storage^.initialize(
                recipe_pointer[].capture.take()
            )
            var future = (
                operation.invocation.value()
                .value()
                .make_once(env, pointer[].context)
            )
            operation.handle = Self._start(operation.state, future^)
        except error:
            operation._abort_prepared()
            raise error^
        return operation^

    def request_interrupt(mut self):
        self.cancellation.request()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if context.interrupted():
            self.cancellation.request()
        if self.done:
            return None
        if self.graph:
            var environment = self._graph_env.value()
            self.graph.value().value()._lane.poll(environment[], context)
        if self.failure:
            self._close_invocation_scope()
            self.done = True
            return Exit[Self.A, Self.ErrorType].failure(self.failure.take())
        var pointer = self.state._unsafe_data().unsafe_bitcast[
            _NativeState[Self.V]
        ]()
        if pointer[].ready.load() == 0:
            try:
                context._arm_wake(self.listener)
            except error:
                self.readiness_error = error^
                self.cancellation.request()
            return None
        if not self.state.is_unique():
            # The native callback can wake the driver before dropping its
            # metadata alias. Keep polling until that final owner retires.
            context._wake_armed = False
            return None
        # The native result is acknowledged, but graph requests can still own
        # pending work. Settle them while the enclosing R is live, before the
        # native frame and its graph-context borrows are destroyed. This does
        # not replace or classify the completed native result.
        self._close_graph()
        if self.handle:
            _join[Self.V](self.state, self.handle.take())
        return self._take_completed()

    def _take_completed(mut self) -> Exit[Self.A, Self.ErrorType]:
        self.graph_invocation = None
        self._close_invocation_scope()
        self.done = True
        var pointer = self.state._unsafe_data().unsafe_bitcast[
            _NativeState[Self.V]
        ]()
        var completed = pointer[].result.take()
        var result_owner = completed^._unsafe_erase()
        var value = result_owner^.unsafe_take[Self.V]()
        var exit = Self.transform(self.mapper.take(), value^)
        if self.readiness_error:
            try:
                _ = exit^.take()
            except reason:
                return Exit[Self.A, Self.ErrorType].failure(reason^)
            return Exit[Self.A, Self.ErrorType].failure(
                Self.E.expected(
                    self.recipe.value().on_memory(self.readiness_error.value())
                )
            )
        return exit^

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        self.cancellation.request()
        self._close_graph()
        if self.handle:
            _join[Self.V](self.state, self.handle.take())
        self.graph_invocation = None
        self._close_invocation_scope()
        if not self.done:
            if self.failure:
                self.done = True
                return Outcome[Self.A, Self.E].failure(self.failure.take())
            var pointer = self.state._unsafe_data().unsafe_bitcast[
                _NativeState[Self.V]
            ]()
            if pointer[].ready.load() != 0:
                # Join acknowledges the result write. The callback's remaining
                # wake/alias retirement cannot touch this completed payload.
                return self._take_completed()
        return Outcome[Self.A, Self.E].failure(self.driver_lost())

    def settle_driver_loss(mut self) -> Self.E:
        var result = self.settle_driver_loss_outcome()
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()


def _native_build[
    C: _NativeFactory & Deinitable,
    M: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    transform: def(var ErasedLease, var C.Value) thin -> Exit[A, E],
    once: Bool = False,
    require_frames: Bool = False,
](
    construction: EffectConstruction[E, C.Environment],
    var capture: C,
    var mapper: M,
) -> Effect[A, E, C.Environment]:
    require_owned_capture[C]()
    require_owned_capture[M]()
    require_owned_capture[C.Value]()
    require_owned_capture[C.Environment]()
    comptime Recipe = _FutureRecipe[C, M, E]
    comptime Op = _NativeOperation[C, M, A, E, transform]
    try:
        var callback = (
            construction.memory()
            .reserve[M]()
            .initialize(mapper^)
            ._unsafe_erase()
        )
        var recipe = (
            construction.memory()
            .reserve[Recipe]()
            .initialize(
                Recipe(
                    capture^, callback^, construction._on_memory, require_frames
                )
            )
            .share()
        )
        comptime if once:
            return Effect[A, E, C.Environment].pending_reason_with_storage[
                SharedSlot[Recipe], Op, Op.make_once
            ](construction, recipe^)
        else:
            return Effect[A, E, C.Environment].pending_reason_with_storage[
                SharedSlot[Recipe], Op, Op.make
            ](construction, recipe^)
    except error:
        return Effect[A, E, C.Environment].refused(
            error^, construction._on_memory
        )


def _native_borrowed_transform[
    M: Movable & Deinitable,
    V: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    transform: def(M, var V) thin -> Exit[A, E],
](var mapper: ErasedLease, var value: V) -> Exit[A, E]:
    # Constructor-paired M is retained by both the recipe and this invocation.
    return transform(mapper._unsafe_data().unsafe_bitcast[M]()[], value^)


def _native_consumed_transform[
    M: Movable & Deinitable,
    V: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    transform: def(var M, var V) thin -> Exit[A, E],
](var mapper: ErasedLease, var value: V) -> Exit[A, E]:
    # The once claim transfers the never-shared mapper cell out of its recipe.
    return transform(mapper^.unsafe_take[M](), value^)


def _native_selected[
    C: FutureFactory & Deinitable,
    M: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    transform: def(M, var C.Value) thin -> Exit[A, E],
    require_frames: Bool = False,
](
    construction: EffectConstruction[E, C.Environment],
    var capture: C,
    var mapper: M,
) -> Effect[A, E, C.Environment]:
    return _native_build[
        C,
        M,
        A,
        E,
        _native_borrowed_transform[M, C.Value, A, E, transform],
        False,
        require_frames,
    ](construction, capture^, mapper^)


def _native_selected_once[
    C: OnceFutureFactory & Deinitable,
    M: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    transform: def(var M, var C.Value) thin -> Exit[A, E],
](
    construction: EffectConstruction[E, C.Environment],
    var capture: C,
    var mapper: M,
) -> Effect[A, E, C.Environment]:
    return _native_build[
        C,
        M,
        A,
        E,
        _native_consumed_transform[M, C.Value, A, E, transform],
        True,
    ](construction, capture^, mapper^)


def _native[
    C: FutureFactory & Deinitable,
    M: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    transform: def(M, var C.Value) thin -> Exit[A, E],
    on_memory: def(MemoryError) thin -> E,
](var capture: C, var mapper: M, mut storage: PreparedMemory) -> Effect[
    A, E, C.Environment
]:
    try:
        var construction = EffectConstruction[E, C.Environment](
            storage.try_clone(), on_memory
        )
        return _native_selected[C, M, A, E, transform](
            construction, capture^, mapper^
        )
    except error:
        return Effect[A, E, C.Environment].refused(error^, on_memory)


def _native_once[
    C: OnceFutureFactory & Deinitable,
    M: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    transform: def(var M, var C.Value) thin -> Exit[A, E],
    on_memory: def(MemoryError) thin -> E,
](var capture: C, var mapper: M, mut storage: PreparedMemory) -> Effect[
    A, E, C.Environment
]:
    try:
        var construction = EffectConstruction[E, C.Environment](
            storage.try_clone(), on_memory
        )
        return _native_selected_once[C, M, A, E, transform](
            construction, capture^, mapper^
        )
    except error:
        return Effect[A, E, C.Environment].refused(error^, on_memory)


def _native_success[
    A: Movable & Deinitable, E: Movable & Deinitable
](mapper: NoneType, var value: A) -> Exit[A, E]:
    return Exit[A, E].success(value^)


def _native_result[
    M: Movable & Deinitable,
    A: Movable & Deinitable,
    X: Movable & Deinitable,
    E: Movable & Deinitable,
    transform: def(M, var X) thin -> E,
](mapper: M, var value: Outcome[A, X]) -> Exit[A, E]:
    try:
        return Exit[A, E].success(value^.take())
    except error:
        return Exit[A, E].failure(
            FailureReason[E].expected(transform(mapper, error^))
        )


def _native_exit[
    A: Movable & Deinitable, E: Movable & Deinitable
](mapper: NoneType, var value: Exit[A, E]) -> Exit[A, E]:
    return value^
