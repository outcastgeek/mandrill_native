"""Lazy typed service construction within an explicitly owned scope.

Layer constructors admit their recipe captures without invoking business work.
Merge builds left before right in the same scope, matching the Rust contract.
"""
from ..core.defect import LibraryDefect
from .owner import ScopeOwner, ScopeFinalization, ResourceValue
from .shared import SharedScope
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    ErasedLease,
    SharedErasedLease,
)
from ..core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    Refusal,
    CleanupCustody,
)

from ..core.computation import (
    Effect,
    HasMemory,
    Exit,
    _GraphState,
    _capacity_exit,
    _capacity_reason,
)
from ..runtime.poll import RunContext, PendingOperation, ComposedOperation
from ..core.capture import require_owned_capture, UnsafeAuditedCapture

comptime _LayerPointer = Pointer[UInt8, MutUnsafeUntrackedOrigin]


def _merge_layer_rejection[
    A: Movable & Deinitable, E: Movable & Deinitable
](var built: Exit[A, E], var rejected: FailureReason[E],) -> Exit[A, E]:
    var primary: PrimaryOutcome[E]
    var cleanups = CleanupCustody[E]()
    try:
        _ = built^.take()
        return Exit[A, E].failure(rejected^)
    except reason:
        try:
            primary = reason^.into_primary()
        except compound:
            var original, prior = compound^._take_parts()
            primary = original^
            cleanups = prior^
    try:
        _ = rejected^.into_primary()
    except compound:
        var rejected_primary, rejected_cleanups = compound^._take_parts()
        _ = rejected_primary^
        cleanups.append_custody(rejected_cleanups^)
    var report = ScopeFinalization[E](primary^)
    report.cleanups = cleanups^
    var failure = report^.into_reason()
    return Exit[A, E].failure(failure.take())


def _lift_layer[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Outcome[A, E]) -> Exit[A, E]:
    try:
        return Exit[A, E].success(outcome^.take())
    except error:
        return Exit[A, E].failure(FailureReason[E].expected(error^))


def _layer_refused[
    A: Movable & Deinitable, E: Movable & Deinitable
](error: MemoryError) -> Exit[A, E]:
    return Exit[A, E].failure(
        FailureReason[E].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )
    )


struct _LayerBuild[E: Movable & Deinitable, O: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _unsafe_storage: ErasedLease
    var _unsafe_invoke: def(_LayerPointer, mut RunContext) thin -> Optional[
        Exit[Self.O, Self.E]
    ]
    var _unsafe_loss: def(_LayerPointer) thin -> FailureReason[Self.E]
    var _unsafe_interrupt: def(_LayerPointer) thin -> None

    def __init__(
        out self,
        *,
        var unsafe_storage: ErasedLease,
        unsafe_invoke: def(_LayerPointer, mut RunContext) thin -> Optional[
            Exit[Self.O, Self.E]
        ],
        unsafe_loss: def(_LayerPointer) thin -> FailureReason[Self.E],
        unsafe_interrupt: def(_LayerPointer) thin -> None,
    ):
        # Caller pairs the stored layout with its callbacks and retains
        # any borrowed graph/environment owners until this build retires.
        self._unsafe_storage = unsafe_storage^
        self._unsafe_invoke = unsafe_invoke
        self._unsafe_loss = unsafe_loss
        self._unsafe_interrupt = unsafe_interrupt

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.O]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.O, Self.E]]:
        return self._unsafe_invoke(self._unsafe_storage._unsafe_data(), context)

    def settle_driver_loss(mut self) -> FailureReason[Self.E]:
        return self._unsafe_loss(self._unsafe_storage._unsafe_data())

    def request_interrupt(mut self):
        self._unsafe_interrupt(self._unsafe_storage._unsafe_data())


