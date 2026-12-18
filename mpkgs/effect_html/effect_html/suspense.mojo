"""Tier C (ASGI): Strictly server-side, tag-agnostic concurrent out-of-order HTML Suspense.

Built 100% Effect-First on `mpkgs/effect` (`SharedScope`, `scoped_with_storage`,
`fork_shared_effect_recipe_with_storage`, `OwnedFiber`, `ComposedOperation`,
`race_effects_with_storage`, `sleep_with_storage`) and `mpkgs/asgi` (`HttpResponseHandle`,
zero-copy `AsgiBytes`).

- Zero client-side JS runtime, zero forced tag names, zero `"</body></html>"` strings.
- Accepts ONE complete, statically balanced `PageNode` containing `h.stream_outlet()`.
- Validates & splits `(prefix_bytes, suffix_bytes)` BEFORE committing HTTP `200`.
- Runs `N` `SuspenseBoundary` effects concurrently, polling every active `OwnedFiber`
  to retire MAX launch lanes immediately and streaming each resolved or degraded chunk
  in exact completion order (out-of-order), then flushes the auto-balanced suffix.
"""

from std.ffi import c_size_t
from std.sys import size_of
from effect import (
    Defect,
    Duration,
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    Finalization,
    HasClock,
    HasMAXTaskProvider,
    HasMemory,
    HasTaskEnvironment,
    MemoryError,
    Outcome,
    OwnedFiber,
    PreparedMemory,
    PreparedValues,
    ProviderFailure,
    Refusal,
    RegionAllocator,
    RunContext,
    SharedScope,
    SharedSlot,
    SleepingClock,
    sleep_with_storage,
)
from effect.core.outcome import LibraryDefect
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.runtime.effect_race import race_effects_with_storage
from effect.runtime.max_cpu import RawEffectFiberOperation
from effect.runtime.poll import ComposedOperation
from effect.runtime.shared_fork import fork_shared_effect_recipe_with_storage
from effect.scope.scoped import scoped_with_storage
from asgi import (
    AsgiBytes,
    AsgiError,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HttpPhase,
    HttpResponseHandle,
)
from .elements import HtmlNode
from .sink import HtmlError
from .stream_writer import (
    _suspend_http_handle,
    finish_html_bytes,
    render_split_html,
    start_html_stream,
)


# ---------------------------------------------------------------------------
# 1. Explicit Consumer Budget Plan & Exact Regional Demand Calculator
# ---------------------------------------------------------------------------


