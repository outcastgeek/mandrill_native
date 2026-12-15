"""Compile-time descriptions with runtime input and statically checked roles."""

from .outcome import (
    Defect,
    FailurePolicy,
    FailureReason,
    Outcome,
    Refusal,
    LibraryDefect,
)
from .computation import Effect, Exit, HasMemory
from .iteration import iterate
from .capture import require_owned_capture
from ..memory.admission import BoundedExit, BoundedFailureReason
from ..memory.storage import PreparedMemory, MemoryError
from ..runtime.poll import PendingOperation, RunContext


struct BorrowedEnvironment[
    C: AnyType, R: HasMemory & Deinitable, origin: ImmOrigin
](HasMemory):
    """The scoped environment supplied by borrowed computations."""

    var _input: Pointer[Self.C, Self.origin]
    var base: Self.R

    def __init__(out self, ref[Self.origin] input: Self.C, var base: Self.R):
        self._input = Pointer(to=input)
        self.base = base^

    def __init__(
        out self,
        *,
        unsafe_input: Pointer[Self.C, Self.origin],
        var base: Self.R,
    ):
        """Unsafe: preserve the initialized input through every use of this R.
        """
        self._input = unsafe_input
        self.base = base^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.base.memory()

    def input(self) -> ref[Self.origin] Self.C:
        """Read the borrowed service with the caller's original origin."""
        return self._input[]


def _apply_borrowed[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    C: AnyType,
    R: HasMemory & Deinitable,
    origin: ImmOrigin,
    apply: def(C, mut R) thin -> Outcome[A, E],
](descriptor: NoneType, mut env: BorrowedEnvironment[C, R, origin]) -> Outcome[
    A, E
]:
    return apply(env.input(), env.base)


def borrowed_leaf[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    C: AnyType,
    R: HasMemory & Deinitable,
    origin: ImmOrigin,
    Result: Movable & Deinitable,
    apply: def(C, mut R) thin -> Outcome[A, E],
    on_memory: def(MemoryError) thin -> E,
    use: def[borrow: ImmOrigin](
        var Effect[A, E, BorrowedEnvironment[C, R, borrow]],
        var BorrowedEnvironment[C, R, borrow],
    ) thin -> Result,
](ref[origin] input: C, var env: R, mut storage: PreparedMemory) -> Result:
    """Lend a lazy recipe and its borrowed R to a lexical consumer.

    The graph stores a stateless descriptor. The environment carries the
    borrow for the duration of the thin consumer. Its return value must own
    all retained data.
    """
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[R]()
    require_owned_capture[Result]()
    comptime Bound = BorrowedEnvironment[C, R, origin]
    # Only Bound's input pointer is borrowed. The generic thin consumer keeps
    # its origin lexical, and owned Result prevents the recipe from escaping.
    # C is borrowed, including any origins carried by C itself. Validate every
    # owning retained role before this scoped erasure bridge.
    var recipe = Effect[A, E, Bound].unsafe_leaf[
        NoneType, _apply_borrowed[A, E, C, R, origin, apply], on_memory
    ](None, storage)
    return use[origin](recipe^, Bound(input, env^))


trait BorrowedPendingOperation(Deinitable, Movable):
    """Own pending state and receive the scoped input at each lifecycle step."""

    comptime Input: AnyType
    comptime A: Movable & Deinitable
    comptime E: Movable & Deinitable

    def poll(
        mut self,
        input: Self.Input,
        mut context: RunContext,
    ) -> Optional[Outcome[Self.A, FailureReason[Self.E]]]:
        ...

    def request_interrupt(mut self):
        pass

    def settle_driver_loss(
        mut self, input: Self.Input
    ) -> FailureReason[Self.E]:
        """Retire accepted work synchronously when the scoped driver is dropped.
        """
        return FailureReason[Self.E].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


@fieldwise_init
struct _BorrowedPending[Op: BorrowedPendingOperation, origin: ImmOrigin](
    PendingOperation
):
    comptime A = Self.Op.A
    comptime E = FailureReason[Self.Op.E]
    var _input: Pointer[Self.Op.Input, Self.origin]
    var _state: Self.Op

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        return self._state.poll(self._input[], context)

    def request_interrupt(mut self):
        self._state.request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        return self._state.settle_driver_loss(self._input[])


def _start_borrowed_pending[
    Op: BorrowedPendingOperation,
    R: HasMemory & Deinitable,
    origin: ImmOrigin,
    factory: def(Op.Input, mut R) thin -> Op,
](
    descriptor: NoneType, mut env: BorrowedEnvironment[Op.Input, R, origin]
) -> _BorrowedPending[Op, origin]:
    return _BorrowedPending(env._input, factory(env._input[], env.base))