struct Layer[
    I: Movable & Deinitable, E: Movable & Deinitable, O: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var _unsafe_capture: Optional[SharedErasedLease]
    var _unsafe_invoke: def(
        _LayerPointer, mut ScopeOwner[Self.E], mut Self.I
    ) thin -> Exit[Self.O, Self.E]
    var _unsafe_context_invoke: Optional[
        def(
            _LayerPointer, mut ScopeOwner[Self.E], mut Self.I, mut RunContext
        ) thin -> Exit[Self.O, Self.E]
    ]
    var _unsafe_pending_start: Optional[
        def(
            _LayerPointer,
            mut ScopeOwner[Self.E],
            mut Self.I,
            PreparedMemory,
            PreparedMemory,
        ) thin -> Exit[_LayerBuild[Self.E, Self.O], Self.E]
    ]
    var _unsafe_shared_start: Optional[
        def(
            _LayerPointer,
            SharedScope[Self.E],
            mut Self.I,
            PreparedMemory,
            PreparedMemory,
        ) thin -> Exit[_LayerBuild[Self.E, Self.O], Self.E]
    ]
    var _refusal: Optional[MemoryError]
    var _on_memory: def(MemoryError) thin -> Self.E

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.I]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.O]()

    def __init__(
        out self,
        invoke: def(
            _LayerPointer, mut ScopeOwner[Self.E], mut Self.I
        ) thin -> Exit[Self.O, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ):
        # Safe factories replace this refused shell only after typed admission.
        self._unsafe_capture = None
        self._unsafe_context_invoke = None
        self._unsafe_pending_start = None
        self._unsafe_shared_start = None
        self._unsafe_invoke = invoke
        self._refusal = MemoryError(MemoryError.InvalidLayout)
        self._on_memory = on_memory

    def try_clone(self) raises MemoryError -> Self:
        """Retain the same cold recipe; each build still creates fresh services.
        """
        var result = Self(self._unsafe_invoke, self._on_memory)
        if self._unsafe_capture:
            result._unsafe_capture = self._unsafe_capture.value().try_clone()
        result._unsafe_context_invoke = self._unsafe_context_invoke.copy()
        result._unsafe_pending_start = self._unsafe_pending_start.copy()
        result._unsafe_shared_start = self._unsafe_shared_start.copy()
        result._refusal = self._refusal.copy()
        return result^

    @staticmethod
    def new[
        Input: HasMemory & Deinitable = Self.I,
        *,
        C: Movable & Deinitable,
        build: def(C, SharedScope[Self.E], mut Input) thin raises FailureReason[
            Self.E
        ] -> Effect[Self.O, Self.E, Input],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, memory: PreparedMemory) -> Layer[Input, Self.E, Self.O]:
        comptime assert Input == Self.I, "layer input must match its factory"
        return layer_from_factory[Input, Self.E, Self.O, C, build, on_memory](
            capture^, memory
        )

    def build_effect[
        Input: HasMemory & Deinitable = Self.I,
        *,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        self, scope: SharedScope[Self.E], mut construction: PreparedMemory
    ) -> Effect[Self.O, Self.E, Input]:
        comptime assert (
            Input == Self.I
        ), "layer input must match build environment"
        from std.builtin.rebind import rebind_var

        try:
            var retained = self.try_clone()
            var selected = scope.try_clone()
            return build_layer_effect[Input, Self.E, Self.O, on_memory](
                rebind_var[Layer[Input, Self.E, Self.O]](retained^),
                selected^,
                construction,
            )
        except error:
            var refused = Effect[Self.O, Self.E, Input](on_memory)
            refused._refusal = error^
            return refused^

    @staticmethod
    def scoped[
        Input: HasMemory & Deinitable = Self.I,
        *,
        T: Movable & Deinitable,
        C: Movable & Deinitable,
        Release: PendingOperation,
        release: def(
            C, var T, PrimaryOutcome[Self.E]
        ) thin raises FailureReason[Self.E] -> Release,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        var program: Effect[T, Self.E, Input],
        var capture: C,
        memory: PreparedMemory,
    ) -> Layer[Input, Self.E, ResourceValue[T]]:
        comptime assert Input == Self.I, "layer input must match acquisition"
        comptime assert (
            Self.O == ResourceValue[T]
        ), "scoped layer output is its resource observation"
        return scoped_layer[Input, Self.E, T, C, Release, release, on_memory](
            program^, capture^, memory
        )

    def provide_to[
        Input: HasMemory & Deinitable = Self.I,
        Output: HasMemory & Deinitable = Self.O,
        *,
        A: Movable & Deinitable,
        on_memory: def(MemoryError) thin -> Self.E,
        wrong_memory: def() thin -> Self.E,
    ](
        self,
        var program: Effect[A, Self.E, Output],
        mut construction: PreparedMemory,
        registration_capacity: Int = Int.max,
    ) -> Effect[A, Self.E, Input]:
        comptime assert (
            Input == Self.I and Output == Self.O
        ), "provided layer environment must match"
        from std.builtin.rebind import rebind_var

        try:
            var retained = self.try_clone()
            return provide_layer[
                A, Self.E, Input, Output, on_memory, wrong_memory
            ](
                rebind_var[Layer[Input, Self.E, Output]](retained^),
                program^,
                construction,
                registration_capacity,
            )
        except error:
            var refused = Effect[A, Self.E, Input](on_memory)
            refused._refusal = error^
            return refused^

    @staticmethod
    def make[
        F: Movable & Deinitable,
        build: def(F, mut ScopeOwner[Self.E], mut Self.I) thin -> Outcome[
            Self.O, Self.E
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var factory: F, memory: PreparedMemory) -> Self:
        """Admit a reusable borrowed factory; defer construction to build()."""
        require_owned_capture[F]()
        var result = Self(Self._build[F, build], on_memory)
        try:
            var slot = memory.reserve[F]()
            result._unsafe_capture = slot^.initialize(factory^).erase().share()
            result._refusal = None
        except error:
            result._refusal = error^
        return result^

    @staticmethod
    def _build[
        F: Movable & Deinitable,
        build: def(F, mut ScopeOwner[Self.E], mut Self.I) thin -> Outcome[
            Self.O, Self.E
        ],
    ](
        pointer: _LayerPointer, mut scope: ScopeOwner[Self.E], mut env: Self.I
    ) -> Exit[Self.O, Self.E]:
        # make() pairs this exact concrete F with its invoke and destructor.
        return _lift_layer(build(pointer.unsafe_bitcast[F]()[], scope, env))

    @staticmethod
    def make_context[
        C: Movable & Deinitable,
        build: def(
            C, mut ScopeOwner[Self.E], mut Self.I, mut RunContext
        ) thin -> Exit[Self.O, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, memory: PreparedMemory) -> Self:
        """Admit a context-preserving builder capture without executing it."""
        require_owned_capture[C]()
        var result = Self(Self._build_fresh_context[C, build], on_memory)
        result._unsafe_context_invoke = Self._build_shared_context[C, build]
        try:
            var slot = memory.reserve[C]()
            result._unsafe_capture = slot^.initialize(capture^).erase().share()
            result._refusal = None
        except error:
            result._refusal = error^
        return result^

    @staticmethod
    def _build_shared_context[
        C: Movable & Deinitable,
        build: def(
            C, mut ScopeOwner[Self.E], mut Self.I, mut RunContext
        ) thin -> Exit[Self.O, Self.E],
    ](
        pointer: _LayerPointer,
        mut scope: ScopeOwner[Self.E],
        mut env: Self.I,
        mut context: RunContext,
    ) -> Exit[Self.O, Self.E]:
        return build(pointer.unsafe_bitcast[C]()[], scope, env, context)

    @staticmethod
    def _build_fresh_context[
        C: Movable & Deinitable,
        build: def(
            C, mut ScopeOwner[Self.E], mut Self.I, mut RunContext
        ) thin -> Exit[Self.O, Self.E],
    ](
        pointer: _LayerPointer, mut scope: ScopeOwner[Self.E], mut env: Self.I
    ) -> Exit[Self.O, Self.E]:
        var context = RunContext()
        return build(pointer.unsafe_bitcast[C]()[], scope, env, context)

    def build_context(
        self,
        mut scope: ScopeOwner[Self.E],
        mut env: Self.I,
        mut context: RunContext,
    ) -> Exit[Self.O, Self.E]:
        """Build with caller-owned scope and context, retaining internal reasons.
        """
        if context.interrupted():
            return Exit[Self.O, Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
        if self._refusal:
            return _capacity_exit[Self.O, Self.E](
                self._on_memory, self._refusal.value()
            )
        if not self._unsafe_capture:
            return _layer_refused[Self.O, Self.E](
                MemoryError(MemoryError.InvalidLayout)
            )
        try:
            _select_layer_memory(scope, env)
            scope._select_cleanup_context(context)
        except error:
            return _layer_refused[Self.O, Self.E](error)
        var built: Exit[Self.O, Self.E]
        if self._unsafe_shared_start:
            var child: Optional[_LayerBuild[Self.E, Self.O]] = None
            var memory: PreparedMemory
            try:
                if scope._metadata:
                    memory = scope._metadata.value().value().memory.try_clone()
                else:
                    memory = scope._selected_memory.value().try_clone()
            except error:
                return _layer_refused[Self.O, Self.E](error)
            while True:
                var ready = _poll_layer(
                    self, child, scope, env, memory, context
                )
                if ready:
                    built = ready.take()
                    break
        else:
            built = self._invoke_build(scope, env, context)
        var settled_rejection, rejected = scope._poll_registration_rejections(
            context, False
        )
        if rejected:
            return _merge_layer_rejection(built^, rejected.take())
        if not settled_rejection:
            return Exit[Self.O, Self.E].failure(
                FailureReason[Self.E].defected(
                    Defect.library(LibraryDefect.ScopeCloseDriverDropped)
                )
            )
        try:
            var output = built^.take()
            if not _matches_layer_memory(
                scope, env
            ) or not _matches_layer_memory(scope, output):
                return _layer_refused[Self.O, Self.E](
                    MemoryError(MemoryError.InvalidLayout)
                )
            return Exit[Self.O, Self.E].success(output^)
        except reason:
            return Exit[Self.O, Self.E].failure(reason^)

    def _invoke_build(
        self,
        mut scope: ScopeOwner[Self.E],
        mut env: Self.I,
        mut context: RunContext,
    ) -> Exit[Self.O, Self.E]:
        if self._unsafe_context_invoke:
            return self._unsafe_context_invoke.value()(
                self._unsafe_capture.value()._unsafe_data(), scope, env, context
            )
        return self._unsafe_invoke(
            self._unsafe_capture.value()._unsafe_data(), scope, env
        )

    def build(
        self, mut scope: ScopeOwner[Self.E], mut env: Self.I
    ) -> Exit[Self.O, Self.E]:
        """Drive synchronously; provide_layer supplies the yielding boundary."""
        var context = RunContext()
        return self.build_context(scope, env, context)

    def merge[
        P: Movable & Deinitable,
        Q: Movable & Deinitable,
        combine: def(var Self.O, var P) thin -> Q,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        deinit self, var right: Layer[Self.I, Self.E, P], memory: PreparedMemory
    ) -> Layer[Self.I, Self.E, Q]:
        """Move both recipes into an admitted left-then-right scoped builder."""
        var factory = _Merge[Self.I, Self.E, Self.O, P, Q, combine](
            self^, right^
        )
        var result = Layer[Self.I, Self.E, Q].make_context[
            build=_build_merge[Self.I, Self.E, Self.O, P, Q, combine],
            on_memory=on_memory,
        ](factory^, memory)
        result._unsafe_pending_start = _unsafe_start_merge[
            Self.I, Self.E, Self.O, P, Q, combine, on_memory
        ]
        return result^

    def provide[
        P: Movable & Deinitable, on_memory: def(MemoryError) thin -> Self.E
    ](
        deinit self,
        var second: Layer[Self.O, Self.E, P],
        memory: PreparedMemory,
    ) -> Layer[Self.I, Self.E, P]:
        """Build a dependent layer using this output in the same scope."""
        var factory = _Provide[Self.I, Self.E, Self.O, P](self^, second^)
        var result = Layer[Self.I, Self.E, P].make_context[
            build=_build_provide[Self.I, Self.E, Self.O, P], on_memory=on_memory
        ](factory^, memory)
        result._unsafe_pending_start = _unsafe_start_provide[
            Self.I, Self.E, Self.O, P, on_memory
        ]
        return result^


def _select_layer_memory[
    I: Movable, E: Movable & Deinitable
](mut scope: ScopeOwner[E], env: I,) raises MemoryError:
    comptime if conforms_to(I, HasMemory):
        scope._select_memory(env.memory())


def _matches_layer_memory[
    I: Movable, E: Movable & Deinitable
](scope: ScopeOwner[E], env: I,) -> Bool:
    comptime if conforms_to(I, HasMemory):
        return scope._matches_memory(env.memory())
    return True


@fieldwise_init
struct _Provide[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
](Movable):
    var first: Layer[Self.I, Self.E, Self.O]
    var second: Layer[Self.O, Self.E, Self.P]


def _build_provide[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
](
    factory: _Provide[I, E, O, P],
    mut scope: ScopeOwner[E],
    mut env: I,
    mut context: RunContext,
) -> Exit[P, E]:
    try:
        var inner = factory.first.build_context(scope, env, context).take()
        if not _matches_layer_memory(scope, env):
            return _layer_refused[P, E](MemoryError(MemoryError.InvalidLayout))
        var result = factory.second.build_context(scope, inner, context)
        if result.is_success() and not _matches_layer_memory(scope, inner):
            return _layer_refused[P, E](MemoryError(MemoryError.InvalidLayout))
        return result^
    except error:
        return Exit[P, E].failure(error^)


@fieldwise_init
struct _Merge[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
    Q: Movable & Deinitable,
    combine: def(var O, var P) thin -> Q,
](Movable):
    var left: Layer[Self.I, Self.E, Self.O]
    var right: Layer[Self.I, Self.E, Self.P]


def _build_merge[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
    Q: Movable & Deinitable,
    combine: def(var O, var P) thin -> Q,
](
    factory: _Merge[I, E, O, P, Q, combine],
    mut scope: ScopeOwner[E],
    mut env: I,
    mut context: RunContext,
) -> Exit[Q, E]:
    try:
        var left = factory.left.build_context(scope, env, context).take()
        var right = factory.right.build_context(scope, env, context).take()
        if not _matches_layer_memory(scope, env):
            return _layer_refused[Q, E](MemoryError(MemoryError.InvalidLayout))
        if context.interrupted():
            return Exit[Q, E].failure(FailureReason[E].interrupted())
        return Exit[Q, E].success(combine(left^, right^))
    except error:
        return Exit[Q, E].failure(error^)


@fieldwise_init
struct _EffectLayer[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable):
    var program: Effect[Self.A, Self.E, Self.R]


def _build_effect_layer[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](
    factory: _EffectLayer[A, E, R],
    mut scope: ScopeOwner[E],
    mut env: R,
    mut context: RunContext,
) -> Exit[A, E]:
    return factory.program._unsafe_run_exit(env, context)


def layer_from_effect[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](var program: Effect[A, E, R], memory: PreparedMemory) -> Layer[R, E, A]:
    """Adapt a reusable Effect while retaining its recipe's physical ownership.
    """
    var result = Layer[R, E, A].make_context[
        build=_build_effect_layer[A, E, R], on_memory=on_memory
    ](_EffectLayer[A, E, R](program^), memory)
    result._unsafe_pending_start = _unsafe_start_effect_layer[A, E, R]
    return result^


struct _EffectLayerBuild[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable):
    var _unsafe_capture: Pointer[
        _EffectLayer[Self.A, Self.E, Self.R], ImmUnsafeUntrackedOrigin
    ]
    var _env: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var _state: _GraphState[Self.A, Self.E, Self.R]

    def __init__(
        out self,
        capture: Pointer[
            _EffectLayer[Self.A, Self.E, Self.R], ImmUnsafeUntrackedOrigin
        ],
        env: Pointer[Self.R, MutUnsafeUntrackedOrigin],
    ):
        self._unsafe_capture = capture
        self._env = env
        self._state = _GraphState[Self.A, Self.E, Self.R]()


def _poll_effect_layer[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](address: _LayerPointer, mut context: RunContext) -> Optional[Exit[A, E]]:
    var state = address.unsafe_bitcast[_EffectLayerBuild[A, E, R]]()
    return state[]._state._unsafe_poll(
        state[]._unsafe_capture[].program, state[]._env[], context
    )


def _lose_effect_layer[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](address: _LayerPointer) -> FailureReason[E]:
    var state = address.unsafe_bitcast[_EffectLayerBuild[A, E, R]]()
    var reason = state[]._state._unsafe_settle_driver_loss(
        state[]._unsafe_capture[].program, state[]._env[]
    )
    if reason:
        return reason.take()
    return FailureReason[E].defected(
        Defect.library(LibraryDefect.RunDriverDropped)
    )


def _interrupt_effect_layer[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](address: _LayerPointer):
    address.unsafe_bitcast[
        _EffectLayerBuild[A, E, R]
    ]()[]._state._request_interrupt()


def _unsafe_start_effect_layer[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](
    address: _LayerPointer,
    mut scope: ScopeOwner[E],
    mut env: R,
    memory: PreparedMemory,
    work: PreparedMemory,
) -> Exit[_LayerBuild[E, A], E]:
    # The enclosing provided operation retains Layer, Scope and R until this
    # child cursor retires, including driver-loss destruction.
    try:
        var slot = work.reserve[_EffectLayerBuild[A, E, R]]()
        var state = slot^.initialize(
            _EffectLayerBuild[A, E, R](
                Pointer[_EffectLayer[A, E, R], ImmUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(address)
                ),
                Pointer[R, MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(Pointer(to=env))
                ),
            )
        )
        return Exit[_LayerBuild[E, A], E].success(
            _LayerBuild[E, A](
                unsafe_storage=state^._unsafe_erase(),
                unsafe_invoke=_poll_effect_layer[A, E, R],
                unsafe_loss=_lose_effect_layer[A, E, R],
                unsafe_interrupt=_interrupt_effect_layer[A, E, R],
            )
        )
    except error:
        return Exit[_LayerBuild[E, A], E].failure(
            FailureReason[E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


@fieldwise_init
struct _Projection[
    A: Movable & Deinitable, E: Movable & Deinitable, Inner: HasMemory
](Movable):
    var program: Effect[Self.A, Self.E, Self.Inner]


struct _ProjectionOperation[
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
](ComposedOperation):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var _program: Pointer[
        Effect[Self.A, Self.ErrorType, Self.Inner], ImmUnsafeUntrackedOrigin
    ]
    var _inner: Optional[Self.Inner]
    var _failure: Optional[Self.E]
    var _state: _GraphState[Self.A, Self.ErrorType, Self.Inner]

    def __init__(
        out self,
        *,
        unsafe_program: Pointer[
            Effect[Self.A, Self.ErrorType, Self.Inner], ImmUnsafeUntrackedOrigin
        ],
        var inner: Optional[Self.Inner],
        var failure: Optional[Self.E],
        var admitted_memory: Optional[PreparedMemory] = None,
    ):
        self._program = unsafe_program
        self._inner = inner^
        self._failure = failure^
        self._state = _GraphState[Self.A, Self.ErrorType, Self.Inner](
            admitted_memory^
        )

    def __deinit__(deinit self):
        # Child pending cursors may borrow this exact inner environment.
        _ = self._state^
        _ = self._inner^

    def cancelled(self) -> Self.E:
        return FailureReason[Self.ErrorType].interrupted()

    def driver_lost(self) -> Self.E:
        return FailureReason[Self.ErrorType].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )

    def request_interrupt(mut self):
        self._state._request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        if self._inner:
            var reason = self._state._unsafe_settle_driver_loss(
                self._program[], self._inner.value()
            )
            if reason:
                return reason.take()
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self._failure:
            return Exit[Self.A, Self.ErrorType].failure(self._failure.take())
        return self._state._unsafe_poll(
            self._program[], self._inner.value(), context
        )


def _unsafe_make_projection[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory,
    project: def(mut Outer) thin raises E -> Inner,
    wrong_memory: def() thin -> E,
](
    capture: _Projection[A, E, Inner], mut outer: Outer, context: RunContext
) -> _ProjectionOperation[A, E, Inner]:
    # The pending node retains its enclosing recipe capture. GraphState retires
    # the pending operation before its recipe; owned drivers retain root recipes
    # until their cursors retire. This pointer is never exposed to consumers.
    var program = Pointer[Effect[A, E, Inner], ImmUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=capture.program))
    )
    var root = outer.memory()._allocation_identity()
    var inner: Inner
    try:
        inner = project(outer)
    except error:
        return _ProjectionOperation[A, E, Inner](
            unsafe_program=program,
            inner=None,
            failure=FailureReason[E].expected(error^),
        )
    ref selected = inner.memory()
    if (
        outer.memory()._allocation_identity() != root
        or selected._allocation_identity() != root
    ):
        return _ProjectionOperation[A, E, Inner](
            unsafe_program=program,
            inner=None,
            failure=FailureReason[E].expected(wrong_memory()),
        )
    var admitted_memory: Optional[PreparedMemory] = None
    if not capture.program._refusal:
        try:
            admitted_memory = context.work_memory(selected)
        except error:
            return _ProjectionOperation[A, E, Inner](
                unsafe_program=program,
                inner=None,
                failure=_capacity_reason[E](capture.program._on_memory, error),
            )
    return _ProjectionOperation[A, E, Inner](
        unsafe_program=program,
        inner=inner^,
        failure=None,
        admitted_memory=admitted_memory^,
    )


def provide_some[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory,
    project: def(mut Outer) thin raises E -> Inner,
    on_memory: def(MemoryError) thin -> E,
    wrong_memory: def() thin -> E,
](var program: Effect[A, E, Inner], mut storage: PreparedMemory) -> Effect[
    A, E, Outer
]:
    """Lazily project a fresh typed environment within the same root allocation.

    Projection failure skips the inner program. An admitted child cursor owns
    the inner environment, yields pending work and shares the parent RunContext.
    Internal reasons stay unclassified until the enclosing public runner.
    """
    var bound = 0 if program._refusal else program._unsafe_cleanup_bound
    var result = Effect[A, E, Outer]._unsafe_pending_reason_context[
        _Projection[A, E, Inner],
        _ProjectionOperation[A, E, Inner],
        _unsafe_make_projection[A, E, Inner, Outer, project, wrong_memory],
        on_memory,
    ](_Projection[A, E, Inner](program^), storage)
    result._unsafe_cleanup_bound = bound
    return result^


def _select_service[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    select: def(mut R) thin -> A,
](capture: Int, mut env: R) -> Outcome[A, E]:
    return Outcome[A, E].success(select(env))


def service[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    select: def(mut R) thin -> A,
    on_memory: def(MemoryError) thin -> E,
](mut storage: PreparedMemory) -> Effect[A, E, R]:
    """Select the run's service lazily, without copying an arbitrary environment.
    """
    return Effect[A, E, R].leaf[
        apply=_select_service[A, E, R, select], on_memory=on_memory
    ](0, storage)


@fieldwise_init
struct _ProvidedLayer[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    I: HasMemory & Deinitable,
    O: HasMemory & Deinitable,
](Movable):
    var layer: Layer[Self.I, Self.E, Self.O]
    var program: Effect[Self.A, Self.E, Self.O]
    var capacity: Int
    var on_memory: def(MemoryError) thin -> Self.E


struct _ProvidedOperation[
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    I: HasMemory & Deinitable,
    O: HasMemory & Deinitable,
    wrong_memory: def() thin -> ErrorType,
](ComposedOperation):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var _unsafe_capture: Pointer[
        _ProvidedLayer[Self.A, Self.ErrorType, Self.I, Self.O],
        ImmUnsafeUntrackedOrigin,
    ]
    var _outer: Pointer[Self.I, MutUnsafeUntrackedOrigin]
    var _scope: ScopeOwner[Self.ErrorType]
    var _inner: Optional[Self.O]
    var _state: _GraphState[Self.A, Self.ErrorType, Self.O]
    var _stage: Int
    var _build: Optional[_LayerBuild[Self.ErrorType, Self.O]]
    var _value: Optional[Self.A]
    var _primary: PrimaryOutcome[Self.ErrorType]
    var _prior: CleanupCustody[Self.ErrorType]
    var _close_report: Optional[ScopeFinalization[Self.ErrorType]]

    def __init__(
        out self,
        *,
        unsafe_capture: Pointer[
            _ProvidedLayer[Self.A, Self.ErrorType, Self.I, Self.O],
            ImmUnsafeUntrackedOrigin,
        ],
        unsafe_outer: Pointer[Self.I, MutUnsafeUntrackedOrigin],
    ):
        # The enclosing graph retains this exact recipe capture and R through
        # pending settlement/loss, and retires this cursor before either owner.
        self._unsafe_capture = unsafe_capture
        self._outer = unsafe_outer
        self._scope = ScopeOwner[Self.ErrorType](suspending_releases=True)
        self._inner = None
        self._state = _GraphState[Self.A, Self.ErrorType, Self.O]()
        self._stage = 0
        self._build = None
        self._value = None
        self._primary = PrimaryOutcome[Self.ErrorType].succeeded()
        self._prior = CleanupCustody[Self.ErrorType]()
        self._close_report = None

    def __deinit__(deinit self):
        # Retire cursors before the environment and its scope authority.
        _ = self._state^
        _ = self._build^
        _ = self._inner^
        _ = self._scope^

    def cancelled(self) -> Self.E:
        return FailureReason[Self.ErrorType].interrupted()

    def driver_lost(self) -> Self.E:
        return FailureReason[Self.ErrorType].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )

    def request_interrupt(mut self):
        if self._stage == 0 and self._build:
            self._build.value().request_interrupt()
        elif self._stage == 1:
            self._state._request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        var lost = self.driver_lost()
        if self._stage == 0 and self._build:
            lost = self._build.value().settle_driver_loss()
            self._build = None
        elif self._stage == 1 and self._inner:
            var reason = self._state._unsafe_settle_driver_loss(
                self._unsafe_capture[].program, self._inner.value()
            )
            if reason:
                lost = reason.take()
        if not self._close_report and self._primary.is_success():
            self._record_reason(lost^)
        var context = RunContext()
        var settled, rejected = self._scope._poll_registration_rejections(
            context, False
        )
        _ = settled
        if rejected:
            self._record_rejection(rejected.take())
        if not self._close_report:
            self._begin_close()
        elif self._close_report.value().primary.is_success():
            self._close_report.value().primary = PrimaryOutcome[
                Self.ErrorType
            ].defected(Defect.library(LibraryDefect.RunDriverDropped))
        _ = self._scope._poll_close(
            self._close_report.value(), context, allow_suspend=False
        )
        var report = self._close_report.take()
        self._inner = None
        self._stage = 3
        var failure = report^.into_reason()
        if failure:
            return failure.take()
        return self.driver_lost()

    def _record_reason(mut self, var reason: Self.E):
        try:
            self._primary = reason^.into_primary()
        except compound:
            var primary, cleanups = compound^._take_parts()
            self._primary = primary^
            self._prior.append_custody(cleanups^)

    def _record_rejection(mut self, var reason: Self.E):
        var primary: PrimaryOutcome[Self.ErrorType]
        var cleanups = CleanupCustody[Self.ErrorType]()
        try:
            primary = reason^.into_primary()
        except compound:
            var rejected_primary, rejected_cleanups = compound^._take_parts()
            primary = rejected_primary^
            cleanups = rejected_cleanups^
        if self._close_report:
            if self._close_report.value().primary.is_success():
                self._close_report.value().primary = primary^
            self._close_report.value().cleanups.append_custody(cleanups^)
        else:
            if self._primary.is_success():
                self._primary = primary^
            self._prior.append_custody(cleanups^)

    def _begin_close(mut self):
        var report = ScopeFinalization[Self.ErrorType](self._primary^)
        self._primary = PrimaryOutcome[Self.ErrorType].succeeded()
        report.cleanups = self._prior^
        self._prior = CleanupCustody[Self.ErrorType]()
        self._close_report = report^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self._stage == 0 and not self._build:
            if self._unsafe_capture[].layer._refusal:
                self._record_reason(
                    FailureReason[Self.ErrorType].expected(
                        self._unsafe_capture[].layer._on_memory(
                            self._unsafe_capture[].layer._refusal.value()
                        )
                    )
                )
                self._stage = 2
            elif not self._unsafe_capture[].layer._unsafe_capture:
                self._record_reason(
                    FailureReason[Self.ErrorType].refused(
                        Refusal(0, 0, 0, MemoryError.InvalidLayout)
                    )
                )
                self._stage = 2
        if self._stage == 0 and not self._scope._metadata:
            try:
                var work = context.work_memory(self._outer[].memory())
                self._scope._select_cleanup_context(context)
                self._scope._promote_metadata(
                    self._outer[].memory(),
                    work^,
                    self._unsafe_capture[].capacity,
                )
            except error:
                self._record_reason(
                    _capacity_reason[Self.ErrorType](
                        self._unsafe_capture[].on_memory, error
                    )
                )
                self._stage = 2
        if self._stage == 0:
            try:
                var built = _poll_layer(
                    self._unsafe_capture[].layer,
                    self._build,
                    self._scope,
                    self._outer[],
                    self._outer[].memory(),
                    context,
                )
                if not built:
                    return None
                self._build = None
                self._inner = built.take().take()
                ref selected = self._inner.value().memory()
                if not self._scope._matches_memory(
                    self._outer[].memory()
                ) or not self._scope._matches_memory(selected):
                    raise FailureReason[Self.ErrorType].expected(
                        Self.wrong_memory()
                    )
                self._stage = 1
                if context.interrupted():
                    self._primary = PrimaryOutcome[Self.ErrorType].interrupted()
                    self._stage = 2
                elif not self._unsafe_capture[].program._refusal:
                    try:
                        self._state = _GraphState[
                            Self.A, Self.ErrorType, Self.O
                        ](context.work_memory(selected))
                    except error:
                        raise _capacity_reason[Self.ErrorType](
                            self._unsafe_capture[].program._on_memory, error
                        )
            except reason:
                self._record_reason(reason^)
                self._stage = 2
            if self._scope._rejected_report:
                self._stage = 4
        if self._stage == 4:
            var settled, rejected = self._scope._poll_registration_rejections(
                context
            )
            if not settled:
                return None
            if rejected:
                self._record_rejection(rejected.take())
                self._stage = 2
            else:
                self._stage = (
                    1 if self._inner and self._primary.is_success() else 2
                )
        if self._stage == 1:
            var body = self._state._unsafe_poll(
                self._unsafe_capture[].program, self._inner.value(), context
            )
            if not body:
                return None
            try:
                self._value = body.take().take()
            except reason:
                self._record_reason(reason^)
            self._stage = 2
        if self._stage == 2:
            if not self._close_report:
                self._begin_close()
            if not self._scope.poll_close(self._close_report.value(), context):
                return None
            var report = self._close_report.take()
            self._inner = None
            self._stage = 3
            var failure = report^.into_reason()
            if failure:
                return Exit[Self.A, Self.ErrorType].failure(failure.take())
            return Exit[Self.A, Self.ErrorType].success(self._value.take())
        return None


def _unsafe_make_provided[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    I: HasMemory & Deinitable,
    O: HasMemory & Deinitable,
    wrong_memory: def() thin -> E,
](capture: _ProvidedLayer[A, E, I, O], mut env: I) -> _ProvidedOperation[
    A, E, I, O, wrong_memory
]:
    # GraphState retires this pending operation before the stable recipe and R
    # it borrows. Owned drivers retain both until cursor retirement.
    return _ProvidedOperation[A, E, I, O, wrong_memory](
        unsafe_capture=Pointer[_ProvidedLayer[A, E, I, O], ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=capture))
        ),
        unsafe_outer=Pointer[I, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        ),
    )


