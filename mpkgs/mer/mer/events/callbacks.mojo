"""Pyramid request response callbacks & unconditional finished callbacks (`MerCallbackQueue`,
`attach_callbacks`) backed directly by `mpkgs/effect`'s `ensuring(...)` finalization
(`mer.events.callbacks`).

Preserves exact Pyramid `2.2.dev0` (`pyramid.request.CallbackMethodsMixin`) semantics:
- Response callbacks run in strict FIFO registration order ONLY when a `MerResponse` is
  successfully produced (never on expected `MerError`, `Interrupted`, `Refusal`, or `Defect`),
  before `NewResponse` subscribers run.
- Finished callbacks run in strict FIFO registration order UNCONDITIONALLY on EVERY exit
  path (success, expected `MerError`, `Interrupted`, `Refusal`, `Defect`, or driver loss)
  through `mpkgs/effect`'s protected `ensuring(...)` finalizer.
"""

from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    Outcome,
    PreparedMemory,
    ensuring,
)
from effect.core.capture import UnsafeAuditedCapture
from ..http import MerError, MerResponse
from ..http.response import _mer_on_memory


# ---------------------------------------------------------------------------
# 1. Zero-Vtable `thin` Request Callback Function Types
# ---------------------------------------------------------------------------

comptime MerResponseCallbackFn[R: HasMemory & Deinitable] = def(
    mut MerResponse, mut R
) thin -> None

comptime MerPureResponseCallbackFn = def(mut MerResponse) thin -> None

comptime MerFinishedCallbackFn[R: HasMemory & Deinitable] = def(
    mut R
) thin -> None

comptime MerPureFinishedCallbackFn = def() thin -> None


# ---------------------------------------------------------------------------
# 2. Internal FIFO Callback Entries & Split Capture Carriers
# ---------------------------------------------------------------------------


struct _ResponseCallbackEntry[R: HasMemory & Deinitable](
    Copyable, Movable, UnsafeAuditedCapture
):
    var env_cb: Optional[MerResponseCallbackFn[Self.R]]
    var pure_cb: Optional[MerPureResponseCallbackFn]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Stateless thin function addresses only; Self.R is a static role.
        pass

    def __init__(
        out self,
        env_cb: Optional[MerResponseCallbackFn[Self.R]],
        pure_cb: Optional[MerPureResponseCallbackFn],
    ):
        var e: Optional[MerResponseCallbackFn[Self.R]] = None
        if case .some(fn_ptr) = env_cb:
            e = fn_ptr
        var p: Optional[MerPureResponseCallbackFn] = None
        if case .some(fn_ptr) = pure_cb:
            p = fn_ptr
        self.env_cb = e^
        self.pure_cb = p^

    def __init__(out self, *, copy: Self):
        var e: Optional[MerResponseCallbackFn[Self.R]] = None
        if case .some(fn_ptr) = copy.env_cb:
            e = fn_ptr
        var p: Optional[MerPureResponseCallbackFn] = None
        if case .some(fn_ptr) = copy.pure_cb:
            p = fn_ptr
        self.env_cb = e^
        self.pure_cb = p^

    @staticmethod
    def from_env(cb: MerResponseCallbackFn[Self.R]) -> Self:
        return Self(Optional[MerResponseCallbackFn[Self.R]](cb), None)

    @staticmethod
    def from_pure(cb: MerPureResponseCallbackFn) -> Self:
        return Self(None, Optional[MerPureResponseCallbackFn](cb))

    def needs_env(self) -> Bool:
        return Bool(self.env_cb)

    def invoke(self, mut response: MerResponse, mut env: Self.R):
        if case .some(fn_ptr) = self.env_cb:
            fn_ptr(response, env)
        elif case .some(fn_ptr) = self.pure_cb:
            fn_ptr(response)

    def invoke_pure(self, mut response: MerResponse):
        if case .some(fn_ptr) = self.pure_cb:
            fn_ptr(response)


