"""Typed stream opening and per-pull provision through the existing Effect graph."""
from .producer import RpcProduced, RpcStreamProducer
from .types import RpcStreamOperation
from ..definition import RpcCallId
from ..wire import RpcMetadata
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.outcome import Outcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)


@fieldwise_init
struct RpcStreamContext(Movable, UnsafeAuditedCapture):
    var call: RpcCallId
    var metadata: RpcMetadata

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcCallId]()
        require_owned_capture[RpcMetadata]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.call.try_clone(), self.metadata.try_clone())


@fieldwise_init
struct RpcStreamHandler[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var _operation: RpcStreamOperation[Self.Q, Self.C, Self.T, Self.E]
    var _owner: SharedErasedLease
    var _invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], var Self.Q, var RpcStreamContext
    ) thin -> Effect[
        RpcStreamProducer[Self.C, Self.T, Self.E, Self.R], Self.E, Self.R
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            RpcStreamOperation[Self.Q, Self.C, Self.T, Self.E]
        ]()
        # The concrete checked callback owner and this exact thunk are paired
        # only in new; no application/environment pointer is erased here.

    @staticmethod
    def new[
        F: def(var Self.Q, var RpcStreamContext) -> Effect[
            RpcStreamProducer[Self.C, Self.T, Self.E, Self.R], Self.E, Self.R
        ]
    ](
        var operation: RpcStreamOperation[Self.Q, Self.C, Self.T, Self.E],
        var invoke: F,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        return Self(
            operation^,
            controls.reserve[F]().initialize(invoke^).erase().share(),
            Self._call[F],
        )

    @staticmethod
    def _call[
        F: def(var Self.Q, var RpcStreamContext) -> Effect[
            RpcStreamProducer[Self.C, Self.T, Self.E, Self.R], Self.E, Self.R
        ]
    ](
        owner: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var request: Self.Q,
        var context: RpcStreamContext,
    ) -> Effect[
        RpcStreamProducer[Self.C, Self.T, Self.E, Self.R], Self.E, Self.R
    ]:
        return owner.unsafe_bitcast[F]()[](request^, context^)

    def call(
        self, var request: Self.Q, var context: RpcStreamContext
    ) -> Effect[
        RpcStreamProducer[Self.C, Self.T, Self.E, Self.R], Self.E, Self.R
    ]:
        return self._invoke(self._owner._unsafe_data(), request^, context^)

    def operation(
        ref self,
    ) -> ref[self] RpcStreamOperation[Self.Q, Self.C, Self.T, Self.E]:
        return self._operation

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._operation.try_clone(), self._owner.try_clone(), self._invoke
        )

    def provide_some[
        Outer: HasMemory & Deinitable,
        P: def(Outer) raises MemoryError -> Self.R,
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Outer],
        var project: P,
    ) raises MemoryError -> RpcStreamHandler[
        Self.Q, Self.C, Self.T, Self.E, Outer
    ]:
        require_owned_capture[P]()
        var projector = (
            construction.memory().reserve[P]().initialize(project^).share()
        )
        var selected = construction.try_clone()
        var operation = self._operation^
        var invoke = _ProvidedOpen[
            Self.Q, Self.C, Self.T, Self.E, Self.R, Outer, P
        ](self._owner^, self._invoke, projector^, selected^)
        return RpcStreamHandler[Self.Q, Self.C, Self.T, Self.E, Outer].new(
            operation^, invoke^, construction.memory()
        )


def _project[
    Inner: HasMemory & Deinitable,
    Outer: HasMemory & Deinitable,
    P: def(Outer) raises MemoryError -> Inner,
](projector: SharedSlot[P], outer: Outer) raises MemoryError -> Inner:
    return projector.value()(outer)