def provide_layer[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    I: HasMemory & Deinitable,
    O: HasMemory & Deinitable,
    on_memory: def(MemoryError) thin -> E,
    wrong_memory: def() thin -> E,
](
    var layer: Layer[I, E, O],
    var program: Effect[A, E, O],
    mut storage: PreparedMemory,
    registration_capacity: Int = Int.max,
) -> Effect[A, E, I]:
    """Build and provide services lazily, then close before publishing A or E.

    Original primary and ordered cleanup failures stay unclassified until the
    public runner applies its policy. All service/body records use run backing.
    """
    return Effect[A, E, I].unsafe_pending_reason[
        _ProvidedLayer[A, E, I, O],
        _ProvidedOperation[A, E, I, O, wrong_memory],
        _unsafe_make_provided[A, E, I, O, wrong_memory],
        on_memory,
    ](
        _ProvidedLayer[A, E, I, O](
            layer^, program^, registration_capacity, on_memory
        ),
        storage,
    )


def _poll_layer[
    I: Movable & Deinitable, E: Movable & Deinitable, O: Movable & Deinitable
](
    layer: Layer[I, E, O],
    mut child: Optional[_LayerBuild[E, O]],
    mut scope: ScopeOwner[E],
    mut env: I,
    memory: PreparedMemory,
    mut context: RunContext,
) -> Optional[Exit[O, E]]:
    if child:
        return child.value().poll(context)
    if context.interrupted():
        return Exit[O, E].failure(FailureReason[E].interrupted())
    if layer._refusal:
        return _capacity_exit[O, E](layer._on_memory, layer._refusal.value())
    if not layer._unsafe_capture:
        return _layer_refused[O, E](MemoryError(MemoryError.InvalidLayout))
    try:
        scope._select_memory(memory)
        _select_layer_memory(scope, env)
        scope._select_cleanup_context(context)
    except error:
        return _layer_refused[O, E](error)
    if layer._unsafe_shared_start:
        var selected: SharedScope[E]
        var work: PreparedMemory
        try:
            work = context.work_memory(memory)
            scope._promote_metadata(memory, work.try_clone())
            selected = SharedScope[E](
                unsafe_state=scope._metadata.value().try_clone()
            )
        except error:
            return _layer_refused[O, E](error)
        try:
            child = layer._unsafe_shared_start.value()(
                layer._unsafe_capture.value()._unsafe_data(),
                selected,
                env,
                memory,
                work,
            ).take()
        except reason:
            return Exit[O, E].failure(reason^)
        return child.value().poll(context)
    if layer._unsafe_pending_start:
        var work: PreparedMemory
        try:
            work = context.work_memory(memory)
        except error:
            return _layer_refused[O, E](error)
        try:
            child = layer._unsafe_pending_start.value()(
                layer._unsafe_capture.value()._unsafe_data(),
                scope,
                env,
                memory,
                work,
            ).take()
        except error:
            return Exit[O, E].failure(error^)
        return child.value().poll(context)
    # This caller already selected memory. The provided Effect checks the
    # returned environment and applies its own typed wrong-memory mapper.
    return layer._invoke_build(scope, env, context)