struct _FinishedCallbackEntry[R: HasMemory & Deinitable](
    Copyable, Movable, UnsafeAuditedCapture
):
    var env_cb: Optional[MerFinishedCallbackFn[Self.R]]
    var pure_cb: Optional[MerPureFinishedCallbackFn]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Stateless thin function addresses only; Self.R is a static role.
        pass

    def __init__(
        out self,
        env_cb: Optional[MerFinishedCallbackFn[Self.R]],
        pure_cb: Optional[MerPureFinishedCallbackFn],
    ):
        var e: Optional[MerFinishedCallbackFn[Self.R]] = None
        if case .some(fn_ptr) = env_cb:
            e = fn_ptr
        var p: Optional[MerPureFinishedCallbackFn] = None
        if case .some(fn_ptr) = pure_cb:
            p = fn_ptr
        self.env_cb = e^
        self.pure_cb = p^

    def __init__(out self, *, copy: Self):
        var e: Optional[MerFinishedCallbackFn[Self.R]] = None
        if case .some(fn_ptr) = copy.env_cb:
            e = fn_ptr
        var p: Optional[MerPureFinishedCallbackFn] = None
        if case .some(fn_ptr) = copy.pure_cb:
            p = fn_ptr
        self.env_cb = e^
        self.pure_cb = p^

    @staticmethod
    def from_env(cb: MerFinishedCallbackFn[Self.R]) -> Self:
        return Self(Optional[MerFinishedCallbackFn[Self.R]](cb), None)

    @staticmethod
    def from_pure(cb: MerPureFinishedCallbackFn) -> Self:
        return Self(None, Optional[MerPureFinishedCallbackFn](cb))

    def invoke(self, mut env: Self.R):
        if case .some(fn_ptr) = self.env_cb:
            fn_ptr(env)
        elif case .some(fn_ptr) = self.pure_cb:
            fn_ptr()