@fieldwise_init
struct _ProvidedPull[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory & Deinitable,
    P: def(Outer) raises MemoryError -> Inner,
](Movable, UnsafeAuditedCapture, def() -> Effect[RpcProduced[C, T], E, Outer]):
    var producer: RpcStreamProducer[Self.C, Self.T, Self.E, Self.Inner]
    var project: SharedSlot[Self.P]
    var construction: EffectConstruction[Self.E, Self.Outer]

    @staticmethod
    @inline(.always)
    def audit_capture():
        RpcStreamProducer[Self.C, Self.T, Self.E, Self.Inner].audit_capture()
        require_owned_capture[Self.P]()

    def __call__(
        self,
    ) -> Effect[RpcProduced[Self.C, Self.T], Self.E, Self.Outer]:
        try:
            var project = self.project.try_clone()
            var program = self.producer.pull()
            return program^.provide_some_with_storage[
                SharedSlot[Self.P],
                Self.Outer,
                _project[Self.Inner, Self.Outer, Self.P],
            ](self.construction, project^)
        except error:
            return .construction_refused(self.construction, error^)


@fieldwise_init
struct _PullProjection[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory & Deinitable,
    P: def(Outer) raises MemoryError -> Inner,
](Movable, UnsafeAuditedCapture):
    var project: SharedSlot[Self.P]
    var construction: EffectConstruction[Self.E, Self.Outer]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.P]()

    @staticmethod
    def wrap(
        capture: Self,
        var producer: RpcStreamProducer[Self.C, Self.T, Self.E, Self.Inner],
        mut env: Self.Outer,
    ) -> Effect[
        RpcStreamProducer[Self.C, Self.T, Self.E, Self.Outer],
        Self.E,
        Self.Outer,
    ]:
        comptime Result = RpcStreamProducer[Self.C, Self.T, Self.E, Self.Outer]
        try:
            var pull = _ProvidedPull[
                Self.C, Self.T, Self.E, Self.Inner, Self.Outer, Self.P
            ](
                producer^,
                capture.project.try_clone(),
                capture.construction.try_clone(),
            )
            return Effect[
                Result, Self.E, Self.Outer
            ].from_result_once_with_storage(
                capture.construction,
                Outcome[Result, Self.E].success(
                    Result.new(pull^, capture.construction.memory())
                ),
            )
        except error:
            return .construction_refused(capture.construction, error^)


@fieldwise_init
struct _ProvidedOpen[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory & Deinitable,
    P: def(Outer) raises MemoryError -> Inner,
](
    Movable,
    UnsafeAuditedCapture,
    def(
        var Q, var RpcStreamContext
    ) -> Effect[RpcStreamProducer[C, T, E, Outer], E, Outer],
):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], var Self.Q, var RpcStreamContext
    ) thin -> Effect[
        RpcStreamProducer[Self.C, Self.T, Self.E, Self.Inner],
        Self.E,
        Self.Inner,
    ]
    var project: SharedSlot[Self.P]
    var construction: EffectConstruction[Self.E, Self.Outer]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        # owner/invoke are moved together from the already audited handler.

    def __call__(
        self, var request: Self.Q, var context: RpcStreamContext
    ) -> Effect[
        RpcStreamProducer[Self.C, Self.T, Self.E, Self.Outer],
        Self.E,
        Self.Outer,
    ]:
        comptime Projection = _PullProjection[
            Self.C, Self.T, Self.E, Self.Inner, Self.Outer, Self.P
        ]
        try:
            var project = self.project.try_clone()
            var mapping = Projection(
                self.project.try_clone(), self.construction.try_clone()
            )
            var opened = self.invoke(
                self.owner._unsafe_data(), request^, context^
            )
            var provided = opened^.provide_some_with_storage[
                SharedSlot[Self.P],
                Self.Outer,
                _project[Self.Inner, Self.Outer, Self.P],
            ](self.construction, project^)
            return provided^.flat_map_with_storage[
                Projection,
                RpcStreamProducer[Self.C, Self.T, Self.E, Self.Outer],
                Projection.wrap,
            ](self.construction, mapping^)
        except error:
            return .construction_refused(self.construction, error^)