@fieldwise_init
struct _MergeBuild[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
    Q: Movable & Deinitable,
    combine: def(var O, var P) thin -> Q,
](Movable):
    var capture: Pointer[
        _Merge[Self.I, Self.E, Self.O, Self.P, Self.Q, Self.combine],
        ImmUnsafeUntrackedOrigin,
    ]
    var scope: Pointer[ScopeOwner[Self.E], MutUnsafeUntrackedOrigin]
    var env: Pointer[Self.I, MutUnsafeUntrackedOrigin]
    var memory: PreparedMemory
    var left: Optional[Self.O]
    var left_child: Optional[_LayerBuild[Self.E, Self.O]]
    var right_child: Optional[_LayerBuild[Self.E, Self.P]]
    var stage: Int

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.Q, Self.E]]:
        if self.stage == 0:
            var result = _poll_layer(
                self.capture[].left,
                self.left_child,
                self.scope[],
                self.env[],
                self.memory,
                context,
            )
            if not result:
                return None
            self.left_child = None
            try:
                var left = result.take().take()
                if not _matches_layer_memory(
                    self.scope[], self.env[]
                ) or not _matches_layer_memory(self.scope[], left):
                    self.stage = 2
                    return _layer_refused[Self.Q, Self.E](
                        MemoryError(MemoryError.InvalidLayout)
                    )
                self.left = left^
            except error:
                self.stage = 2
                return Exit[Self.Q, Self.E].failure(error^)
            self.stage = 1
        if self.stage == 1:
            var result = _poll_layer(
                self.capture[].right,
                self.right_child,
                self.scope[],
                self.env[],
                self.memory,
                context,
            )
            if not result:
                return None
            self.right_child = None
            self.stage = 2
            try:
                var right = result.take().take()
                if (
                    not _matches_layer_memory(self.scope[], self.env[])
                    or not _matches_layer_memory(
                        self.scope[], self.left.value()
                    )
                    or not _matches_layer_memory(self.scope[], right)
                ):
                    return _layer_refused[Self.Q, Self.E](
                        MemoryError(MemoryError.InvalidLayout)
                    )
                if context.interrupted():
                    return Exit[Self.Q, Self.E].failure(
                        FailureReason[Self.E].interrupted()
                    )
                return Exit[Self.Q, Self.E].success(
                    Self.combine(self.left.take(), right^)
                )
            except error:
                return Exit[Self.Q, Self.E].failure(error^)
        return None