def borrowed_pending[
    Op: BorrowedPendingOperation,
    R: HasMemory & Deinitable,
    origin: ImmOrigin,
    Result: Movable & Deinitable,
    factory: def(Op.Input, mut R) thin -> Op,
    on_memory: def(MemoryError) thin -> Op.E,
    use: def[borrow: ImmOrigin](
        var Effect[Op.A, Op.E, BorrowedEnvironment[Op.Input, R, borrow]],
        var BorrowedEnvironment[Op.Input, R, borrow],
    ) thin -> Result,
](
    ref[origin] input: Op.Input, var env: R, mut storage: PreparedMemory
) -> Result:
    """Lend an effect whose admitted operation can read the input across polls.
    """
    require_owned_capture[Op]()
    require_owned_capture[Op.A]()
    require_owned_capture[Op.E]()
    require_owned_capture[R]()
    require_owned_capture[Result]()
    comptime Bound = BorrowedEnvironment[Op.Input, R, origin]
    # The erased frame's sole borrow points to input, held through use. The
    # thin consumer is generic in that origin, and its result owns its data.
    var recipe = Effect[Op.A, Op.E, Bound].unsafe_pending_reason[
        NoneType,
        _BorrowedPending[Op, origin],
        _start_borrowed_pending[Op, R, origin, factory],
        on_memory,
    ](None, storage)
    return use[origin](recipe^, Bound(input, env^))


def _require_trivial[I: Movable]():
    comptime assert conforms_to(
        I, TrivialRegisterPassable
    ), "use bind_input_with for explicit replay of nontrivial input"


@fieldwise_init
struct _PlanStop(Movable):
    var refusal: Optional[MemoryError]


def _check_interruption(context: RunContext) raises _PlanStop:
    if context.interrupted():
        raise _PlanStop(None)


def _require_allocation_root[
    R: HasMemory
](env: R, root: Int,) raises _PlanStop:
    if env.memory()._allocation_identity() != root:
        raise _PlanStop(MemoryError(MemoryError.InvalidLayout))


struct _StaticOperation[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    operation: def(var I, mut R) thin -> Outcome[A, E],
]:
    @staticmethod
    def apply(
        var input: Self.I,
        mut env: Self.R,
        root: Int,
        context: RunContext,
    ) raises _PlanStop -> Outcome[Self.A, Self.E]:
        _check_interruption(context)
        var result = Self.operation(input^, env)
        _require_allocation_root(env, root)
        return result^


comptime Plan[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    operation: def(var I, mut R) thin -> Outcome[A, E],
] = _Plan[I, A, E, R, _StaticOperation[I, A, E, R, operation].apply]