struct _ResponseCallbackList[R: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _entries: List[_ResponseCallbackEntry[Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var entries: List[_ResponseCallbackEntry[Self.R]]):
        self._entries = entries^

    def run(self, mut response: MerResponse, mut env: Self.R):
        for i in range(len(self._entries)):
            self._entries[i].invoke(response, env)

    def run_pure(self, mut response: MerResponse):
        for i in range(len(self._entries)):
            self._entries[i].invoke_pure(response)


struct _FinishedCallbackList[R: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _entries: List[_FinishedCallbackEntry[Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var entries: List[_FinishedCallbackEntry[Self.R]]):
        self._entries = entries^

    def run(self, mut env: Self.R):
        for i in range(len(self._entries)):
            self._entries[i].invoke(env)


# ---------------------------------------------------------------------------
# 3. Per-Request Callback Queue (`MerCallbackQueue[R]`)
# ---------------------------------------------------------------------------


struct MerCallbackQueue[R: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Per-request FIFO queues for Pyramid response callbacks and finished callbacks.

    Maintains strict FIFO registration order across interleaved stateful (`mut R`)
    and pure callbacks for both response and finished queues.
    """

    var _response_callbacks: List[_ResponseCallbackEntry[Self.R]]
    var _finished_callbacks: List[_FinishedCallbackEntry[Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Owns lists of stateless thin function pointers; Self.R is not retained.
        pass

    def __init__(out self):
        self._response_callbacks = List[_ResponseCallbackEntry[Self.R]]()
        self._finished_callbacks = List[_FinishedCallbackEntry[Self.R]]()

    # -----------------------------------------------------------------------
    # Registration (Strict FIFO Order)
    # -----------------------------------------------------------------------

    def add_response_callback(mut self, cb: MerResponseCallbackFn[Self.R]):
        """Enqueue a stateful response callback (`def(mut MerResponse, mut R) thin`) in FIFO order.
        """
        self._response_callbacks.append(
            _ResponseCallbackEntry[Self.R].from_env(cb)
        )

    def add_pure_response_callback(mut self, cb: MerPureResponseCallbackFn):
        """Enqueue a pure response callback (`def(mut MerResponse) thin`) in FIFO order.
        """
        self._response_callbacks.append(
            _ResponseCallbackEntry[Self.R].from_pure(cb)
        )

    def add_finished_callback(mut self, cb: MerFinishedCallbackFn[Self.R]):
        """Enqueue a stateful finished callback (`def(mut R) thin`) in FIFO order.
        """
        self._finished_callbacks.append(
            _FinishedCallbackEntry[Self.R].from_env(cb)
        )

    def add_pure_finished_callback(mut self, cb: MerPureFinishedCallbackFn):
        """Enqueue a pure finished callback (`def() thin`) in FIFO order."""
        self._finished_callbacks.append(
            _FinishedCallbackEntry[Self.R].from_pure(cb)
        )

    # -----------------------------------------------------------------------
    # Inspection & Maintenance
    # -----------------------------------------------------------------------

    def response_callback_count(self) -> Int:
        return len(self._response_callbacks)

    def finished_callback_count(self) -> Int:
        return len(self._finished_callbacks)

    def has_response_callbacks(self) -> Bool:
        return len(self._response_callbacks) > 0

    def has_finished_callbacks(self) -> Bool:
        return len(self._finished_callbacks) > 0

    def has_env_response_callbacks(self) -> Bool:
        """Return True iff at least one queued response callback requires `mut R`.
        """
        for i in range(len(self._response_callbacks)):
            if self._response_callbacks[i].needs_env():
                return True
        return False

    def is_empty(self) -> Bool:
        return (
            len(self._response_callbacks) == 0
            and len(self._finished_callbacks) == 0
        )

    def clear_response_callbacks(mut self):
        self._response_callbacks = List[_ResponseCallbackEntry[Self.R]]()

    def clear_finished_callbacks(mut self):
        self._finished_callbacks = List[_FinishedCallbackEntry[Self.R]]()

    def clear(mut self):
        self.clear_response_callbacks()
        self.clear_finished_callbacks()

    # -----------------------------------------------------------------------
    # FIFO Execution
    # -----------------------------------------------------------------------

    def run_response_callbacks(
        self, mut response: MerResponse, mut env: Self.R
    ):
        """Execute all registered response callbacks once in strict FIFO registration order.
        """
        for i in range(len(self._response_callbacks)):
            self._response_callbacks[i].invoke(response, env)

    def run_pure_response_callbacks(self, mut response: MerResponse):
        """Execute registered pure response callbacks in FIFO order without requiring `R`.
        """
        for i in range(len(self._response_callbacks)):
            self._response_callbacks[i].invoke_pure(response)

    def run_finished_callbacks(self, mut env: Self.R):
        """Execute all registered finished callbacks once in strict FIFO registration order.
        """
        for i in range(len(self._finished_callbacks)):
            self._finished_callbacks[i].invoke(env)

    def drain_response_callbacks(
        mut self, mut response: MerResponse, mut env: Self.R
    ):
        """Drain and execute all response callbacks once in FIFO order, emptying the queue.
        """
        var pending = self._response_callbacks^
        self._response_callbacks = List[_ResponseCallbackEntry[Self.R]]()
        for i in range(len(pending)):
            pending[i].invoke(response, env)

    def drain_finished_callbacks(mut self, mut env: Self.R):
        """Drain and execute all finished callbacks once in FIFO order, emptying the queue.
        """
        var pending = self._finished_callbacks^
        self._finished_callbacks = List[_FinishedCallbackEntry[Self.R]]()
        for i in range(len(pending)):
            pending[i].invoke(env)

    def _into_parts(
        deinit self,
    ) -> Tuple[_ResponseCallbackList[Self.R], _FinishedCallbackList[Self.R]]:
        return (
            _ResponseCallbackList[Self.R](self._response_callbacks^),
            _FinishedCallbackList[Self.R](self._finished_callbacks^),
        )


# ---------------------------------------------------------------------------
# 4. Internal Thin Effect Adapters for `attach_callbacks`
# ---------------------------------------------------------------------------


def _run_pure_response_callbacks_map[
    R: HasMemory & Deinitable,
](cbs: _ResponseCallbackList[R], var response: MerResponse,) -> MerResponse:
    cbs.run_pure(response)
    return response^


def _run_response_callbacks_bind[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    cbs: _ResponseCallbackList[R],
    var response: MerResponse,
    mut env: R,
) -> Effect[MerResponse, MerError[E], R]:
    cbs.run(response, env)
    return Effect[MerResponse, MerError[E], R].succeed_once[_mer_on_memory[E]](
        response^, env.memory()
    )


def _run_finished_callbacks_leaf[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](cbs: _FinishedCallbackList[R], mut env: R,) -> Outcome[NoneType, MerError[E]]:
    cbs.run(env)
    return Outcome[NoneType, MerError[E]].success(None)


# ---------------------------------------------------------------------------
# 5. Scoped Effect Combinator (`attach_callbacks` via `effect.ensuring`)
# ---------------------------------------------------------------------------


def attach_callbacks[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    var effect: Effect[MerResponse, MerError[E], R],
    var callbacks: MerCallbackQueue[R],
    construction: PreparedMemory,
) -> Effect[MerResponse, MerError[E], R]:
    """Attach Pyramid response & finished callbacks to `effect` inside consumer `construction` memory.

    - Response callbacks execute in FIFO registration order ONLY on the success path
      (zero-branch `Effect.map_with_storage` when all response callbacks are pure;
      `Effect.flat_map_with_storage` when any response callback requires `mut R`).
    - Finished callbacks execute unconditionally in FIFO registration order on EVERY exit
      path (success, expected `MerError[E]`, `Interrupted`, `Refusal`, `Defect`, or driver
      loss) by wrapping the computation with `mpkgs/effect`'s `ensuring(...)`.
    - Returns `effect^` directly with zero overhead when `callbacks` is empty.
    """
    if callbacks.is_empty():
        _ = callbacks^
        return effect^

    var has_response = callbacks.has_response_callbacks()
    var has_env_response = callbacks.has_env_response_callbacks()
    var has_finished = callbacks.has_finished_callbacks()
    var resp_list, fin_list = callbacks^._into_parts()

    var current = effect^

    if has_response:
        var c: EffectConstruction[MerError[E], R]
        try:
            c = EffectConstruction[MerError[E], R](
                construction.try_clone(), _mer_on_memory[E]
            )
        except mem_err:
            _ = current^
            _ = resp_list^
            _ = fin_list^
            return Effect[MerResponse, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        if has_env_response:
            current = current^.flat_map_with_storage[
                _ResponseCallbackList[R],
                MerResponse,
                _run_response_callbacks_bind[E, R],
            ](c, resp_list^)
        else:
            current = current^.map_with_storage[
                _ResponseCallbackList[R],
                MerResponse,
                _run_pure_response_callbacks_map[R],
            ](c, resp_list^)
    else:
        _ = resp_list^

    if has_finished:
        var storage: PreparedMemory
        try:
            storage = construction.try_clone()
        except mem_err:
            _ = current^
            _ = fin_list^
            return Effect[MerResponse, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        var cleanup = Effect[NoneType, MerError[E], R].leaf[
            _FinishedCallbackList[R],
            _run_finished_callbacks_leaf[E, R],
            _mer_on_memory[E],
        ](fin_list^, storage)
        return ensuring[
            MerResponse,
            MerError[E],
            R,
            _mer_on_memory[E],
        ](current^, cleanup^, storage)

    _ = fin_list^
    return current^