def _poll_merge[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
    Q: Movable & Deinitable,
    combine: def(var O, var P) thin -> Q,
](pointer: _LayerPointer, mut context: RunContext) -> Optional[Exit[Q, E]]:
    return pointer.unsafe_bitcast[_MergeBuild[I, E, O, P, Q, combine]]()[].poll(
        context
    )


def _lose_merge[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
    Q: Movable & Deinitable,
    combine: def(var O, var P) thin -> Q,
](pointer: _LayerPointer) -> FailureReason[E]:
    var state = pointer.unsafe_bitcast[_MergeBuild[I, E, O, P, Q, combine]]()
    if state[].stage == 0 and state[].left_child:
        return state[].left_child.value().settle_driver_loss()
    if state[].stage == 1 and state[].right_child:
        return state[].right_child.value().settle_driver_loss()
    return FailureReason[E].defected(
        Defect.library(LibraryDefect.RunDriverDropped)
    )


def _interrupt_merge[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
    Q: Movable & Deinitable,
    combine: def(var O, var P) thin -> Q,
](pointer: _LayerPointer):
    var state = pointer.unsafe_bitcast[_MergeBuild[I, E, O, P, Q, combine]]()
    if state[].left_child:
        state[].left_child.value().request_interrupt()
    elif state[].right_child:
        state[].right_child.value().request_interrupt()