@fieldwise_init
struct SuspenseStreamPlan(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Consumer-supplied prefix/suffix caps for single-tree concurrent Suspense (zero defaults).
    """

    var max_prefix_bytes: Int
    var max_suffix_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


struct SuspenseStreamDemand:
    """Exact regional demand calculator for `stream_html_suspense` (zero magic numbers).
    """

    @staticmethod
    def storage_bytes[
        E: Movable & Deinitable
    ](boundary_count: Int) raises MemoryError -> Int:
        if boundary_count < 0:
            raise MemoryError(MemoryError.InvalidRange)
        if boundary_count == 0:
            return 0
        var scope_bytes = size_of[SharedScope[E]]()
        var fiber_slots_bytes = (
            boundary_count * size_of[SharedSlot[Optional[AsgiBytes]]]()
        )
        return scope_bytes + fiber_slots_bytes


# ---------------------------------------------------------------------------
# 2. Tag-Agnostic SuspenseBoundary & Fault-Isolated Builders (With Optional Timeout)
# ---------------------------------------------------------------------------


struct SuspenseBoundary[
    E: Movable & Deinitable,
    R: HasAsgiPayloadMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    """One independent, tag-agnostic server-side Suspense boundary resolving to `AsgiBytes`.
    """

    var resolve_chunk: Effect[AsgiBytes, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self, var resolve_chunk: Effect[AsgiBytes, Self.E, Self.R]
    ):
        self.resolve_chunk = resolve_chunk^


struct _BoundaryOutcome[
    Val: Movable & Deinitable, SlotErr: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    """Typed boundary settlement: value, expected slot error, or deadline expiry.
    """

    var value: Optional[Self.Val]
    var slot_err: Optional[Self.SlotErr]
    var timed_out: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Val]()
        require_owned_capture[Self.SlotErr]()

    @staticmethod
    def ok(var value: Self.Val) -> Self:
        return Self(value^, None, False)

    @staticmethod
    def failed(var err: Self.SlotErr) -> Self:
        return Self(None, err^, False)

    @staticmethod
    def expired() -> Self:
        return Self(None, None, True)

    def __init__(
        out self,
        var value: Optional[Self.Val],
        var slot_err: Optional[Self.SlotErr],
        timed_out: Bool,
    ):
        self.value = value^
        self.slot_err = slot_err^
        self.timed_out = timed_out

    def into_parts(
        deinit self,
    ) -> Tuple[Optional[Self.Val], Optional[Self.SlotErr], Bool]:
        return (self.value^, self.slot_err^, self.timed_out)


def _convert_non_expected_reason[
    SrcE: Movable & Deinitable, DstE: Movable & Deinitable
](var reason: FailureReason[SrcE]) -> FailureReason[DstE]:
    try:
        var primary = reason^.into_primary()

        def _on_ok() -> FailureReason[DstE]:
            return FailureReason[DstE].interrupted()

        def _on_fail(var e: SrcE) -> FailureReason[DstE]:
            _ = e^
            return FailureReason[DstE].interrupted()

        def _on_def(var d: Defect) -> FailureReason[DstE]:
            return FailureReason[DstE].defected(d^)

        def _on_int() -> FailureReason[DstE]:
            return FailureReason[DstE].interrupted()

        def _on_ref(var r: Refusal) -> FailureReason[DstE]:
            return FailureReason[DstE].refused(r^)

        def _on_prov(p: ProviderFailure) -> FailureReason[DstE]:
            return FailureReason[DstE].provider_failed(p)

        return primary^.fold[FailureReason[DstE]](
            _on_ok, _on_fail, _on_def, _on_int, _on_ref, _on_prov
        )
    except fin:
        if fin.primary.is_interrupted():
            return FailureReason[DstE].interrupted()
        return FailureReason[DstE].defected(
            Defect.library(LibraryDefect.ResourceScopeEnded)
        )


def _fold_work_exit[
    Val: Movable & Deinitable,
    SlotErr: Movable & Deinitable,
    E: Movable & Deinitable,
](unused: Int, var exit: Exit[Val, SlotErr]) -> Exit[
    _BoundaryOutcome[Val, SlotErr], E
]:
    _ = unused
    try:
        var v = exit^.take()
        return Exit[_BoundaryOutcome[Val, SlotErr], E].success(
            _BoundaryOutcome[Val, SlotErr].ok(v^)
        )
    except reason:
        try:
            var expected_err = reason^.take_expected()
            return Exit[_BoundaryOutcome[Val, SlotErr], E].success(
                _BoundaryOutcome[Val, SlotErr].failed(expected_err^)
            )
        except other_reason:
            return Exit[_BoundaryOutcome[Val, SlotErr], E].failure(
                _convert_non_expected_reason[SlotErr, E](other_reason^)
            )


struct _BoundaryRenderCap[Ctx: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var ctx: Self.Ctx
    var max_chunk_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Ctx]()

    def __init__(out self, var ctx: Self.Ctx, max_chunk_bytes: Int):
        self.ctx = ctx^
        self.max_chunk_bytes = max_chunk_bytes


def _render_boundary_outcome[
    Val: Movable & Deinitable,
    SlotErr: Movable & Deinitable,
    Ctx: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiPayloadMemory & Deinitable,
    render_ok: def(
        Ctx, var Val, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> AsgiBytes,
    render_fallback: def(
        Ctx, var Optional[SlotErr], Bool, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> AsgiBytes,
    on_html_error: def(var HtmlError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _BoundaryRenderCap[Ctx],
    var outcome: _BoundaryOutcome[Val, SlotErr],
    mut env: R,
) -> Effect[AsgiBytes, E, R]:
    ref alloc = env.asgi_payload_allocator()
    var opt_val, opt_err, timed_out = outcome^.into_parts()
    var bytes: AsgiBytes
    try:
        if opt_val:
            bytes = render_ok(
                cap.ctx,
                opt_val.take(),
                env,
                alloc,
                cap.max_chunk_bytes,
            )
        else:
            bytes = render_fallback(
                cap.ctx,
                opt_err^,
                timed_out,
                env,
                alloc,
                cap.max_chunk_bytes,
            )
    except html_err:
        return Effect[AsgiBytes, E, R].fail_once[on_memory](
            on_html_error(html_err^), env.memory()
        )
    return Effect[AsgiBytes, E, R].succeed_once[on_memory](bytes^, env.memory())


def make_suspense_boundary[
    Val: Movable & Deinitable,
    SlotErr: Movable & Deinitable,
    Ctx: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiPayloadMemory & Deinitable,
    render_ok: def(
        Ctx, var Val, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> AsgiBytes,
    render_fallback: def(
        Ctx, var Optional[SlotErr], Bool, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> AsgiBytes,
    on_html_error: def(var HtmlError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    c: EffectConstruction[E, R],
    var work: Effect[Val, SlotErr, R],
    var ctx: Ctx,
    max_chunk_bytes: Int,
) -> SuspenseBoundary[E, R]:
    """Wrap any typed `Effect[Val, SlotErr, R]` into a fault-isolated Suspense boundary.

    Expected `SlotErr` degrades cleanly via `render_fallback(..., timed_out=False)`
    while defects, memory refusals, and interruptions propagate honestly.
    """
    var folded = work^.fold_exit_with_storage[
        Int,
        _BoundaryOutcome[Val, SlotErr],
        E,
        _fold_work_exit[Val, SlotErr, E],
    ](c, 0)
    var rendered = folded^.flat_map_once_with_storage[
        _BoundaryRenderCap[Ctx],
        AsgiBytes,
        _render_boundary_outcome[
            Val,
            SlotErr,
            Ctx,
            E,
            R,
            render_ok,
            render_fallback,
            on_html_error,
            on_memory,
        ],
    ](c, _BoundaryRenderCap[Ctx](ctx^, max_chunk_bytes))
    return SuspenseBoundary[E, R](rendered^)


def _map_sleep_to_timeout[
    Val: Movable & Deinitable, SlotErr: Movable & Deinitable
](unused: Int, var tick: NoneType) -> _BoundaryOutcome[Val, SlotErr]:
    _ = unused
    _ = tick
    return _BoundaryOutcome[Val, SlotErr].expired()


struct _TimeoutRaceCap[
    Val: Movable & Deinitable,
    SlotErr: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory
    & HasClock
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
](Movable, UnsafeAuditedCapture):
    var work_folded: Effect[
        _BoundaryOutcome[Self.Val, Self.SlotErr], Self.E, Self.R
    ]
    var deadline: Duration

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Val]()
        require_owned_capture[Self.SlotErr]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var work_folded: Effect[
            _BoundaryOutcome[Self.Val, Self.SlotErr], Self.E, Self.R
        ],
        deadline: Duration,
    ):
        self.work_folded = work_folded^
        self.deadline = deadline


def _run_timeout_race[
    Val: Movable & Deinitable,
    SlotErr: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory
    & HasClock
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](
    cap: _TimeoutRaceCap[Val, SlotErr, E, R],
    scope: SharedScope[E],
    mut env: R,
) raises FailureReason[E] -> Effect[
    _BoundaryOutcome[Val, SlotErr], E, R
] where conforms_to(
    R.ClockType, SleepingClock
):
    var c: EffectConstruction[E, R]
    var cloned_work: Effect[_BoundaryOutcome[Val, SlotErr], E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
        cloned_work = cap.work_folded.try_clone_shared()
    except mem_err:
        return Effect[_BoundaryOutcome[Val, SlotErr], E, R].refused(
            mem_err^, on_memory
        )
    var timer_eff = sleep_with_storage[R, E](c, cap.deadline).map_with_storage[
        Int,
        _BoundaryOutcome[Val, SlotErr],
        _map_sleep_to_timeout[Val, SlotErr],
    ](c, 0)
    return race_effects_with_storage[_BoundaryOutcome[Val, SlotErr], E, R](
        c, scope, cloned_work^, timer_eff^
    )


def make_suspense_boundary_with_timeout[
    Val: Movable & Deinitable,
    SlotErr: Movable & Deinitable,
    Ctx: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiPayloadMemory
    & HasClock
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
    render_ok: def(
        Ctx, var Val, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> AsgiBytes,
    render_fallback: def(
        Ctx, var Optional[SlotErr], Bool, ref R, RegionAllocator, Int
    ) thin raises HtmlError -> AsgiBytes,
    on_html_error: def(var HtmlError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    c: EffectConstruction[E, R],
    var work: Effect[Val, SlotErr, R],
    var ctx: Ctx,
    max_chunk_bytes: Int,
    deadline: Duration,
) -> SuspenseBoundary[E, R] where conforms_to(R.ClockType, SleepingClock):
    """Wrap `work` with an explicit consumer `deadline` using `SleepingClock` + `race_effects_with_storage`.

    When `deadline` expires before `work` settles, cancels `work` cleanly and renders
    `render_fallback(ctx, None, timed_out=True, ...)`.
    """
    var folded = work^.fold_exit_with_storage[
        Int,
        _BoundaryOutcome[Val, SlotErr],
        E,
        _fold_work_exit[Val, SlotErr, E],
    ](c, 0)
    var shared_folded: Effect[_BoundaryOutcome[Val, SlotErr], E, R]
    try:
        var promote_mem = c.memory().try_clone()
        shared_folded = folded._try_clone_preserving_refusal(promote_mem)
    except mem_err:
        return SuspenseBoundary[E, R](
            Effect[AsgiBytes, E, R].refused(mem_err^, on_memory)
        )
    var raced = scoped_with_storage[
        _TimeoutRaceCap[Val, SlotErr, E, R],
        _BoundaryOutcome[Val, SlotErr],
        E,
        R,
        _run_timeout_race[Val, SlotErr, E, R, on_memory],
    ](c, _TimeoutRaceCap[Val, SlotErr, E, R](shared_folded^, deadline), 2)
    var rendered = raced^.flat_map_once_with_storage[
        _BoundaryRenderCap[Ctx],
        AsgiBytes,
        _render_boundary_outcome[
            Val,
            SlotErr,
            Ctx,
            E,
            R,
            render_ok,
            render_fallback,
            on_html_error,
            on_memory,
        ],
    ](c, _BoundaryRenderCap[Ctx](ctx^, max_chunk_bytes))
    return SuspenseBoundary[E, R](rendered^)


# ---------------------------------------------------------------------------
# 3. Concurrent Out-of-Order Suspense Stream Coordinator (`stream_html_suspense`)
# ---------------------------------------------------------------------------


def _project_child_env[
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & HasTaskEnvironment & Deinitable,
](unused: Int, parent: R) raises FailureReason[E] -> R:
    _ = unused
    try:
        return parent.task_environment()
    except mem_err:
        raise FailureReason[E].refused(
            Refusal(mem_err.requested, mem_err.available, 0, mem_err.code)
        )


comptime _BoundaryFiber[
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
] = OwnedFiber[RawEffectFiberOperation[AsgiBytes, E, R, R.task_width], E]


struct _AwaitBoundaryCap[
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    var fibers: SharedSlot[
        PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var fibers: SharedSlot[
            PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]
        ],
    ):
        self.fibers = fibers^


struct _AwaitAnyBoundaryOp[
    Domain: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
](ComposedOperation, UnsafeAuditedCapture):
    """Poll all active boundary `OwnedFiber`s so MAX launch lanes retire immediately
    and the first completed boundary settles out-of-order with zero extra queues.
    """

    comptime A = AsgiBytes
    comptime E = FailureReason[Self.Domain]
    var fibers: SharedSlot[
        PreparedValues[Optional[_BoundaryFiber[Self.Domain, Self.R]]]
    ]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Domain]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var fibers: SharedSlot[
            PreparedValues[Optional[_BoundaryFiber[Self.Domain, Self.R]]]
        ],
    ):
        self.fibers = fibers^
        self.done = False

    @staticmethod
    def make(
        capture: _AwaitBoundaryCap[Self.Domain, Self.R],
        mut env: Self.R,
        context: RunContext,
    ) raises MemoryError -> Self:
        _ = env
        _ = context
        return Self(capture.fibers.try_clone())

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        var list_ptr = self.fibers._unsafe_mut_pointer()
        var n = len(list_ptr[])
        for i in range(n):
            try:
                ref slot = list_ptr[].get(i)
                if slot:
                    slot.value().request_interrupt()
            except:
                pass

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[AsgiBytes, Self.E]]:
        if self.done:
            return None
        if context.interrupted():
            self.request_interrupt()
            self.done = True
            return Outcome[AsgiBytes, Self.E].failure(self.cancelled())
        var list_ptr = self.fibers._unsafe_mut_pointer()
        var n = len(list_ptr[])
        var active = 0
        for i in range(n):
            var slot_ptr: Pointer[
                Optional[_BoundaryFiber[Self.Domain, Self.R]],
                MutUnsafeUntrackedOrigin,
            ]
            try:
                slot_ptr = Pointer[
                    Optional[_BoundaryFiber[Self.Domain, Self.R]],
                    MutUnsafeUntrackedOrigin,
                ](unsafe_from_address=Int(Pointer(to=list_ptr[].get(i))))
            except:
                continue
            if not slot_ptr[]:
                continue
            active += 1
            try:
                var polled = slot_ptr[].value().poll(context)
                if polled:
                    slot_ptr[] = None
                    self.done = True
                    return polled.take()
            except def_err:
                _ = def_err^
                slot_ptr[] = None
                self.done = True
                return Outcome[AsgiBytes, Self.E].failure(
                    Self.E.defected(
                        Defect.library(LibraryDefect.ChildResultMissing)
                    )
                )
        if active == 0:
            self.done = True
            return Outcome[AsgiBytes, Self.E].failure(
                Self.E.defected(
                    Defect.library(LibraryDefect.ChildResultMissing)
                )
            )
        return None


struct _DrainFibersCap[
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    var fibers: SharedSlot[
        PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]
    ]
    var remaining: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var fibers: SharedSlot[
            PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]
        ],
        remaining: Int,
    ):
        self.fibers = fibers^
        self.remaining = remaining

    def into_parts(
        deinit self,
    ) -> Tuple[
        SharedSlot[PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]],
        Int,
    ]:
        return (self.fibers^, self.remaining)


struct _SendFiberChunkCap[
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    var invocation: c_size_t
    var fibers: SharedSlot[
        PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]
    ]
    var remaining_after: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        invocation: c_size_t,
        var fibers: SharedSlot[
            PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]
        ],
        remaining_after: Int,
    ):
        self.invocation = invocation
        self.fibers = fibers^
        self.remaining_after = remaining_after

    def into_parts(
        deinit self,
    ) -> Tuple[
        c_size_t,
        SharedSlot[PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]],
        Int,
    ]:
        return (self.invocation, self.fibers^, self.remaining_after)


def _suspend_after_last_chunk[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: Int,
    var handle: HttpResponseHandle[HttpPhase.body_streaming, False, True],
    mut env: R,
) -> Effect[NoneType, E, R]:
    _ = cap
    _ = _suspend_http_handle(handle^)
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[NoneType, E, R].refused(mem_err^, on_memory)
    return Effect[NoneType, E, R].succeed[on_memory](NoneType(), mem)


def _send_fiber_chunk_and_continue[
    E: Movable & Deinitable,
    R: HasAsgiRequest
    & HasAsgiPayloadMemory
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _SendFiberChunkCap[E, R],
    var chunk: AsgiBytes,
    mut env: R,
) -> Effect[NoneType, E, R]:
    var inv, fibers, remaining_after = cap^.into_parts()
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        return Effect[NoneType, E, R].refused(mem_err^, on_memory)
    var handle = HttpResponseHandle[HttpPhase.body_streaming, False, True](inv)
    if remaining_after == 0:
        return handle^.send_chunk[
            Int,
            NoneType,
            E,
            R,
            _suspend_after_last_chunk[E, R, on_memory],
        ](c, native_error, chunk^, 0)
    return handle^.send_chunk[
        _DrainFibersCap[E, R],
        NoneType,
        E,
        R,
        _drain_next_fiber[E, R, native_error, on_memory],
    ](c, native_error, chunk^, _DrainFibersCap[E, R](fibers^, remaining_after))


def _drain_next_fiber[
    E: Movable & Deinitable,
    R: HasAsgiRequest
    & HasAsgiPayloadMemory
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _DrainFibersCap[E, R],
    var handle: HttpResponseHandle[HttpPhase.body_streaming, False, True],
    mut env: R,
) -> Effect[NoneType, E, R]:
    var inv = _suspend_http_handle(handle^)
    var fibers, remaining = cap^.into_parts()
    var c: EffectConstruction[E, R]
    var fibers_for_await: SharedSlot[
        PreparedValues[Optional[_BoundaryFiber[E, R]]]
    ]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
        fibers_for_await = fibers.try_clone()
    except mem_err:
        return Effect[NoneType, E, R].refused(mem_err^, on_memory)
    if remaining <= 0:
        return Effect[NoneType, E, R].succeed[on_memory](NoneType(), c.memory())
    var next_chunk = Effect[AsgiBytes, E, R].pending_reason_with_storage[
        _AwaitBoundaryCap[E, R],
        _AwaitAnyBoundaryOp[E, R],
        _AwaitAnyBoundaryOp[E, R].make,
    ](c, _AwaitBoundaryCap[E, R](fibers_for_await^))
    return next_chunk^.flat_map_once_with_storage[
        _SendFiberChunkCap[E, R],
        NoneType,
        _send_fiber_chunk_and_continue[E, R, native_error, on_memory],
    ](c, _SendFiberChunkCap[E, R](inv, fibers^, remaining - 1))


struct _StartDrainCap[
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    var invocation: c_size_t
    var fibers: SharedSlot[
        PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]
    ]
    var remaining: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        invocation: c_size_t,
        var fibers: SharedSlot[
            PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]
        ],
        remaining: Int,
    ):
        self.invocation = invocation
        self.fibers = fibers^
        self.remaining = remaining

    def into_parts(
        deinit self,
    ) -> Tuple[
        c_size_t,
        SharedSlot[PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]],
        Int,
    ]:
        return (self.invocation, self.fibers^, self.remaining)


def _start_drain_fibers[
    E: Movable & Deinitable,
    R: HasAsgiRequest
    & HasAsgiPayloadMemory
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _StartDrainCap[E, R],
    var _unit: NoneType,
    mut env: R,
) -> Effect[NoneType, E, R]:
    var inv, fibers, remaining = cap^.into_parts()
    return _drain_next_fiber[E, R, native_error, on_memory](
        _DrainFibersCap[E, R](fibers^, remaining),
        HttpResponseHandle[HttpPhase.body_streaming, False, True](inv),
        env,
    )


struct _StoreFiberCap[
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    var fibers: SharedSlot[
        PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]
    ]
    var next_eff: Effect[NoneType, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var fibers: SharedSlot[
            PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]
        ],
        var next_eff: Effect[NoneType, Self.E, Self.R],
    ):
        self.fibers = fibers^
        self.next_eff = next_eff^

    def into_parts(
        deinit self,
    ) -> Tuple[
        SharedSlot[PreparedValues[Optional[_BoundaryFiber[Self.E, Self.R]]]],
        Effect[NoneType, Self.E, Self.R],
    ]:
        return (self.fibers^, self.next_eff^)


def _store_fiber_and_run[
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _StoreFiberCap[E, R],
    var fiber: _BoundaryFiber[E, R],
    mut env: R,
) -> Effect[NoneType, E, R]:
    var fibers, next_eff = cap^.into_parts()
    try:
        fibers._unsafe_mut_pointer()[].append(Optional(fiber^))
    except mem_err:
        return Effect[NoneType, E, R].refused(mem_err^, on_memory)
    return next_eff^


struct _ScopedSuspenseCap[
    E: Movable & Deinitable,
    R: HasAsgiRequest
    & HasAsgiPayloadMemory
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
](Movable, UnsafeAuditedCapture):
    var invocation: c_size_t
    var boundaries: PreparedValues[SuspenseBoundary[Self.E, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        invocation: c_size_t,
        var boundaries: PreparedValues[SuspenseBoundary[Self.E, Self.R]],
    ):
        self.invocation = invocation
        self.boundaries = boundaries^


def _run_scoped_suspense[
    E: Movable & Deinitable,
    R: HasAsgiRequest
    & HasAsgiPayloadMemory
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    cap: _ScopedSuspenseCap[E, R],
    scope: SharedScope[E],
    mut env: R,
) raises FailureReason[E] -> Effect[NoneType, E, R]:
    var c: EffectConstruction[E, R]
    var fibers_slot: SharedSlot[PreparedValues[Optional[_BoundaryFiber[E, R]]]]
    var count = len(cap.boundaries)
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
        var fibers_vec = PreparedValues[Optional[_BoundaryFiber[E, R]]](
            c.memory(), count
        )
        fibers_slot = (
            c.memory()
            .reserve[PreparedValues[Optional[_BoundaryFiber[E, R]]]]()
            .initialize(fibers_vec^)
            .share()
        )
    except mem_err:
        return Effect[NoneType, E, R].refused(mem_err^, on_memory)

    var drain_fibers: SharedSlot[PreparedValues[Optional[_BoundaryFiber[E, R]]]]
    try:
        drain_fibers = fibers_slot.try_clone()
    except mem_err:
        return Effect[NoneType, E, R].refused(mem_err^, on_memory)

    var program = (
        Effect[NoneType, E, R]
        .succeed[on_memory](NoneType(), c.memory())
        .flat_map_once_with_storage[
            _StartDrainCap[E, R],
            NoneType,
            _start_drain_fibers[E, R, native_error, on_memory],
        ](c, _StartDrainCap[E, R](cap.invocation, drain_fibers^, count))
    )

    for idx in range(count - 1, -1, -1):
        var child_work: Effect[AsgiBytes, E, R]
        var store_fibers: SharedSlot[
            PreparedValues[Optional[_BoundaryFiber[E, R]]]
        ]
        try:
            child_work = cap.boundaries.get(
                idx
            ).resolve_chunk.try_clone_shared()
            store_fibers = fibers_slot.try_clone()
        except mem_err:
            return Effect[NoneType, E, R].refused(mem_err^, on_memory)
        var fork_eff = fork_shared_effect_recipe_with_storage[
            Int, AsgiBytes, E, R, R, _project_child_env[E, R]
        ](c, 0, child_work^, scope)
        program = fork_eff^.flat_map_once_with_storage[
            _StoreFiberCap[E, R],
            NoneType,
            _store_fiber_and_run[E, R, on_memory],
        ](c, _StoreFiberCap[E, R](store_fibers^, program^))
    return program^


struct _FinishSuffixCap(Movable, UnsafeAuditedCapture):
    var invocation: c_size_t
    var suffix_bytes: AsgiBytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[AsgiBytes]()

    def __init__(out self, invocation: c_size_t, var suffix_bytes: AsgiBytes):
        self.invocation = invocation
        self.suffix_bytes = suffix_bytes^

    def into_parts(deinit self) -> Tuple[c_size_t, AsgiBytes]:
        return (self.invocation, self.suffix_bytes^)


def _suspense_finish_suffix[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _FinishSuffixCap,
    var _unit: NoneType,
    mut env: R,
) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R]:
    var inv, suffix_bytes = cap^.into_parts()
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        _ = suffix_bytes^
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].refused(mem_err^, on_memory)
    var handle = HttpResponseHandle[HttpPhase.body_streaming, False, True](inv)
    return finish_html_bytes[E, R](handle^, c, native_error, suffix_bytes^)


struct _AfterPrefixSuspenseCap[
    E: Movable & Deinitable,
    R: HasAsgiRequest
    & HasAsgiPayloadMemory
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
](Movable, UnsafeAuditedCapture):
    var boundaries: PreparedValues[SuspenseBoundary[Self.E, Self.R]]
    var suffix_bytes: AsgiBytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var boundaries: PreparedValues[SuspenseBoundary[Self.E, Self.R]],
        var suffix_bytes: AsgiBytes,
    ):
        self.boundaries = boundaries^
        self.suffix_bytes = suffix_bytes^

    def into_parts(
        deinit self,
    ) -> Tuple[PreparedValues[SuspenseBoundary[Self.E, Self.R]], AsgiBytes]:
        return (self.boundaries^, self.suffix_bytes^)


def _after_prefix_flushed[
    E: Movable & Deinitable,
    R: HasAsgiRequest
    & HasAsgiPayloadMemory
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _AfterPrefixSuspenseCap[E, R],
    var handle: HttpResponseHandle[HttpPhase.body_streaming, False, True],
    mut env: R,
) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R]:
    var boundaries, suffix_bytes = cap^.into_parts()
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        handle^.abort()
        _ = suffix_bytes^
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].refused(mem_err^, on_memory)
    var count = len(boundaries)
    if count == 0:
        return finish_html_bytes[E, R](handle^, c, native_error, suffix_bytes^)
    try:
        var promote_mem = c.memory().try_clone()
        for idx in range(count):
            var promoted = boundaries.get(
                idx
            ).resolve_chunk._try_clone_preserving_refusal(promote_mem)
            boundaries.get(idx).resolve_chunk = promoted^
    except mem_err:
        handle^.abort()
        _ = suffix_bytes^
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].refused(mem_err^, on_memory)
    var inv = _suspend_http_handle(handle^)
    var scoped = scoped_with_storage[
        _ScopedSuspenseCap[E, R],
        NoneType,
        E,
        R,
        _run_scoped_suspense[E, R, native_error, on_memory],
    ](c, _ScopedSuspenseCap[E, R](inv, boundaries^), count)
    return scoped^.flat_map_once_with_storage[
        _FinishSuffixCap,
        HttpResponseHandle[HttpPhase.complete, False, True],
        _suspense_finish_suffix[E, R, native_error, on_memory],
    ](c, _FinishSuffixCap(inv, suffix_bytes^))


struct _AfterStartSuspenseCap[
    E: Movable & Deinitable,
    R: HasAsgiRequest
    & HasAsgiPayloadMemory
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
](Movable, UnsafeAuditedCapture):
    var prefix_bytes: AsgiBytes
    var boundaries: PreparedValues[SuspenseBoundary[Self.E, Self.R]]
    var suffix_bytes: AsgiBytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var prefix_bytes: AsgiBytes,
        var boundaries: PreparedValues[SuspenseBoundary[Self.E, Self.R]],
        var suffix_bytes: AsgiBytes,
    ):
        self.prefix_bytes = prefix_bytes^
        self.boundaries = boundaries^
        self.suffix_bytes = suffix_bytes^

    def into_parts(
        deinit self,
    ) -> Tuple[
        AsgiBytes, PreparedValues[SuspenseBoundary[Self.E, Self.R]], AsgiBytes
    ]:
        return (self.prefix_bytes^, self.boundaries^, self.suffix_bytes^)


def _after_start_suspense[
    E: Movable & Deinitable,
    R: HasAsgiRequest
    & HasAsgiPayloadMemory
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _AfterStartSuspenseCap[E, R],
    var handle: HttpResponseHandle[HttpPhase.started, False, True],
    mut env: R,
) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R]:
    var prefix_bytes, boundaries, suffix_bytes = cap^.into_parts()
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        handle^.abort()
        _ = prefix_bytes^
        _ = suffix_bytes^
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].refused(mem_err^, on_memory)
    return handle^.send_chunk[
        _AfterPrefixSuspenseCap[E, R],
        HttpResponseHandle[HttpPhase.complete, False, True],
        E,
        R,
        _after_prefix_flushed[E, R, native_error, on_memory],
    ](
        c,
        native_error,
        prefix_bytes^,
        _AfterPrefixSuspenseCap[E, R](boundaries^, suffix_bytes^),
    )


def stream_html_suspense[
    PageNode: HtmlNode,
    E: Movable & Deinitable,
    R: HasAsgiRequest
    & HasAsgiPayloadMemory
    & HasMAXTaskProvider
    & HasTaskEnvironment
    & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_html_error: def(var HtmlError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var handle: HttpResponseHandle[HttpPhase.unstarted, False, True],
    construction: EffectConstruction[E, R],
    alloc: RegionAllocator,
    plan: SuspenseStreamPlan,
    page: PageNode,
    var boundaries: PreparedValues[SuspenseBoundary[E, R]],
    content_language: StaticString = StaticString(""),
    vary: StaticString = StaticString(""),
) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R]:
    """Strictly server-side concurrent out-of-order HTML streaming from ONE complete `page` tree.

    1. Synchronously splits `page` around `h.stream_outlet()` into exact-fit `(prefix_bytes, suffix_bytes)`
       validating `outlet_count == 1`, security guards, and both caps BEFORE committing HTTP `200`.
    2. Flushes `prefix_bytes` immediately (`200 text/html; charset=utf-8`, `more_body=True`).
    3. Forks all `N` boundaries concurrently inside a `SharedScope[E]` and retains every `OwnedFiber`.
    4. Polls active fibers via `_AwaitAnyBoundaryOp` (`ComposedOperation`), retiring MAX launch
       lanes immediately and flushing each chunk in exact out-of-order completion order.
    5. Closes `SharedScope` (interrupting stray fibers on disconnect/error) and finishes with
       `suffix_bytes` (`HttpPhase.complete`) with zero leaked bytes.
    """
    var prefix_bytes: AsgiBytes
    var suffix_bytes: AsgiBytes
    try:
        prefix_bytes, suffix_bytes = render_split_html(
            page, alloc, plan.max_prefix_bytes, plan.max_suffix_bytes
        )
    except html_err:
        handle^.abort()
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].from_exit_once_with_storage(
            construction,
            Exit[HttpResponseHandle[HttpPhase.complete, False, True], E].failure(
                FailureReason[E].expected(on_html_error(html_err^))
            ),
        )
    return start_html_stream[
        _AfterStartSuspenseCap[E, R],
        HttpResponseHandle[HttpPhase.complete, False, True],
        E,
        R,
        _after_start_suspense[E, R, native_error, on_memory],
    ](
        handle^,
        construction,
        native_error,
        _AfterStartSuspenseCap[E, R](prefix_bytes^, boundaries^, suffix_bytes^),
        content_language=content_language,
        vary=vary,
    )