struct _Plan[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    operation: def(
        var I, mut R, Int, RunContext
    ) thin raises _PlanStop -> Outcome[A, E],
](ImplicitlyCopyable, Movable):
    """A static segment; construction never invokes business callbacks.

    Input is supplied as a value when the segment is lowered into an Effect.
    Callback types preserve the same E and R through every bind.
    """

    comptime Result = BoundedExit[Self.A, Self.E, 0]
    comptime Reason = BoundedFailureReason[Self.E, 0]

    def __init__(out self):
        pass

    @staticmethod
    def _chain[
        B: Movable & Deinitable,
        next_step: def(var Self.A, mut Self.R) thin -> Outcome[B, Self.E],
    ](
        var input: Self.I,
        mut env: Self.R,
        root: Int,
        context: RunContext,
    ) raises _PlanStop -> Outcome[B, Self.E]:
        var first = Self.operation(input^, env, root, context)
        var value: Self.A
        try:
            value = first^.take()
        except error:
            return Outcome[B, Self.E].failure(error^)
        return _StaticOperation[Self.A, B, Self.E, Self.R, next_step].apply(
            value^, env, root, context
        )

    def bind[
        B: Movable & Deinitable,
        next_step: def(var Self.A, mut Self.R) thin -> Outcome[B, Self.E],
    ](self) -> _Plan[Self.I, B, Self.E, Self.R, Self._chain[B, next_step]]:
        """Specialize a success continuation without constructing or calling it.
        """
        return _Plan[Self.I, B, Self.E, Self.R, Self._chain[B, next_step]]()

    def bind_effect[
        B: Movable & Deinitable,
        next_step: def(var Self.A, mut Self.R) thin -> Effect[
            B, Self.E, Self.R
        ],
        *,
        child_cleanup_bound: Int = -1,
    ](self) -> _DynamicPlan[
        Self.I,
        _FirstDynamicStep[
            Self.A, B, Self.E, Self.R, next_step, child_cleanup_bound
        ],
        Self.operation,
    ]:
        """Describe a data-dependent recipe factory; invoke it after success."""
        comptime assert (
            child_cleanup_bound >= -1
        ), "child cleanup bound must be nonnegative or unspecified"
        return _DynamicPlan[
            Self.I,
            _FirstDynamicStep[
                Self.A, B, Self.E, Self.R, next_step, child_cleanup_bound
            ],
            Self.operation,
        ]()

    @staticmethod
    def _map_error[
        E2: Movable & Deinitable,
        transform: def(var Self.E) thin -> E2,
    ](
        var input: Self.I,
        mut env: Self.R,
        root: Int,
        context: RunContext,
    ) raises _PlanStop -> Outcome[Self.A, E2]:
        var result = Self.operation(input^, env, root, context)
        var mapped: E2
        try:
            return Outcome[Self.A, E2].success(result^.take())
        except error:
            mapped = transform(error^)
        _require_allocation_root(env, root)
        return Outcome[Self.A, E2].failure(mapped^)

    def map_error[
        E2: Movable & Deinitable,
        transform: def(var Self.E) thin -> E2,
    ](self) -> _Plan[
        Self.I, Self.A, E2, Self.R, Self._map_error[E2, transform]
    ]:
        """Specialize a non-raising error mapper; success bypasses the mapper.
        """
        return _Plan[
            Self.I, Self.A, E2, Self.R, Self._map_error[E2, transform]
        ]()

    @staticmethod
    def _recover[
        handler: def(var Self.E) thin -> Outcome[Self.A, Self.E],
    ](
        var input: Self.I,
        mut env: Self.R,
        root: Int,
        context: RunContext,
    ) raises _PlanStop -> Outcome[Self.A, Self.E]:
        var result = Self.operation(input^, env, root, context)
        try:
            return Outcome[Self.A, Self.E].success(result^.take())
        except error:
            _check_interruption(context)
            _require_allocation_root(env, root)
            var recovered = handler(error^)
            _require_allocation_root(env, root)
            _check_interruption(context)
            return recovered^

    def recover[
        handler: def(var Self.E) thin -> Outcome[Self.A, Self.E],
    ](self) -> _Plan[Self.I, Self.A, Self.E, Self.R, Self._recover[handler]]:
        """Specialize recovery for an expected failure in the static segment."""
        return _Plan[Self.I, Self.A, Self.E, Self.R, Self._recover[handler]]()

    @staticmethod
    def _either(
        var input: Self.I,
        mut env: Self.R,
        root: Int,
        context: RunContext,
    ) raises _PlanStop -> Outcome[Outcome[Self.A, Self.E], Self.E]:
        return Outcome[Outcome[Self.A, Self.E], Self.E].success(
            Self.operation(input^, env, root, context)
        )

    def either(
        self,
    ) -> _Plan[Self.I, Outcome[Self.A, Self.E], Self.E, Self.R, Self._either]:
        """Capture an expected outcome as A; interruption/refusal still stops.
        """
        return _Plan[
            Self.I, Outcome[Self.A, Self.E], Self.E, Self.R, Self._either
        ]()

    @staticmethod
    def _option(
        var input: Self.I,
        mut env: Self.R,
        root: Int,
        context: RunContext,
    ) raises _PlanStop -> Outcome[Optional[Self.A], Self.E]:
        var result = Self.operation(input^, env, root, context)
        try:
            return Outcome[Optional[Self.A], Self.E].success(result^.take())
        except error:
            return Outcome[Optional[Self.A], Self.E].success(None)

    def option(
        self,
    ) -> _Plan[Self.I, Optional[Self.A], Self.E, Self.R, Self._option]:
        """Keep success or discard expected E; runtime failures pass through."""
        return _Plan[Self.I, Optional[Self.A], Self.E, Self.R, Self._option]()

    @staticmethod
    def _replay(
        input: Self.I,
        mut env: Self.R,
        mut context: RunContext,
    ) -> Self.Result where conforms_to(Self.I, Copyable):
        return Self._invoke(input.copy(), env, context)

    def bind_input[
        on_memory: def(MemoryError) thin -> Self.E,
    ](self, var input: Self.I, mut storage: PreparedMemory) -> Effect[
        Self.A, Self.E, Self.R
    ] where conforms_to(Self.I, Copyable):
        """Admit a reusable input capture; run callbacks only through Effect.run.

        I must be trivially register passable; each run copies I. Storage refusal becomes E at the run boundary and
        skips the input copy and all business callbacks.
        """
        _require_trivial[Self.I]()
        return Effect[Self.A, Self.E, Self.R].leaf_context_bounded[
            Self.I, 0, Self._replay, on_memory
        ](input^, storage)

    def bind_input_once[
        on_memory: def(MemoryError) thin -> Self.E,
    ](self, var input: Self.I, mut storage: PreparedMemory) -> Effect[
        Self.A, Self.E, Self.R
    ]:
        """Transfer input into one claim; output refusal preserves that claim.

        A successful claim moves I into the operation. Later runs report a
        consumed-callback defect without invoking the operation.
        """
        require_owned_capture[Self.I]()
        return Effect[Self.A, Self.E, Self.R]._unsafe_leaf_once_context[
            Self.I, Self._invoke_once, on_memory
        ](input^, storage)

    @staticmethod
    def _replay_using[
        replay: def(Self.I, mut Self.R) thin -> Outcome[Self.I, Self.E],
    ](input: Self.I, mut env: Self.R, mut context: RunContext) -> Self.Result:
        # The graph retains the original allocation root throughout this call.
        var original_root = env.memory()._allocation_identity()
        var fresh = replay(input, env)
        if env.memory()._allocation_identity() != original_root:
            return Self.Result.failure(
                Self.Reason.refused(Refusal(0, 0, 0, MemoryError.InvalidLayout))
            )
        try:
            var value = fresh^.take()
            return Self._invoke(value^, env, context)
        except error:
            return Self.Result.failure(Self.Reason.expected(error^))

    def bind_input_with[
        replay: def(Self.I, mut Self.R) thin -> Outcome[Self.I, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](self, var input: Self.I, mut storage: PreparedMemory) -> Effect[
        Self.A, Self.E, Self.R
    ]:
        """Admit a capture and replay it through the invocation's R.

        Replay owns its admission policy. A replay failure skips the business
        callback and returns the same E. The stored input is borrowed, never
        copied or consumed by this adapter.
        """
        return Effect[Self.A, Self.E, Self.R].leaf_context_bounded[
            Self.I, 0, Self._replay_using[replay], on_memory
        ](input^, storage)

    @staticmethod
    def _invoke_once(
        var input: Self.I, mut env: Self.R, mut context: RunContext
    ) -> Exit[Self.A, Self.E]:
        var bounded = Self._invoke(input^, env, context)
        try:
            return Exit[Self.A, Self.E].success(bounded^.take())
        except reason:
            return Exit[Self.A, Self.E].failure(reason^.into_reason())

    @staticmethod
    def _invoke(
        var input: Self.I, mut env: Self.R, mut context: RunContext
    ) -> Self.Result:
        # The graph retains this root across every callback fused into a leaf.
        var root = env.memory()._allocation_identity()
        var result: Outcome[Self.A, Self.E]
        try:
            result = Self.operation(input^, env, root, context)
        except stop:
            if case .some(error) = stop.refusal:
                return Self.Result.failure(
                    Self.Reason.refused(
                        Refusal(error.requested, error.available, 0, error.code)
                    )
                )
            return Self.Result.failure(Self.Reason.interrupted())
        try:
            return Self.Result.success(result^.take())
        except error:
            return Self.Result.failure(Self.Reason.expected(error^))


def leaf[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    operation: def(var I, mut R) thin -> Outcome[A, E],
]() -> Plan[I, A, E, R, operation]:
    """Declare a cold leaf; owned captures are supplied later as I."""
    return Plan[I, A, E, R, operation]()


def _prepared_input[
    I: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](var input: I, mut env: R,) -> Outcome[I, E]:
    return Outcome[I, E].success(input^)


def prepared[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    factory: def(var I, mut R) thin -> Effect[A, E, R],
    *,
    child_cleanup_bound: Int = -1,
]() -> DynamicPlan[
    I,
    I,
    A,
    E,
    R,
    _prepared_input[I, E, R],
    factory,
    child_cleanup_bound=child_cleanup_bound,
]:
    """Describe an existing Effect constructor without invoking it.

    Named factories retain the constructor's service, scope, provider and
    scheduling constraints. Input admission and composition use the same
    DynamicPlan machinery as bind_effect; execution supplies the current R.
    """
    comptime assert (
        child_cleanup_bound >= -1
    ), "child cleanup bound must be nonnegative or unspecified"
    return DynamicPlan[
        I,
        I,
        A,
        E,
        R,
        _prepared_input[I, E, R],
        factory,
        child_cleanup_bound=child_cleanup_bound,
    ]()


trait Leaf(Deinitable, Movable):
    """An owned operation with declared success, error and environment roles."""

    comptime A: Movable & Deinitable
    comptime E: Movable & Deinitable
    comptime R: HasMemory

    def apply(self, mut env: Self.R) -> Outcome[Self.A, Self.E]:
        ...

    def effect[
        on_memory: def(MemoryError) thin -> Self.E,
    ](var self, mut storage: PreparedMemory) -> Effect[Self.A, Self.E, Self.R]:
        """Admit an owned operation without invoking it. Runs borrow the capture.
        """
        return Effect[Self.A, Self.E, Self.R].leaf[
            Self, _apply_leaf[Self], on_memory
        ](self^, storage)


def _apply_leaf[L: Leaf](operation: L, mut env: L.R) -> Outcome[L.A, L.E]:
    return operation.apply(env)


trait RaisingLeaf(Deinitable, Movable):
    """An owned named operation whose typed raise becomes expected E only."""

    comptime A: Movable & Deinitable
    comptime E: Movable & Deinitable
    comptime R: HasMemory

    def apply(self, mut env: Self.R) raises Self.E -> Self.A:
        ...

    def effect[
        on_memory: def(MemoryError) thin -> Self.E
    ](var self, mut storage: PreparedMemory,) -> Effect[Self.A, Self.E, Self.R]:
        """Admit a reusable capture without invoking the author operation."""
        return Effect[Self.A, Self.E, Self.R].leaf[
            Self, _apply_raising_leaf[Self], on_memory
        ](self^, storage)

    @staticmethod
    def plan() -> Plan[Self, Self.A, Self.E, Self.R, _run_raising_leaf[Self]]:
        """Infer this author's roles for the existing static Plan machinery."""
        return leaf[Self]()


def _apply_raising_leaf[
    L: RaisingLeaf
](operation: L, mut env: L.R) -> Outcome[L.A, L.E]:
    try:
        return Outcome[L.A, L.E].success(operation.apply(env))
    except expected:
        return Outcome[L.A, L.E].failure(expected^)


def _run_raising_leaf[
    L: RaisingLeaf
](var operation: L, mut env: L.R) -> Outcome[L.A, L.E]:
    return _apply_raising_leaf(operation, env)


def leaf[L: RaisingLeaf]() -> Plan[L, L.A, L.E, L.R, _run_raising_leaf[L]]:
    """Describe a typed raising author; supply its owned input at lowering.

    bind_input_once transfers an affine author once. bind_input_with uses the
    caller's explicit replay policy. Callbacks stay cold until interpretation.
    """
    require_owned_capture[L]()
    require_owned_capture[L.A]()
    require_owned_capture[L.E]()
    require_owned_capture[L.R]()
    return Plan[L, L.A, L.E, L.R, _run_raising_leaf[L]]()


struct _Branch[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    condition: def(I, R) thin -> Bool,
    when_true: def(var I, mut R) thin -> Outcome[A, E],
    when_false: def(var I, mut R) thin -> Outcome[A, E],
]:
    @staticmethod
    def apply(
        var input: Self.I,
        mut env: Self.R,
        root: Int,
        context: RunContext,
    ) raises _PlanStop -> Outcome[Self.A, Self.E]:
        _check_interruption(context)
        var selected = Self.condition(input, env)
        _require_allocation_root(env, root)
        _check_interruption(context)
        var result: Outcome[Self.A, Self.E]
        if selected:
            result = Self.when_true(input^, env)
        else:
            result = Self.when_false(input^, env)
        _require_allocation_root(env, root)
        return result^


def branch[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    condition: def(I, R) thin -> Bool,
    when_true: def(var I, mut R) thin -> Outcome[A, E],
    when_false: def(var I, mut R) thin -> Outcome[A, E],
]() -> _Plan[
    I, A, E, R, _Branch[I, A, E, R, condition, when_true, when_false].apply
]:
    """Check both arms statically and invoke only the selected arm at run time.
    """
    return _Plan[
        I, A, E, R, _Branch[I, A, E, R, condition, when_true, when_false].apply
    ]()


struct _Loop[
    S: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    condition: def(S, R) thin -> Bool,
    body: def(var S, mut R) thin -> Outcome[S, E],
]:
    @staticmethod
    def apply(
        var state: Self.S,
        mut env: Self.R,
        root: Int,
        context: RunContext,
    ) raises _PlanStop -> Outcome[Self.S, Self.E]:
        while True:
            _check_interruption(context)
            var keep_going = Self.condition(state, env)
            _require_allocation_root(env, root)
            if not keep_going:
                return Outcome[Self.S, Self.E].success(state^)
            var result = _StaticOperation[
                Self.S, Self.S, Self.E, Self.R, Self.body
            ].apply(state^, env, root, context)
            try:
                state = result^.take()
            except error:
                return Outcome[Self.S, Self.E].failure(error^)


def loop[
    S: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    condition: def(S, R) thin -> Bool,
    body: def(var S, mut R) thin -> Outcome[S, E],
]() -> _Plan[S, S, E, R, _Loop[S, E, R, condition, body].apply]:
    """Specialize a state-preserving loop with constant interpreter stack use.
    """
    return _Plan[S, S, E, R, _Loop[S, E, R, condition, body].apply]()


def loop[
    S: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    condition: def(S, R) thin -> Bool,
    body: def(var S, mut R) thin -> Effect[S, E, R],
]() -> _DynamicPlan[
    S,
    _EffectLoopStep[S, E, R, condition, body],
    _StaticOperation[S, S, E, R, _prepared_input[S, E, R]].apply,
]:
    """Describe a guarded loop whose body may suspend and own cleanup."""
    return _DynamicPlan[
        S,
        _EffectLoopStep[S, E, R, condition, body],
        _StaticOperation[S, S, E, R, _prepared_input[S, E, R]].apply,
    ]()


struct _Delay[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    operation: def(var I, mut R) thin raises E -> A,
]:
    @staticmethod
    def apply(var input: Self.I, mut env: Self.R) -> Outcome[Self.A, Self.E]:
        try:
            return Outcome[Self.A, Self.E].success(Self.operation(input^, env))
        except error:
            return Outcome[Self.A, Self.E].failure(error^)


def delay[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    operation: def(var I, mut R) thin raises E -> A,
]() -> Plan[I, A, E, R, _Delay[I, A, E, R, operation].apply]:
    """Delay a typed raising operation and capture its E in the terminal arm."""
    return Plan[I, A, E, R, _Delay[I, A, E, R, operation].apply]()


trait _DynamicSteps:
    comptime Input: Movable & Deinitable
    comptime Output: Movable & Deinitable
    comptime InputError: Movable & Deinitable
    comptime ErrorType: Movable & Deinitable
    comptime Environment: HasMemory

    @staticmethod
    def input_memory[
        on_memory: def(MemoryError) thin -> Self.ErrorType
    ](error: MemoryError,) -> Self.InputError:
        ...

    @staticmethod
    def append[
        on_memory: def(MemoryError) thin -> Self.ErrorType
    ](
        var effect: Effect[Self.Input, Self.InputError, Self.Environment],
        mut storage: PreparedMemory,
    ) -> Effect[Self.Output, Self.ErrorType, Self.Environment]:
        ...


struct _EffectLoopStep[
    S: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    condition: def(S, R) thin -> Bool,
    body: def(var S, mut R) thin -> Effect[S, E, R],
](_DynamicSteps):
    comptime Input = Self.S
    comptime Output = Self.S
    comptime InputError = Self.E
    comptime ErrorType = Self.E
    comptime Environment = Self.R

    @staticmethod
    def input_memory[
        on_memory: def(MemoryError) thin -> Self.E
    ](error: MemoryError,) -> Self.E:
        return on_memory(error)

    @staticmethod
    def append[
        on_memory: def(MemoryError) thin -> Self.E
    ](
        var effect: Effect[Self.S, Self.E, Self.R],
        mut storage: PreparedMemory,
    ) -> Effect[Self.S, Self.E, Self.R]:
        return iterate[
            Self.S, Self.E, Self.R, Self.condition, Self.body, on_memory
        ](effect^, storage)


struct _FirstDynamicStep[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    next_step: def(var A, mut R) thin -> Effect[B, E, R],
    child_cleanup_bound: Int,
](_DynamicSteps):
    comptime Input = Self.A
    comptime Output = Self.B
    comptime InputError = Self.E
    comptime ErrorType = Self.E
    comptime Environment = Self.R

    @staticmethod
    def input_memory[
        on_memory: def(MemoryError) thin -> Self.E
    ](error: MemoryError) -> Self.E:
        return on_memory(error)

    @staticmethod
    def append[
        on_memory: def(MemoryError) thin -> Self.E
    ](
        var effect: Effect[Self.A, Self.E, Self.R], mut storage: PreparedMemory
    ) -> Effect[Self.B, Self.E, Self.R]:
        return effect^.bind[
            Self.B,
            Self.next_step,
            on_memory,
            child_cleanup_bound=Self.child_cleanup_bound,
        ](storage)


struct _AppendDynamicStep[
    Steps: _DynamicSteps,
    A: Movable & Deinitable,
    next_step: def(var Steps.Output, mut Steps.Environment) thin -> Effect[
        A, Steps.ErrorType, Steps.Environment
    ],
    child_cleanup_bound: Int,
](_DynamicSteps):
    comptime Input = Self.Steps.Input
    comptime Output = Self.A
    comptime InputError = Self.Steps.InputError
    comptime ErrorType = Self.Steps.ErrorType
    comptime Environment = Self.Steps.Environment

    @staticmethod
    def input_memory[
        on_memory: def(MemoryError) thin -> Self.ErrorType
    ](error: MemoryError,) -> Self.InputError:
        return Self.Steps.input_memory[on_memory](error)

    @staticmethod
    def append[
        on_memory: def(MemoryError) thin -> Self.ErrorType
    ](
        var effect: Effect[Self.Input, Self.InputError, Self.Environment],
        mut storage: PreparedMemory,
    ) -> Effect[Self.Output, Self.ErrorType, Self.Environment]:
        var prefix = Self.Steps.append[on_memory](effect^, storage)
        return prefix^.bind[
            Self.Output,
            Self.next_step,
            on_memory,
            child_cleanup_bound=Self.child_cleanup_bound,
        ](storage)


struct _AppendOutcomeStep[
    Steps: _DynamicSteps,
    A: Movable & Deinitable,
    next_step: def(var Steps.Output, mut Steps.Environment) thin -> Outcome[
        A, Steps.ErrorType
    ],
](_DynamicSteps):
    comptime Input = Self.Steps.Input
    comptime Output = Self.A
    comptime InputError = Self.Steps.InputError
    comptime ErrorType = Self.Steps.ErrorType
    comptime Environment = Self.Steps.Environment

    @staticmethod
    def input_memory[
        on_memory: def(MemoryError) thin -> Self.ErrorType
    ](error: MemoryError,) -> Self.InputError:
        return Self.Steps.input_memory[on_memory](error)

    @staticmethod
    def append[
        on_memory: def(MemoryError) thin -> Self.ErrorType
    ](
        var effect: Effect[Self.Input, Self.InputError, Self.Environment],
        mut storage: PreparedMemory,
    ) -> Effect[Self.Output, Self.ErrorType, Self.Environment]:
        var prefix = Self.Steps.append[on_memory](effect^, storage)
        return prefix^._bind_outcome[Self.Output, Self.next_step, on_memory](
            storage
        )


struct _AppendRecoveryStep[
    Steps: _DynamicSteps,
    handler: def(var Steps.ErrorType) thin -> Outcome[
        Steps.Output, Steps.ErrorType
    ],
](_DynamicSteps):
    comptime Input = Self.Steps.Input
    comptime Output = Self.Steps.Output
    comptime InputError = Self.Steps.InputError
    comptime ErrorType = Self.Steps.ErrorType
    comptime Environment = Self.Steps.Environment

    @staticmethod
    def input_memory[
        on_memory: def(MemoryError) thin -> Self.ErrorType
    ](error: MemoryError,) -> Self.InputError:
        return Self.Steps.input_memory[on_memory](error)

    @staticmethod
    def append[
        on_memory: def(MemoryError) thin -> Self.ErrorType,
    ](
        var effect: Effect[Self.Input, Self.InputError, Self.Environment],
        mut storage: PreparedMemory,
    ) -> Effect[Self.Output, Self.ErrorType, Self.Environment]:
        var prefix = Self.Steps.append[on_memory](effect^, storage)
        return prefix^.recover[Self.handler, on_memory](storage)


struct _EitherStep[Steps: _DynamicSteps](_DynamicSteps):
    comptime Input = Self.Steps.Input
    comptime Output = Outcome[Self.Steps.Output, Self.Steps.ErrorType]
    comptime InputError = Self.Steps.InputError
    comptime ErrorType = Self.Steps.ErrorType
    comptime Environment = Self.Steps.Environment

    @staticmethod
    def input_memory[
        on_memory: def(MemoryError) thin -> Self.ErrorType
    ](error: MemoryError,) -> Self.InputError:
        return Self.Steps.input_memory[on_memory](error)

    @staticmethod
    def append[
        on_memory: def(MemoryError) thin -> Self.ErrorType
    ](
        var effect: Effect[Self.Input, Self.InputError, Self.Environment],
        mut storage: PreparedMemory,
    ) -> Effect[Self.Output, Self.ErrorType, Self.Environment]:
        var prefix = Self.Steps.append[on_memory](effect^, storage)
        return prefix^.either[on_memory](storage)


struct _OptionStep[Steps: _DynamicSteps](_DynamicSteps):
    comptime Input = Self.Steps.Input
    comptime Output = Optional[Self.Steps.Output]
    comptime InputError = Self.Steps.InputError
    comptime ErrorType = Self.Steps.ErrorType
    comptime Environment = Self.Steps.Environment

    @staticmethod
    def input_memory[
        on_memory: def(MemoryError) thin -> Self.ErrorType
    ](error: MemoryError,) -> Self.InputError:
        return Self.Steps.input_memory[on_memory](error)

    @staticmethod
    def append[
        on_memory: def(MemoryError) thin -> Self.ErrorType
    ](
        var effect: Effect[Self.Input, Self.InputError, Self.Environment],
        mut storage: PreparedMemory,
    ) -> Effect[Self.Output, Self.ErrorType, Self.Environment]:
        var prefix = Self.Steps.append[on_memory](effect^, storage)
        return prefix^.option[on_memory](storage)


struct _AppendErrorMap[
    Steps: _DynamicSteps,
    E: Movable & Deinitable,
    transform: def(var Steps.ErrorType) thin -> E,
    source_on_memory: def(MemoryError) thin -> Steps.ErrorType,
    cleanup_bound: Int,
](_DynamicSteps):
    comptime Input = Self.Steps.Input
    comptime Output = Self.Steps.Output
    comptime InputError = Self.Steps.InputError
    comptime ErrorType = Self.E
    comptime Environment = Self.Steps.Environment

    @staticmethod
    def input_memory[
        on_memory: def(MemoryError) thin -> Self.E
    ](error: MemoryError) -> Self.InputError:
        return Self.Steps.input_memory[Self.source_on_memory](error)

    @staticmethod
    def append[
        on_memory: def(MemoryError) thin -> Self.E
    ](
        var effect: Effect[Self.Input, Self.InputError, Self.Environment],
        mut storage: PreparedMemory,
    ) -> Effect[Self.Output, Self.E, Self.Environment]:
        var prefix = Self.Steps.append[Self.source_on_memory](effect^, storage)
        return prefix^.map_error[
            Self.E, Self.transform, on_memory, Self.cleanup_bound
        ](storage)


comptime DynamicPlan[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    start: def(var I, mut R) thin -> Outcome[A, E],
    next_step: def(var A, mut R) thin -> Effect[B, E, R],
    *,
    child_cleanup_bound: Int = -1,
] = _DynamicPlan[
    I,
    _FirstDynamicStep[A, B, E, R, next_step, child_cleanup_bound],
    _StaticOperation[I, A, E, R, start].apply,
]


struct _DynamicPlan[
    I: Movable & Deinitable,
    Steps: _DynamicSteps,
    start: def(
        var I, mut Steps.Environment, Int, RunContext
    ) thin raises _PlanStop -> Outcome[Steps.Input, Steps.InputError],
](ImplicitlyCopyable, Movable):
    """A static segment followed by typed runtime recipe factories."""

    comptime A = Self.Steps.Input
    comptime B = Self.Steps.Output
    comptime E = Self.Steps.ErrorType
    comptime R = Self.Steps.Environment

    def __init__(out self):
        pass

    def bind[
        C: Movable & Deinitable,
        next_step: def(var Self.B, mut Self.R) thin -> Outcome[C, Self.E],
    ](self) -> _DynamicPlan[
        Self.I, _AppendOutcomeStep[Self.Steps, C, next_step], Self.start
    ]:
        """Append a typed outcome continuation after a runtime recipe."""
        return _DynamicPlan[
            Self.I, _AppendOutcomeStep[Self.Steps, C, next_step], Self.start
        ]()

    def bind_effect[
        C: Movable & Deinitable,
        next_step: def(var Self.B, mut Self.R) thin -> Effect[
            C, Self.E, Self.R
        ],
        *,
        child_cleanup_bound: Int = -1,
    ](self) -> _DynamicPlan[
        Self.I,
        _AppendDynamicStep[Self.Steps, C, next_step, child_cleanup_bound],
        Self.start,
    ]:
        """Append another factory to the plan without invoking any of them."""
        comptime assert (
            child_cleanup_bound >= -1
        ), "child cleanup bound must be nonnegative or unspecified"
        return _DynamicPlan[
            Self.I,
            _AppendDynamicStep[Self.Steps, C, next_step, child_cleanup_bound],
            Self.start,
        ]()

    def recover[
        handler: def(var Self.E) thin -> Outcome[Self.B, Self.E],
    ](self) -> _DynamicPlan[
        Self.I, _AppendRecoveryStep[Self.Steps, handler], Self.start
    ]:
        """Handle an expected failure from the prefix and preserve runtime failures.
        """
        return _DynamicPlan[
            Self.I, _AppendRecoveryStep[Self.Steps, handler], Self.start
        ]()

    def map_error[
        E2: Movable & Deinitable,
        transform: def(var Self.E) thin -> E2,
        source_on_memory: def(MemoryError) thin -> Self.E,
        *,
        cleanup_bound: Int = -1 if E2 == Self.E else 0,
    ](self) -> _DynamicPlan[
        Self.I,
        _AppendErrorMap[
            Self.Steps, E2, transform, source_on_memory, cleanup_bound
        ],
        Self.start,
    ]:
        """Map the prefix's typed errors and keep its admitted cleanup bound."""
        comptime assert cleanup_bound >= 0 or (
            E2 == Self.E and cleanup_bound == -1
        ), "cleanup bound must be nonnegative for a type-changing mapper"
        return _DynamicPlan[
            Self.I,
            _AppendErrorMap[
                Self.Steps, E2, transform, source_on_memory, cleanup_bound
            ],
            Self.start,
        ]()

    def either(
        self,
    ) -> _DynamicPlan[Self.I, _EitherStep[Self.Steps], Self.start]:
        """Capture expected outcomes using the core Effect combinator."""
        return _DynamicPlan[Self.I, _EitherStep[Self.Steps], Self.start]()

    def option(
        self,
    ) -> _DynamicPlan[Self.I, _OptionStep[Self.Steps], Self.start]:
        """Discard only expected E, preserving runtime failure and cleanup."""
        return _DynamicPlan[Self.I, _OptionStep[Self.Steps], Self.start]()

    def bind_input[
        on_memory: def(MemoryError) thin -> Self.E,
    ](self, var input: Self.I, mut storage: PreparedMemory) -> Effect[
        Self.B, Self.E, Self.R
    ] where conforms_to(Self.I, Copyable):
        """Admit the segment and continuation; the run admits dynamic frames."""
        var first = _Plan[
            Self.I, Self.A, Self.Steps.InputError, Self.R, Self.start
        ]().bind_input[Self.Steps.input_memory[on_memory]](input^, storage)
        return Self.Steps.append[on_memory](first^, storage)

    def bind_input_with[
        replay: def(Self.I, mut Self.R) thin -> Outcome[
            Self.I, Self.Steps.InputError
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](self, var input: Self.I, mut storage: PreparedMemory) -> Effect[
        Self.B, Self.E, Self.R
    ]:
        """Replay input through R, then admit the selected runtime recipe."""
        var first = _Plan[
            Self.I, Self.A, Self.Steps.InputError, Self.R, Self.start
        ]().bind_input_with[replay, Self.Steps.input_memory[on_memory]](
            input^, storage
        )
        return Self.Steps.append[on_memory](first^, storage)

    def bind_input_once[
        on_memory: def(MemoryError) thin -> Self.E,
    ](self, var input: Self.I, mut storage: PreparedMemory) -> Effect[
        Self.B, Self.E, Self.R
    ]:
        """Claim owned input once before constructing the dynamic recipe."""
        var first = _Plan[
            Self.I, Self.A, Self.Steps.InputError, Self.R, Self.start
        ]().bind_input_once[Self.Steps.input_memory[on_memory]](input^, storage)
        return Self.Steps.append[on_memory](first^, storage)


trait EffectEnvironment(HasMemory):
    """Typed Mojo environment contract corresponding to Rust's EffectEnvironment.
    """

    pass


trait EffectErrorLabel(Movable):
    """Typed error-label contract corresponding to Rust's EffectErrorLabel."""

    def error_label(self) -> StaticString:
        ...


@fieldwise_init
struct DynamicRunContract(Copyable, Movable):
    """Declared dynamic execution budget (work frames, cleanup frames, depth).
    """

    var max_frames: Int
    var cleanup_frames: Int
    var max_depth: Int

    @staticmethod
    def unbounded() -> Self:
        return Self(-1, -1, -1)

    def is_bounded(self) -> Bool:
        return self.max_frames >= 0


trait Bindable(Deinitable, Movable):
    """Value that can be bound into a sequential/scoped authoring workflow."""

    comptime Value: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Environment: HasMemory


trait AsyncBindable(Deinitable, Movable):
    """Async-context value bindable inside a MacroContext / Workflow body."""

    comptime Value: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Environment: HasMemory


trait StoredBindable(Deinitable, Movable):
    """Prepared-storage bindable value preserving explicit R-backed admission.
    """

    comptime Value: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Environment: HasMemory


__extension Effect(Bindable, AsyncBindable, StoredBindable):
    def into_bound_effect(deinit self) -> Self:
        return self^

    def into_async_effect(deinit self) -> Self:
        return self^

    def into_stored_effect(deinit self) -> Self:
        return self^


@fieldwise_init
struct MacroContext[E: Movable & Deinitable, R: HasMemory & Deinitable](
    Movable
):
    """Explicit authoring context for Mojo DSL / Workflow bodies."""

    var _memory: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self._memory

    def bind[
        A: Movable & Deinitable
    ](self, var item: Effect[A, Self.E, Self.R]) -> Effect[A, Self.E, Self.R]:
        return item^

    def bind_async[
        A: Movable & Deinitable
    ](self, var item: Effect[A, Self.E, Self.R]) -> Effect[A, Self.E, Self.R]:
        return item^

    def bind_stored[
        A: Movable & Deinitable
    ](self, var item: Effect[A, Self.E, Self.R]) -> Effect[A, Self.E, Self.R]:
        return item^


@fieldwise_init
struct Workflow[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable):
    """Composable sequential workflow authoring wrapper over Effect[A, E, R]."""

    var _effect: Effect[Self.A, Self.E, Self.R]

    @staticmethod
    def from_effect(var effect: Effect[Self.A, Self.E, Self.R]) -> Self:
        return Self(effect^)

    def into_effect(deinit self) -> Effect[Self.A, Self.E, Self.R]:
        return self._effect^

    def run[
        P: FailurePolicy
    ](self, mut environment: Self.R, policy: P) -> Outcome[
        Self.A, Self.E
    ] where (P.E == Self.E):
        return self._effect.run(environment, policy)