def _unsafe_start_merge[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
    Q: Movable & Deinitable,
    combine: def(var O, var P) thin -> Q,
    on_memory: def(MemoryError) thin -> E,
](
    pointer: _LayerPointer,
    mut scope: ScopeOwner[E],
    mut env: I,
    memory: PreparedMemory,
    work: PreparedMemory,
) -> Exit[_LayerBuild[E, Q], E]:
    try:
        var slot = work.reserve[_MergeBuild[I, E, O, P, Q, combine]]()
        var state = slot^.initialize(
            _MergeBuild[I, E, O, P, Q, combine](
                Pointer[_Merge[I, E, O, P, Q, combine], ImmUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(pointer)
                ),
                Pointer[ScopeOwner[E], MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(Pointer(to=scope))
                ),
                Pointer[I, MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(Pointer(to=env))
                ),
                memory.try_clone(),
                None,
                None,
                None,
                0,
            )
        )
        return Exit[_LayerBuild[E, Q], E].success(
            _LayerBuild[E, Q](
                unsafe_storage=state^._unsafe_erase(),
                unsafe_invoke=_poll_merge[I, E, O, P, Q, combine],
                unsafe_loss=_lose_merge[I, E, O, P, Q, combine],
                unsafe_interrupt=_interrupt_merge[I, E, O, P, Q, combine],
            )
        )
    except error:
        return _layer_refused[_LayerBuild[E, Q], E](error)


@fieldwise_init
struct _ProvideBuild[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
](Movable):
    var capture: Pointer[
        _Provide[Self.I, Self.E, Self.O, Self.P], ImmUnsafeUntrackedOrigin
    ]
    var scope: Pointer[ScopeOwner[Self.E], MutUnsafeUntrackedOrigin]
    var env: Pointer[Self.I, MutUnsafeUntrackedOrigin]
    var memory: PreparedMemory
    var inner: Optional[Self.O]
    var first_child: Optional[_LayerBuild[Self.E, Self.O]]
    var second_child: Optional[_LayerBuild[Self.E, Self.P]]
    var stage: Int

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.P, Self.E]]:
        if self.stage == 0:
            var result = _poll_layer(
                self.capture[].first,
                self.first_child,
                self.scope[],
                self.env[],
                self.memory,
                context,
            )
            if not result:
                return None
            self.first_child = None
            try:
                self.inner = result.take().take()
            except error:
                self.stage = 2
                return Exit[Self.P, Self.E].failure(error^)
            if not _matches_layer_memory(self.scope[], self.env[]):
                self.stage = 2
                return _layer_refused[Self.P, Self.E](
                    MemoryError(MemoryError.InvalidLayout)
                )
            self.stage = 1
        if self.stage == 1:
            var result = _poll_layer(
                self.capture[].second,
                self.second_child,
                self.scope[],
                self.inner.value(),
                self.memory,
                context,
            )
            if not result:
                return None
            self.second_child = None
            self.stage = 2
            var ready = result.take()
            if ready.is_success() and not _matches_layer_memory(
                self.scope[], self.inner.value()
            ):
                return _layer_refused[Self.P, Self.E](
                    MemoryError(MemoryError.InvalidLayout)
                )
            return ready^
        return None


def _poll_provide[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
](pointer: _LayerPointer, mut context: RunContext) -> Optional[Exit[P, E]]:
    return pointer.unsafe_bitcast[_ProvideBuild[I, E, O, P]]()[].poll(context)


def _lose_provide[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
](pointer: _LayerPointer) -> FailureReason[E]:
    var state = pointer.unsafe_bitcast[_ProvideBuild[I, E, O, P]]()
    if state[].stage == 0 and state[].first_child:
        return state[].first_child.value().settle_driver_loss()
    if state[].stage == 1 and state[].second_child:
        return state[].second_child.value().settle_driver_loss()
    return FailureReason[E].defected(
        Defect.library(LibraryDefect.RunDriverDropped)
    )


def _interrupt_provide[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
](pointer: _LayerPointer):
    var state = pointer.unsafe_bitcast[_ProvideBuild[I, E, O, P]]()
    if state[].first_child:
        state[].first_child.value().request_interrupt()
    elif state[].second_child:
        state[].second_child.value().request_interrupt()


