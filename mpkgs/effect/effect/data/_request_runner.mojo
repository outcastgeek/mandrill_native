"""Owned ordinary/prepared runners sharing one resumable, unclassified loader."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, HasMemory, Exit, _GraphState
from ..core.outcome import FailureReason, Defect, LibraryDefect, _Failure
from ..memory.storage import PreparedMemory, MemoryError, SharedErasedLease
from ..memory.buffer import PreparedValues
from ..runtime.poll import ComposedOperation, RunContext
from .request import RequestGroup
from .request_batch import (
    PreparedRequestBatch,
    PreparedResolvedBatch,
    _BatchIdentity,
)
from .request_mapping import PreparedCompletion
from ._request_roles import RequestResolverError
from ._request_loader import _request_context


struct _Runner[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    comptime Writer = PreparedRequestBatch[Self.Q, Self.A, Self.E]
    comptime Inputs = PreparedValues[Self.Q]
    comptime Outputs = PreparedValues[Exit[Self.A, Self.E]]
    var context: SharedErasedLease
    var prepared: Optional[
        def(
            Pointer[UInt8, MutUnsafeUntrackedOrigin],
            RequestGroup,
            var Self.Writer,
            mut Self.R,
        ) thin -> Effect[Self.Writer, Self.E, Self.R]
    ]
    var ordinary: Optional[
        def(
            Pointer[UInt8, MutUnsafeUntrackedOrigin],
            RequestGroup,
            var Self.Inputs,
            mut Self.R,
        ) thin -> Effect[Self.Outputs, Self.E, Self.R]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        *,
        var unsafe_context: SharedErasedLease,
        unsafe_prepared: Optional[
            def(
                Pointer[UInt8, MutUnsafeUntrackedOrigin],
                RequestGroup,
                var Self.Writer,
                mut Self.R,
            ) thin -> Effect[Self.Writer, Self.E, Self.R]
        ],
        unsafe_ordinary: Optional[
            def(
                Pointer[UInt8, MutUnsafeUntrackedOrigin],
                RequestGroup,
                var Self.Inputs,
                mut Self.R,
            ) thin -> Effect[Self.Outputs, Self.E, Self.R]
        ],
    ):
        self.context = unsafe_context^
        self.prepared = unsafe_prepared
        self.ordinary = unsafe_ordinary

    @staticmethod
    def from_prepared[
        C: Movable & Deinitable,
        run: def(C, RequestGroup, var Self.Writer, mut Self.R) thin -> Effect[
            Self.Writer, Self.E, Self.R
        ],
    ](var capture: C, memory: PreparedMemory) raises MemoryError -> Self:
        Self.audit_capture()
        require_owned_capture[C]()
        var context = memory.reserve[C]().initialize(capture^).erase().share()
        return Self(
            unsafe_context=context^,
            unsafe_prepared=Self._prepared[C, run],
            unsafe_ordinary=None,
        )

    @staticmethod
    def from_ordinary[
        C: Movable & Deinitable,
        run: def(C, RequestGroup, var Self.Inputs, mut Self.R) thin -> Effect[
            Self.Outputs, Self.E, Self.R
        ],
    ](var capture: C, memory: PreparedMemory) raises MemoryError -> Self:
        Self.audit_capture()
        require_owned_capture[C]()
        var context = memory.reserve[C]().initialize(capture^).erase().share()
        return Self(
            unsafe_context=context^,
            unsafe_prepared=None,
            unsafe_ordinary=Self._ordinary[C, run],
        )

    @staticmethod
    def _prepared[
        C: Movable & Deinitable,
        run: def(C, RequestGroup, var Self.Writer, mut Self.R) thin -> Effect[
            Self.Writer, Self.E, Self.R
        ],
    ](
        context: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        group: RequestGroup,
        var input: Self.Writer,
        mut env: Self.R,
    ) -> Effect[Self.Writer, Self.E, Self.R]:
        return run(context.unsafe_bitcast[C]()[], group, input^, env)

    @staticmethod
    def _ordinary[
        C: Movable & Deinitable,
        run: def(C, RequestGroup, var Self.Inputs, mut Self.R) thin -> Effect[
            Self.Outputs, Self.E, Self.R
        ],
    ](
        context: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        group: RequestGroup,
        var input: Self.Inputs,
        mut env: Self.R,
    ) -> Effect[Self.Outputs, Self.E, Self.R]:
        return run(context.unsafe_bitcast[C]()[], group, input^, env)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_context=self.context.try_clone(),
            unsafe_prepared=self.prepared,
            unsafe_ordinary=self.ordinary,
        )


struct _RequestLoader[
    Q: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory & Deinitable,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = PreparedResolvedBatch[Self.Value, Self.Domain]
    comptime Error = RequestResolverError[Self.Domain]
    comptime E = FailureReason[Self.Error]
    comptime Runner = _Runner[Self.Q, Self.Value, Self.Domain, Self.R]
    comptime Writer = Self.Runner.Writer
    comptime Outputs = Self.Runner.Outputs
    var _runner: Self.Runner
    var _group: RequestGroup
    var _writer: Optional[Self.Writer]
    var _identity: Optional[_BatchIdentity[Self.Q, Self.Value, Self.Domain]]
    var _mapping: Optional[PreparedCompletion[NoneType, Self.Domain]]
    var _inputs: Optional[Self.Runner.Inputs]
    var _prepared: Optional[Effect[Self.Writer, Self.Domain, Self.R]]
    var _ordinary: Optional[Effect[Self.Outputs, Self.Domain, Self.R]]
    var _prepared_state: Optional[_GraphState[Self.Writer, Self.Domain, Self.R]]
    var _ordinary_state: Optional[
        _GraphState[Self.Outputs, Self.Domain, Self.R]
    ]
    var _env: Self.R
    var _context: Optional[RunContext]
    var _capacity_capture: Optional[SharedErasedLease]
    var _capacity_map: Optional[
        def(
            Pointer[UInt8, MutUnsafeUntrackedOrigin], var MemoryError
        ) thin -> Self.Error
    ]
    var _started: Bool
    var _interrupted: Bool
    var _done: Bool
    var _count: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Runner]()
        require_owned_capture[RequestGroup]()

    def __init__(
        out self,
        var runner: Self.Runner,
        var group: RequestGroup,
        var writer: Self.Writer,
        var environment: Self.R,
        memory: PreparedMemory,
        cleanup_count: Int,
        var capacity_capture: Optional[SharedErasedLease] = None,
        capacity_map: Optional[
            def(
                Pointer[UInt8, MutUnsafeUntrackedOrigin], var MemoryError
            ) thin -> Self.Error
        ] = None,
    ) raises MemoryError:
        Self.audit_capture()
        self._count = len(writer)
        self._identity = writer._identity()
        self._mapping = None
        self._inputs = None
        if runner.ordinary:
            self._inputs = Self.Runner.Inputs(memory, self._count)
        self._writer = writer^
        self._runner = runner^
        self._group = group^
        self._prepared = None
        self._ordinary = None
        self._prepared_state = None
        self._ordinary_state = None
        self._env = environment^
        self._context = None
        self._capacity_capture = capacity_capture^
        self._capacity_map = capacity_map
        self._started = False
        self._interrupted = False
        self._done = False

    def __deinit__(deinit self):
        _ = self._prepared_state^
        _ = self._ordinary_state^
        _ = self._prepared^
        _ = self._ordinary^
        _ = self._writer^
        _ = self._identity^
        _ = self._mapping^
        _ = self._inputs^
        _ = self._runner^
        _ = self._group^
        _ = self._context^
        _ = self._capacity_capture^
        _ = self._env^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self._interrupted = True
        if self._prepared_state:
            self._prepared_state.value()._request_interrupt()
        if self._ordinary_state:
            self._ordinary_state.value()._request_interrupt()

    def _retire(mut self):
        self._prepared_state = None
        self._ordinary_state = None
        self._prepared = None
        self._ordinary = None
        self._writer = None
        self._identity = None
        self._mapping = None
        self._inputs = None
        self._context = None
        self._done = True

    def _failed(
        mut self, var reason: FailureReason[Self.Domain]
    ) -> Exit[Self.A, Self.Error]:
        var error = self._identity.value().map_source_failure(reason^)
        self._retire()
        return Exit[Self.A, Self.Error].failure(error^)

    def _capacity_error(self, var error: MemoryError) -> Self.Error:
        if self._capacity_capture and self._capacity_map:
            var result = self._capacity_map.value()(
                self._capacity_capture.value()._unsafe_data(), error^
            )
            _ = self._capacity_capture
            return result^
        return Self.Error.memory(error^)

    def _finish_writer(
        mut self, var writer: Self.Writer
    ) -> Exit[Self.A, Self.Error]:
        var identity = self._identity.take()
        var result = identity^.finish(writer^)
        var physical: Optional[MemoryError] = None
        if not result.is_success():
            ref reason = result._arm[_Failure[Self.E]].error
            if reason._arm.isa[_Failure[Self.Error]]():
                physical = reason._arm[
                    _Failure[Self.Error]
                ].error.memory_error()
        if physical:
            result = Exit[Self.A, Self.Error].failure(
                Self.E.expected(self._capacity_error(physical.take()))
            )
        self._retire()
        return result^

    def _finish_outputs(
        mut self, var outputs: Self.Outputs
    ) -> Exit[Self.A, Self.Error]:
        if len(outputs) != self._count:
            var error = Self.Error.cardinality_mismatch(
                self._count, len(outputs)
            )
            self._retire()
            return Exit[Self.A, Self.Error].failure(Self.E.expected(error^))
        var writer = self._writer.take()
        while len(outputs):
            var value = outputs.pop_front()
            try:
                writer.push(value.take())
            except error:
                var failure = Self.E.expected(self._capacity_error(error^))
                self._retire()
                return Exit[Self.A, Self.Error].failure(failure^)
        return self._finish_writer(writer^)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Error]]:
        if self._done:
            return None
        if not self._started:
            if self._interrupted or context.interrupted():
                self._retire()
                return Exit[Self.A, Self.Error].failure(self.cancelled())
            try:
                self._context = _request_context(context)
            except error:
                var failure = Self.E.expected(self._capacity_error(error^))
                self._retire()
                return Exit[Self.A, Self.Error].failure(failure^)
            self._started = True
            if self._runner.prepared:
                self._prepared = self._runner.prepared.value()(
                    self._runner.context._unsafe_data(),
                    self._group,
                    self._writer.take(),
                    self._env,
                )
                self._prepared_state = _GraphState[
                    Self.Writer, Self.Domain, Self.R
                ]()
            else:
                var inputs = self._inputs.take()
                while True:
                    var value = self._writer.value().next_request()
                    if not value:
                        break
                    try:
                        inputs.append(value.take())
                    except error:
                        var failure = Self.E.expected(
                            self._capacity_error(error^)
                        )
                        self._retire()
                        return Exit[Self.A, Self.Error].failure(failure^)
                if len(inputs) != self._count:
                    self._retire()
                    return Exit[Self.A, Self.Error].failure(
                        Self.E.expected(Self.Error.uncompleted())
                    )
                self._ordinary = self._runner.ordinary.value()(
                    self._runner.context._unsafe_data(),
                    self._group,
                    inputs^,
                    self._env,
                )
                self._ordinary_state = _GraphState[
                    Self.Outputs, Self.Domain, Self.R
                ]()
        if self._prepared_state:
            var pending = self._prepared_state.value()._unsafe_poll(
                self._prepared.value(), self._env, context
            )
            if not pending:
                return None
            var terminal = pending.take()
            var writer: Self.Writer
            try:
                writer = terminal^.take()
            except reason:
                return self._failed(reason^)
            return self._finish_writer(writer^)
        var pending = self._ordinary_state.value()._unsafe_poll(
            self._ordinary.value(), self._env, context
        )
        if not pending:
            return None
        var terminal = pending.take()
        var outputs: Self.Outputs
        try:
            outputs = terminal^.take()
        except reason:
            return self._failed(reason^)
        return self._finish_outputs(outputs^)

    def settle_driver_loss(mut self) -> Self.E:
        var reason: Optional[FailureReason[Self.Domain]] = None
        if self._prepared_state:
            reason = self._prepared_state.value()._unsafe_settle_driver_loss(
                self._prepared.value(), self._env, self._context.value()
            )
        elif self._ordinary_state:
            reason = self._ordinary_state.value()._unsafe_settle_driver_loss(
                self._ordinary.value(), self._env, self._context.value()
            )
        if reason:
            var error = self._identity.value().map_source_failure(reason.take())
            self._retire()
            return error^
        self._retire()
        return self.driver_lost()