def _unsafe_start_provide[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](
    pointer: _LayerPointer,
    mut scope: ScopeOwner[E],
    mut env: I,
    memory: PreparedMemory,
    work: PreparedMemory,
) -> Exit[_LayerBuild[E, P], E]:
    try:
        var slot = work.reserve[_ProvideBuild[I, E, O, P]]()
        var state = slot^.initialize(
            _ProvideBuild[I, E, O, P](
                Pointer[_Provide[I, E, O, P], ImmUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(pointer)
                ),
                Pointer[ScopeOwner[E], MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(Pointer(to=scope))
                ),
                Pointer[I, MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(Pointer(to=env))
                ),
                memory.try_clone(),
                None,
                None,
                None,
                0,
            )
        )
        return Exit[_LayerBuild[E, P], E].success(
            _LayerBuild[E, P](
                unsafe_storage=state^._unsafe_erase(),
                unsafe_invoke=_poll_provide[I, E, O, P],
                unsafe_loss=_lose_provide[I, E, O, P],
                unsafe_interrupt=_interrupt_provide[I, E, O, P],
            )
        )
    except error:
        return _layer_refused[_LayerBuild[E, P], E](error)


@fieldwise_init
struct _FactoryLayerBuild[
    C: Movable & Deinitable,
    I: HasMemory & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    build: def(C, SharedScope[E], mut I) thin raises FailureReason[E] -> Effect[
        O, E, I
    ],
](Movable):
    var unsafe_capture: Pointer[Self.C, ImmUnsafeUntrackedOrigin]
    var scope: SharedScope[Self.E]
    var unsafe_env: Pointer[Self.I, MutUnsafeUntrackedOrigin]
    var program: Optional[Effect[Self.O, Self.E, Self.I]]
    var state: _GraphState[Self.O, Self.E, Self.I]
    var done: Bool

    def __deinit__(deinit self):
        _ = self.state^
        _ = self.program^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.O, Self.E]]:
        if self.done:
            return None
        if not self.program:
            try:
                self.program = Self.build(
                    self.unsafe_capture[], self.scope, self.unsafe_env[]
                )
            except reason:
                self.done = True
                return Exit[Self.O, Self.E].failure(reason^)
        var ready = self.state._unsafe_poll(
            self.program.value(), self.unsafe_env[], context
        )
        if ready:
            self.done = True
        return ready^


def _poll_factory_layer[
    C: Movable & Deinitable,
    I: HasMemory & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    build: def(C, SharedScope[E], mut I) thin raises FailureReason[E] -> Effect[
        O, E, I
    ],
](pointer: _LayerPointer, mut context: RunContext) -> Optional[Exit[O, E]]:
    return pointer.unsafe_bitcast[
        _FactoryLayerBuild[C, I, E, O, build]
    ]()[].poll(context)


def _interrupt_factory_layer[
    C: Movable & Deinitable,
    I: HasMemory & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    build: def(C, SharedScope[E], mut I) thin raises FailureReason[E] -> Effect[
        O, E, I
    ],
](pointer: _LayerPointer):
    pointer.unsafe_bitcast[
        _FactoryLayerBuild[C, I, E, O, build]
    ]()[].state._request_interrupt()


def _lose_factory_layer[
    C: Movable & Deinitable,
    I: HasMemory & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    build: def(C, SharedScope[E], mut I) thin raises FailureReason[E] -> Effect[
        O, E, I
    ],
](pointer: _LayerPointer) -> FailureReason[E]:
    var state = pointer.unsafe_bitcast[_FactoryLayerBuild[C, I, E, O, build]]()
    if state[].program:
        var reason = state[].state._unsafe_settle_driver_loss(
            state[].program.value(), state[].unsafe_env[]
        )
        if reason:
            return reason.take()
    return FailureReason[E].defected(
        Defect.library(LibraryDefect.RunDriverDropped)
    )


def _unsafe_start_factory_layer[
    C: Movable & Deinitable,
    I: HasMemory & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    build: def(C, SharedScope[E], mut I) thin raises FailureReason[E] -> Effect[
        O, E, I
    ],
    on_memory: def(MemoryError) thin -> E,
](
    capture: _LayerPointer,
    scope: SharedScope[E],
    mut env: I,
    memory: PreparedMemory,
    work: PreparedMemory,
) -> Exit[_LayerBuild[E, O], E]:
    try:
        var reservation = work.reserve[_FactoryLayerBuild[C, I, E, O, build]]()
        var selected = scope.try_clone()
        var state = reservation^.initialize(
            _FactoryLayerBuild[C, I, E, O, build](
                Pointer[C, ImmUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(capture)
                ),
                selected^,
                Pointer[I, MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(Pointer(to=env))
                ),
                None,
                _GraphState[O, E, I](),
                False,
            )
        )
        # Both the enclosing Layer owner and R remain retained by the build
        # cursor's graph root; the child state retires before either owner.
        return Exit[_LayerBuild[E, O], E].success(
            _LayerBuild[E, O](
                unsafe_storage=state^._unsafe_erase(),
                unsafe_invoke=_poll_factory_layer[C, I, E, O, build],
                unsafe_loss=_lose_factory_layer[C, I, E, O, build],
                unsafe_interrupt=_interrupt_factory_layer[C, I, E, O, build],
            )
        )
    except error:
        return _capacity_exit[_LayerBuild[E, O], E](on_memory, error)


def _factory_layer_direct[
    I: Movable & Deinitable, E: Movable & Deinitable, O: Movable & Deinitable
](capture: _LayerPointer, mut scope: ScopeOwner[E], mut env: I) -> Exit[O, E]:
    return _layer_refused[O, E](MemoryError(MemoryError.UnsupportedRunContract))


def layer_from_factory[
    I: HasMemory & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    C: Movable & Deinitable,
    build: def(C, SharedScope[E], mut I) thin raises FailureReason[E] -> Effect[
        O, E, I
    ],
    on_memory: def(MemoryError) thin -> E,
](var capture: C, memory: PreparedMemory) -> Layer[I, E, O]:
    require_owned_capture[C]()
    require_owned_capture[I]()
    require_owned_capture[E]()
    require_owned_capture[O]()
    var result = Layer[I, E, O](_factory_layer_direct[I, E, O], on_memory)
    try:
        var slot = memory.reserve[C]()
        result._unsafe_capture = slot^.initialize(capture^).erase().share()
        result._unsafe_shared_start = _unsafe_start_factory_layer[
            C, I, E, O, build, on_memory
        ]
        result._refusal = None
    except error:
        result._refusal = error^
    return result^


@fieldwise_init
struct _BuildLayerRecipe[
    I: HasMemory & Deinitable, E: Movable & Deinitable, O: Movable & Deinitable
](Movable):
    var layer: Layer[Self.I, Self.E, Self.O]
    var scope: SharedScope[Self.E]
    var on_memory: def(MemoryError) thin -> Self.E


struct _BuildLayerEffect[
    I: HasMemory & Deinitable,
    EType: Movable & Deinitable,
    O: Movable & Deinitable,
](ComposedOperation):
    comptime A = Self.O
    comptime E = FailureReason[Self.EType]
    var unsafe_recipe: Pointer[
        _BuildLayerRecipe[Self.I, Self.EType, Self.O], ImmUnsafeUntrackedOrigin
    ]
    var unsafe_env: Pointer[Self.I, MutUnsafeUntrackedOrigin]
    var facade: ScopeOwner[Self.EType]
    var child: Optional[_LayerBuild[Self.EType, Self.O]]
    var result: Optional[Exit[Self.O, Self.EType]]
    var initial: Optional[Self.E]
    var done: Bool

    def __init__(
        out self,
        *,
        unsafe_recipe: Pointer[
            _BuildLayerRecipe[Self.I, Self.EType, Self.O], ImmUnsafeUntrackedOrigin
        ],
        unsafe_env: Pointer[Self.I, MutUnsafeUntrackedOrigin],
    ):
        self.unsafe_recipe = unsafe_recipe
        self.unsafe_env = unsafe_env
        self.facade = ScopeOwner[Self.EType](suspending_releases=True)
        self.child = None
        self.result = None
        self.initial = None
        self.done = False
        try:
            self.facade = unsafe_recipe[].scope._unsafe_owner_facade()
        except error:
            self.initial = _capacity_reason[Self.EType](
                unsafe_recipe[].on_memory, error
            )

    def __deinit__(deinit self):
        _ = self.child^
        _ = self.facade^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.child:
            self.child.value().request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.O, Self.EType]]:
        if self.done:
            return None
        if self.initial:
            self.done = True
            return Exit[Self.O, Self.EType].failure(self.initial.take())
        if not self.result:
            self.result = _poll_layer(
                self.unsafe_recipe[].layer,
                self.child,
                self.facade,
                self.unsafe_env[],
                self.unsafe_env[].memory(),
                context,
            )
            if not self.result:
                return None
            self.child = None
        var settled, rejected = self.facade._poll_registration_rejections(
            context
        )
        if not settled:
            return None
        self.done = True
        if rejected:
            return _merge_layer_rejection(self.result.take(), rejected.take())
        try:
            var output = self.result.take().take()
            if not _matches_layer_memory(
                self.facade, self.unsafe_env[]
            ) or not _matches_layer_memory(self.facade, output):
                return _layer_refused[Self.O, Self.EType](
                    MemoryError(MemoryError.InvalidLayout)
                )
            return Exit[Self.O, Self.EType].success(output^)
        except reason:
            return Exit[Self.O, Self.EType].failure(reason^)

    def settle_driver_loss(mut self) -> Self.E:
        var reason = self.driver_lost()
        if self.child:
            reason = self.child.value().settle_driver_loss()
            self.child = None
        var context = RunContext()
        var settled, rejected = self.facade._poll_registration_rejections(
            context, False
        )
        _ = settled
        if rejected:
            var built = Exit[Self.O, Self.EType].failure(reason^)
            if self.result:
                built = self.result.take()
            var result = _merge_layer_rejection(built^, rejected.take())
            try:
                _ = result^.take()
            except combined:
                return combined^
            return self.driver_lost()
        if self.result:
            try:
                _ = self.result.take().take()
            except builder_reason:
                return builder_reason^
        return reason^


def _unsafe_start_build_layer[
    I: HasMemory & Deinitable, E: Movable & Deinitable, O: Movable & Deinitable
](recipe: _BuildLayerRecipe[I, E, O], mut env: I) -> _BuildLayerEffect[I, E, O]:
    return _BuildLayerEffect[I, E, O](
        unsafe_recipe=Pointer[_BuildLayerRecipe[I, E, O], ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=recipe))
        ),
        unsafe_env=Pointer[I, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        ),
    )


def build_layer_effect[
    I: HasMemory & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](
    var layer: Layer[I, E, O],
    var scope: SharedScope[E],
    mut construction: PreparedMemory,
) -> Effect[O, E, I]:
    require_owned_capture[I]()
    require_owned_capture[E]()
    require_owned_capture[O]()
    return Effect[O, E, I].unsafe_pending_reason[
        _BuildLayerRecipe[I, E, O],
        _BuildLayerEffect[I, E, O],
        _unsafe_start_build_layer[I, E, O],
        on_memory,
    ](_BuildLayerRecipe[I, E, O](layer^, scope^, on_memory), construction)


from ..memory.storage import SharedSlot
from .acquisition import _acquire_effect_in_scope_shared


@fieldwise_init
struct _ScopedLayerRecipe[
    I: HasMemory & Deinitable,
    E: Movable & Deinitable,
    T: Movable & Deinitable,
    C: Movable & Deinitable,
](Movable):
    var acquisition: Effect[Self.T, Self.E, Self.I]
    var capture: SharedSlot[Self.C]
    var construction: PreparedMemory


def _make_scoped_layer[
    I: HasMemory & Deinitable,
    E: Movable & Deinitable,
    T: Movable & Deinitable,
    C: Movable & Deinitable,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
    on_memory: def(MemoryError) thin -> E,
](
    recipe: _ScopedLayerRecipe[I, E, T, C], scope: SharedScope[E], mut env: I
) raises FailureReason[E] -> Effect[ResourceValue[T], E, I]:
    try:
        var acquisition = recipe.acquisition.try_clone_shared()
        var construction = recipe.construction.try_clone()
        return _acquire_effect_in_scope_shared[
            C, T, E, I, Release, release, on_memory
        ](acquisition^, recipe.capture, scope, construction)
    except error:
        raise _capacity_reason[E](on_memory, error)


def scoped_layer[
    I: HasMemory & Deinitable,
    E: Movable & Deinitable,
    T: Movable & Deinitable,
    C: Movable & Deinitable,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
    on_memory: def(MemoryError) thin -> E,
](
    var acquisition: Effect[T, E, I], var capture: C, memory: PreparedMemory
) -> Layer[I, E, ResourceValue[T]]:
    require_owned_capture[C]()
    require_owned_capture[T]()
    require_owned_capture[E]()
    require_owned_capture[I]()
    require_owned_capture[Release]()
    comptime assert (
        Release.A == NoneType and Release.E == FailureReason[E]
    ), "release must match layer E"
    var refused = Layer[I, E, ResourceValue[T]](
        _factory_layer_direct[I, E, ResourceValue[T]], on_memory
    )
    var construction: PreparedMemory
    var shared: Effect[T, E, I]
    var held: SharedSlot[C]
    try:
        construction = memory.try_clone()
        shared = acquisition._try_clone_preserving_refusal(construction)
        held = memory.reserve[C]().initialize(capture^).share()
    except error:
        refused._refusal = error^
        return refused^
    return layer_from_factory[
        I,
        E,
        ResourceValue[T],
        _ScopedLayerRecipe[I, E, T, C],
        _make_scoped_layer[I, E, T, C, Release, release, on_memory],
        on_memory,
    ](_ScopedLayerRecipe[I, E, T, C](shared^, held^, construction^), memory)


from ..memory.layout import MemoryLayout
from .owner import _ScopeMetadata


def provide_layer_execution_layout[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    I: HasMemory & Deinitable,
    O: HasMemory & Deinitable,
    wrong_memory: def() thin -> E,
]() -> MemoryLayout:
    """Provided-scope/control demand; combine with the builders' and body's demand.
    """
    return (
        Effect[A, E, I]
        .pending_execution_layout[
            _ProvidedOperation[A, E, I, O, wrong_memory]
        ]()
        .maximum(MemoryLayout.of[_ScopeMetadata[E]]())
    )


def layer_factory_execution_layout[
    C: Movable & Deinitable,
    I: HasMemory & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    build: def(C, SharedScope[E], mut I) thin raises FailureReason[E] -> Effect[
        O, E, I
    ],
]() -> MemoryLayout:
    """Concrete factory cursor demand, excluding the returned program's own frames.
    """
    return MemoryLayout.of[_FactoryLayerBuild[C, I, E, O, build]]().maximum(
        MemoryLayout.of[_ScopeMetadata[E]]()
    )


def build_layer_execution_layout[
    I: HasMemory & Deinitable, E: Movable & Deinitable, O: Movable & Deinitable
]() -> MemoryLayout:
    return (
        Effect[O, E, I]
        .pending_execution_layout[_BuildLayerEffect[I, E, O]]()
        .maximum(MemoryLayout.of[_ScopeMetadata[E]]())
    )


def provide_some_execution_layout[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory,
]() -> MemoryLayout:
    """Projection cursor/control demand, excluding its child's opaque program.
    """
    return Effect[A, E, Outer].pending_execution_layout[
        _ProjectionOperation[A, E, Inner]
    ]()


def layer_merge_execution_layout[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
    Q: Movable & Deinitable,
    combine: def(var O, var P) thin -> Q,
]() -> MemoryLayout:
    return MemoryLayout.of[_MergeBuild[I, E, O, P, Q, combine]]()


def layer_provide_execution_layout[
    I: Movable & Deinitable,
    E: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
]() -> MemoryLayout:
    return MemoryLayout.of[_ProvideBuild[I, E, O, P]]()
